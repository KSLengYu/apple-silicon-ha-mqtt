#!/usr/bin/env python3
"""Low-power Apple Silicon telemetry and control daemon for Home Assistant MQTT."""

import argparse
import ctypes
import json
import os
import platform
import re
import signal
import socket
import ssl
import subprocess
import threading
import time
from datetime import datetime

import paho.mqtt.client as mqtt

DEFAULT_CONFIG_PATH = os.path.expanduser("~/.config/apple-silicon-ha-mqtt/config.json")
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def resolve_binary(name):
    candidates = [
        os.path.join(SCRIPT_DIR, name),
        os.path.join(SCRIPT_DIR, "..", "build", name),
        os.path.join(SCRIPT_DIR, "..", "bin", name),
    ]
    for p in candidates:
        ap = os.path.abspath(p)
        if os.path.exists(ap):
            return ap
    return os.path.join(SCRIPT_DIR, name)


def slugify(text):
    s = re.sub(r"[^a-zA-Z0-9]+", "_", (text or "").lower()).strip("_")
    return s or "mac_apple_silicon"


def log(msg):
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] {msg}", flush=True)


def tcp_reachable(host, port, timeout=1.5):
    try:
        with socket.create_connection((host, int(port)), timeout=timeout):
            return True
    except OSError:
        return False


def get_lan_ip(target_host, target_port):
    if not target_host:
        return ""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect((target_host, int(target_port)))
        return sock.getsockname()[0]
    except OSError:
        return ""
    finally:
        sock.close()


LABELS = {
    "en": {
        "online": "Online",
        "cpu_load": "CPU Load",
        "gpu_load": "GPU Load",
        "memory_usage": "Memory Usage",
        "system_power": "System Power",
        "cpu_power": "CPU Power",
        "gpu_power": "GPU Power",
        "cpu_temp": "CPU Temp",
        "gpu_temp": "GPU Temp",
        "skin_temp": "Skin Temp",
        "fan_rpm": "Fan Speed",
        "battery_level": "Battery",
        "battery_power": "Battery Power",
        "power_source": "Power Source",
        "disk_usage": "Disk Usage",
        "uptime": "Uptime",
        "mqtt_link": "MQTT Link",
        "brightness": "Display Brightness",
        "volume": "Volume",
        "mute": "Mute",
        "low_power_mode": "Low Power Mode",
        "display_sleep": "Display Sleep",
        "lock_screen": "Lock Screen",
        "sleep": "Sleep",
        "restart": "Restart",
        "shutdown": "Shut Down",
        "ps_ac": "AC",
        "ps_battery": "Battery",
        "bs_charging": "Charging",
        "bs_full": "Full",
        "bs_plugged": "Plugged In",
        "bs_discharging": "Discharging",
        "reason_start": "startup",
        "reason_reconnect": "reconnect",
        "reason_failover": "LAN unreachable, switched to fallback",
        "reason_lan_back": "LAN recovered, switched back",
    },
    "zh": {
        "online": "在线状态",
        "cpu_load": "CPU 负载",
        "gpu_load": "GPU 负载",
        "memory_usage": "内存占用",
        "system_power": "整机功耗",
        "cpu_power": "CPU 功耗",
        "gpu_power": "GPU 功耗",
        "cpu_temp": "CPU 温度",
        "gpu_temp": "GPU 温度",
        "skin_temp": "掌托温度",
        "fan_rpm": "风扇转速",
        "battery_level": "电池电量",
        "battery_power": "电池功率",
        "power_source": "供电来源",
        "disk_usage": "磁盘占用",
        "uptime": "运行时间",
        "mqtt_link": "MQTT 链路",
        "brightness": "内屏亮度",
        "volume": "系统音量",
        "mute": "静音",
        "low_power_mode": "低电量模式",
        "display_sleep": "立即息屏",
        "lock_screen": "立即锁屏",
        "sleep": "立即休眠",
        "restart": "立即重启",
        "shutdown": "立即关机",
        "ps_ac": "AC 供电",
        "ps_battery": "电池供电",
        "bs_charging": "充电中",
        "bs_full": "已充满",
        "bs_plugged": "插电未充",
        "bs_discharging": "放电中",
        "reason_start": "启动",
        "reason_reconnect": "重连",
        "reason_failover": "局域网不可达，切换备用链路",
        "reason_lan_back": "局域网恢复，自动切回直连",
    },
}


class NativeBridge:
    def __init__(self, path):
        self.lib = ctypes.CDLL(path)
        self.lib.mac_init.restype = ctypes.c_int
        self.lib.mac_cleanup.restype = None
        self.lib.mac_reset_baselines.restype = None
        self.lib.mac_sample_json.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
        self.lib.mac_sample_json.restype = ctypes.c_int
        self.lib.mac_set_brightness.argtypes = [ctypes.c_int]
        self.lib.mac_set_brightness.restype = ctypes.c_int
        self.lib.mac_set_volume.argtypes = [ctypes.c_int]
        self.lib.mac_set_volume.restype = ctypes.c_int
        self.lib.mac_set_mute.argtypes = [ctypes.c_int]
        self.lib.mac_set_mute.restype = ctypes.c_int
        self.lib.mac_lock_screen.restype = ctypes.c_int
        self._buf = ctypes.create_string_buffer(8192)
        self._lock = threading.Lock()
        rc = self.lib.mac_init()
        if rc != 0:
            raise RuntimeError(f"mac_init failed: {rc}")

    def sample(self):
        with self._lock:
            rc = self.lib.mac_sample_json(self._buf, len(self._buf))
            if rc != 0:
                raise RuntimeError(f"mac_sample_json failed: {rc}")
            return json.loads(self._buf.value.decode("utf-8"))

    def reset_baselines(self):
        self.lib.mac_reset_baselines()

    def set_brightness(self, pct):
        return self.lib.mac_set_brightness(int(pct))

    def set_volume(self, pct):
        return self.lib.mac_set_volume(int(pct))

    def set_mute(self, muted):
        return self.lib.mac_set_mute(1 if muted else 0)

    def lock_screen(self):
        return self.lib.mac_lock_screen()

    def cleanup(self):
        self.lib.mac_cleanup()


class MacHADaemon:
    def __init__(self, cfg, config_path=DEFAULT_CONFIG_PATH):
        self.cfg = cfg
        self.config_path = os.path.abspath(os.path.expanduser(config_path))
        self.status_socket_path = os.path.join(os.path.dirname(self.config_path), "status.sock")
        self._status_sock = None
        self.state_lock = threading.Lock()
        self.last_state = {}
        self.last_publish_ts = 0.0
        self.entity_count = 0
        lang = str(cfg.get("language", "en")).lower()
        self.tr = LABELS["zh" if lang.startswith("zh") else "en"]

        self.lib_path = resolve_binary("libmac_native.dylib")
        self.powerwatch_bin = resolve_binary("apple-silicon-ha-powerwatch")
        self.native = NativeBridge(self.lib_path)

        # Probe hardware capabilities once at startup
        init_sample = self.native.sample()
        self.hw_model = init_sample.get("hw_model") or "Mac"
        self.cpu_brand = init_sample.get("cpu_brand") or "Apple Silicon"
        self.has_fan = bool(init_sample.get("has_fan", False))
        self.has_battery = bool(init_sample.get("has_battery", False))
        self.has_builtin_display = bool(init_sample.get("has_builtin_display", False))

        host_short = socket.gethostname().split(".", 1)[0]
        default_slug = slugify(host_short)
        self.device_name = (cfg.get("device_name") or "").strip() or f"{host_short} ({self.cpu_brand})"
        self.device_id = (cfg.get("device_id") or "").strip() or f"mac_ha_{default_slug}"
        self.base = (cfg.get("base_topic") or "").strip().rstrip("/") or f"mac_{default_slug}"
        self.prefix = (cfg.get("discovery_prefix") or "homeassistant").strip().rstrip("/")

        self.ac_interval = max(1.0, float(cfg.get("ac_interval", 5)))
        self.battery_interval = max(5.0, float(cfg.get("battery_interval", 25)))
        self.lan_probe_interval = max(15.0, float(cfg.get("lan_probe_interval", 60)))

        ctrl_cfg = cfg.get("controls") or {}
        self.controls = {
            "brightness": bool(ctrl_cfg.get("brightness", True)) and self.has_builtin_display,
            "volume": bool(ctrl_cfg.get("volume", True)),
            "mute": bool(ctrl_cfg.get("mute", True)),
            "low_power_mode": bool(ctrl_cfg.get("low_power_mode", False)),
            "display_sleep": bool(ctrl_cfg.get("display_sleep", True)),
            "lock_screen": bool(ctrl_cfg.get("lock_screen", True)),
            "sleep": bool(ctrl_cfg.get("sleep", True)),
            "restart": bool(ctrl_cfg.get("restart", False)),
            "shutdown": bool(ctrl_cfg.get("shutdown", False)),
        }

        self.primary = cfg["primary"]
        self.fallback = cfg.get("fallback")
        if self.fallback and not self.fallback.get("host"):
            self.fallback = None

        mac_ver = platform.mac_ver()[0] or "unknown"
        self.sw_version = f"macOS {mac_ver}"
        self.device_info = {
            "identifiers": [self.device_id],
            "name": self.device_name,
            "manufacturer": "Apple",
            "model": f"{self.hw_model} ({self.cpu_brand})",
            "sw_version": self.sw_version,
        }

        self.on_ac = True if not self.has_battery else bool(init_sample.get("external_connected", True))
        self.sleeping = False
        self.connected = False
        self.active_link = None
        self.active_broker = ""
        self.active_reason = self.tr["reason_start"]
        self._active_ep = None

        self.client = None
        self.client_lock = threading.Lock()
        self.collect_lock = threading.Lock()
        self.dedup_lock = threading.Lock()
        self._shutdown_lock = threading.Lock()
        self.recent_cmds = {}

        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self.refresh_event = threading.Event()
        self._stopping = False
        self._stop_signal = None
        self._shutdown_done = False
        self._sleep_cmd_deadline = None
        self.powerwatch_proc = None
        self._pw_thread = None

        self._cached_ip = ""
        self._cached_ip_ts = None
        self._last_power = {}
        self._last_avail_ts = 0.0

        log(
            f"Initialized device={self.device_id} base_topic={self.base} "
            f"hw={self.hw_model} fan={self.has_fan} battery={self.has_battery} "
            f"builtin_display={self.has_builtin_display}"
        )

    def _pub(self, topic, payload, qos=0, retain=True):
        with self.client_lock:
            cli = self.client
            connected = self.connected
        if cli is None or not connected:
            return None
        try:
            return cli.publish(topic, payload, qos=qos, retain=retain)
        except Exception as exc:
            log(f"publish failed ({topic}): {exc}")
            return None

    def _on_fallback(self):
        with self.client_lock:
            return self.fallback is not None and self._active_ep is self.fallback

    def _stop_client_obj(self, cli):
        if cli is None:
            return
        try:
            cli.loop_stop()
        except Exception:
            pass
        try:
            cli.disconnect()
        except Exception:
            pass

    def publish_offline_blocking(self):
        with self.client_lock:
            cli = self.client
        if cli is None:
            return
        try:
            info = cli.publish(f"{self.base}/availability", "offline", qos=1, retain=True)
            info.wait_for_publish(timeout=2.0)
        except Exception as exc:
            log(f"offline publish error: {exc}")

    def _disconnect_client(self):
        with self.client_lock:
            cli = self.client
            self.client = None
            self.connected = False
            self._active_ep = None
        self._stop_client_obj(cli)

    def _localize_power(self, data):
        ps_raw = data.get("power_source", "AC")
        bs_raw = data.get("battery_state", "AC")
        data["power_source"] = self.tr["ps_ac"] if ps_raw == "AC" else self.tr["ps_battery"]
        bs_map = {
            "Charging": self.tr["bs_charging"],
            "Full": self.tr["bs_full"],
            "Plugged In": self.tr["bs_plugged"],
            "Discharging": self.tr["bs_discharging"],
            "AC": self.tr["ps_ac"],
        }
        data["battery_state"] = bs_map.get(bs_raw, bs_raw)

    def _discovery_entities(self):
        b = self.base
        tr = self.tr
        avail = {
            "availability_topic": f"{b}/availability",
            "payload_available": "online",
            "payload_not_available": "offline",
        }
        st = f"{b}/state"
        dev = self.device_info

        def sensor(obj_id, val_tpl, icon=None, unit=None, dev_cls=None, st_cls=None, prec=None, attr_tpl=None):
            cfg = {
                "unique_id": f"{self.device_id}_{obj_id}",
                "default_entity_id": f"sensor.{b}_{obj_id}",
                "name": tr[obj_id],
                "state_topic": st,
                "value_template": val_tpl,
                "device": dev,
                **avail,
            }
            if icon:
                cfg["icon"] = icon
            if unit:
                cfg["unit_of_measurement"] = unit
            if dev_cls:
                cfg["device_class"] = dev_cls
            if st_cls:
                cfg["state_class"] = st_cls
            if prec is not None:
                cfg["suggested_display_precision"] = prec
            if attr_tpl:
                cfg["json_attributes_topic"] = st
                cfg["json_attributes_template"] = attr_tpl
            return ("sensor", obj_id, cfg)

        entities = [
            (
                "binary_sensor",
                "online",
                {
                    "unique_id": f"{self.device_id}_online",
                    "default_entity_id": f"binary_sensor.{b}_online",
                    "name": tr["online"],
                    "state_topic": f"{b}/availability",
                    "payload_on": "online",
                    "payload_off": "offline",
                    "device_class": "connectivity",
                    "icon": "mdi:laptop-mac" if self.has_battery else "mdi:desktop-mac",
                    "device": dev,
                },
            ),
            sensor(
                "cpu_load", "{{ value_json.cpu_load }}",
                icon="mdi:cpu-64-bit", unit="%", st_cls="measurement", prec=1,
                attr_tpl="{{ {'load_1m': value_json.load_1m, 'load_5m': value_json.load_5m, 'load_15m': value_json.load_15m, 'ecpu_power_w': value_json.ecpu_power, 'pcpu_power_w': value_json.pcpu_power} | tojson }}",
            ),
            sensor(
                "gpu_load", "{{ value_json.gpu_load }}",
                icon="mdi:expansion-card", unit="%", st_cls="measurement", prec=0,
                attr_tpl="{{ {'renderer_pct': value_json.gpu_renderer_pct, 'tiler_pct': value_json.gpu_tiler_pct, 'in_use_mb': value_json.gpu_mem_mb, 'alloc_mb': value_json.gpu_alloc_mb} | tojson }}",
            ),
            sensor(
                "memory_usage", "{{ value_json.memory_usage }}",
                icon="mdi:memory", unit="%", st_cls="measurement", prec=1,
                attr_tpl="{{ {'used_gb': value_json.mem_used_gb, 'total_gb': value_json.mem_total_gb, 'active_gb': value_json.mem_active_gb, 'wired_gb': value_json.mem_wired_gb, 'compressed_gb': value_json.mem_compressed_gb, 'cached_gb': value_json.mem_cached_gb} | tojson }}",
            ),
            sensor(
                "system_power", "{{ value_json.system_power }}",
                icon="mdi:lightning-bolt", unit="W", dev_cls="power", st_cls="measurement", prec=1,
                attr_tpl="{{ {'telemetry_system_w': value_json.telemetry_system_w, 'adapter_dc_w': value_json.adapter_dc_power, 'adapter_rated_w': value_json.adapter_watts, 'ane_w': value_json.ane_power, 'dram_w': value_json.dram_power} | tojson }}",
            ),
            sensor(
                "cpu_power", "{{ value_json.cpu_power }}",
                icon="mdi:flash", unit="W", dev_cls="power", st_cls="measurement", prec=2,
                attr_tpl="{{ {'ecpu_w': value_json.ecpu_power, 'pcpu_w': value_json.pcpu_power, 'ane_w': value_json.ane_power, 'dram_w': value_json.dram_power} | tojson }}",
            ),
            sensor(
                "gpu_power", "{{ value_json.gpu_power }}",
                icon="mdi:flash-outline", unit="W", dev_cls="power", st_cls="measurement", prec=2,
            ),
            sensor(
                "cpu_temp", "{{ value_json.cpu_temp }}",
                icon="mdi:thermometer", unit="°C", dev_cls="temperature", st_cls="measurement", prec=1,
                attr_tpl="{{ {'max_c': value_json.cpu_temp_max} | tojson }}",
            ),
            sensor(
                "gpu_temp", "{{ value_json.gpu_temp }}",
                icon="mdi:thermometer-lines", unit="°C", dev_cls="temperature", st_cls="measurement", prec=1,
            ),
            sensor(
                "skin_temp", "{{ value_json.skin_temp }}",
                icon="mdi:thermometer-low", unit="°C", dev_cls="temperature", st_cls="measurement", prec=1,
            ),
            sensor(
                "disk_usage", "{{ value_json.disk_usage }}",
                icon="mdi:harddisk", unit="%", st_cls="measurement", prec=1,
                attr_tpl="{{ {'used_gb': value_json.disk_used_gb, 'free_gb': value_json.disk_free_gb, 'total_gb': value_json.disk_total_gb} | tojson }}",
            ),
            sensor(
                "uptime", "{{ value_json.uptime }}",
                icon="mdi:clock-outline",
                attr_tpl="{{ {'ip': value_json.ip, 'macos': value_json.macos, 'poll_interval_s': value_json.poll_interval_s} | tojson }}",
            ),
            sensor(
                "mqtt_link", "{{ value_json.mqtt_link }}",
                icon="mdi:lan-connect",
                attr_tpl="{{ {'broker': value_json.mqtt_broker, 'reason': value_json.mqtt_reason, 'ip': value_json.ip, 'poll_interval_s': value_json.poll_interval_s} | tojson }}",
            ),
        ]

        if self.has_fan:
            entities.append(
                sensor(
                    "fan_rpm", "{{ value_json.fan_rpm }}",
                    icon="mdi:fan", unit="RPM", st_cls="measurement", prec=0,
                    attr_tpl="{{ {'fan1_rpm': value_json.fan1_rpm, 'fan2_rpm': value_json.fan2_rpm, 'fan1_max': value_json.fan1_max, 'fan2_max': value_json.fan2_max} | tojson }}",
                )
            )

        if self.has_battery:
            entities.extend([
                sensor(
                    "battery_level", "{{ value_json.battery_level }}",
                    icon="mdi:battery", unit="%", dev_cls="battery", st_cls="measurement", prec=0,
                    attr_tpl="{{ {'state': value_json.battery_state, 'cycles': value_json.battery_cycles, 'health_pct': value_json.battery_health, 'temp_c': value_json.battery_temp, 'external_connected': value_json.external_connected, 'adapter_watts': value_json.adapter_watts} | tojson }}",
                ),
                sensor(
                    "battery_power", "{{ value_json.battery_power }}",
                    icon="mdi:battery-charging", unit="W", dev_cls="power", st_cls="measurement", prec=2,
                ),
                sensor(
                    "power_source", "{{ value_json.power_source }}",
                    icon="mdi:power-plug",
                    attr_tpl="{{ {'battery_state': value_json.battery_state, 'poll_interval_s': value_json.poll_interval_s, 'adapter_watts': value_json.adapter_watts} | tojson }}",
                ),
            ])

        if self.controls["brightness"]:
            entities.append((
                "number",
                "brightness",
                {
                    "unique_id": f"{self.device_id}_brightness",
                    "default_entity_id": f"number.{b}_brightness",
                    "name": tr["brightness"],
                    "state_topic": st,
                    "value_template": "{{ value_json.brightness if value_json.brightness is defined else '' }}",
                    "command_topic": f"{b}/cmd/brightness",
                    "min": 0,
                    "max": 100,
                    "step": 1,
                    "mode": "slider",
                    "unit_of_measurement": "%",
                    "icon": "mdi:brightness-6",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["volume"]:
            entities.append((
                "number",
                "volume",
                {
                    "unique_id": f"{self.device_id}_volume",
                    "default_entity_id": f"number.{b}_volume",
                    "name": tr["volume"],
                    "state_topic": st,
                    "value_template": "{{ value_json.volume if value_json.volume is defined else '' }}",
                    "command_topic": f"{b}/cmd/volume",
                    "min": 0,
                    "max": 100,
                    "step": 1,
                    "mode": "slider",
                    "unit_of_measurement": "%",
                    "icon": "mdi:volume-high",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["mute"]:
            entities.append((
                "switch",
                "mute",
                {
                    "unique_id": f"{self.device_id}_mute",
                    "default_entity_id": f"switch.{b}_mute",
                    "name": tr["mute"],
                    "state_topic": st,
                    "value_template": "{{ 'ON' if value_json.mute else 'OFF' }}",
                    "command_topic": f"{b}/cmd/mute",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "state_on": "ON",
                    "state_off": "OFF",
                    "icon": "mdi:volume-mute",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["low_power_mode"]:
            entities.append((
                "switch",
                "low_power_mode",
                {
                    "unique_id": f"{self.device_id}_low_power_mode",
                    "default_entity_id": f"switch.{b}_low_power_mode",
                    "name": tr["low_power_mode"],
                    "state_topic": st,
                    "value_template": "{{ 'ON' if value_json.low_power_mode else 'OFF' }}",
                    "command_topic": f"{b}/cmd/low_power_mode",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "state_on": "ON",
                    "state_off": "OFF",
                    "icon": "mdi:leaf",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["display_sleep"]:
            entities.append((
                "button",
                "display_sleep",
                {
                    "unique_id": f"{self.device_id}_display_sleep",
                    "default_entity_id": f"button.{b}_display_sleep",
                    "name": tr["display_sleep"],
                    "command_topic": f"{b}/cmd/display_sleep",
                    "payload_press": "PRESS",
                    "icon": "mdi:monitor-off",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["lock_screen"]:
            entities.append((
                "button",
                "lock_screen",
                {
                    "unique_id": f"{self.device_id}_lock_screen",
                    "default_entity_id": f"button.{b}_lock_screen",
                    "name": tr["lock_screen"],
                    "command_topic": f"{b}/cmd/lock_screen",
                    "payload_press": "PRESS",
                    "icon": "mdi:lock",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["sleep"]:
            entities.append((
                "button",
                "sleep",
                {
                    "unique_id": f"{self.device_id}_sleep",
                    "default_entity_id": f"button.{b}_sleep",
                    "name": tr["sleep"],
                    "command_topic": f"{b}/cmd/sleep",
                    "payload_press": "PRESS",
                    "icon": "mdi:power-sleep",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["restart"]:
            entities.append((
                "button",
                "restart",
                {
                    "unique_id": f"{self.device_id}_restart",
                    "default_entity_id": f"button.{b}_restart",
                    "name": tr["restart"],
                    "command_topic": f"{b}/cmd/restart",
                    "payload_press": "PRESS",
                    "icon": "mdi:restart",
                    "device": dev,
                    **avail,
                },
            ))

        if self.controls["shutdown"]:
            entities.append((
                "button",
                "shutdown",
                {
                    "unique_id": f"{self.device_id}_shutdown",
                    "default_entity_id": f"button.{b}_shutdown",
                    "name": tr["shutdown"],
                    "command_topic": f"{b}/cmd/shutdown",
                    "payload_press": "PRESS",
                    "icon": "mdi:power",
                    "device": dev,
                    **avail,
                },
            ))

        return entities

    def publish_discovery(self):
        ents = self._discovery_entities()
        for comp, obj_id, cfg in ents:
            topic = f"{self.prefix}/{comp}/{self.device_id}/{obj_id}/config"
            self._pub(topic, json.dumps(cfg, ensure_ascii=False), qos=1, retain=True)
        self.entity_count = len(ents)
        log(f"Published {len(ents)} HA MQTT Discovery entities")

    def _is_duplicate_cmd(self, cmd, payload):
        now = time.monotonic()
        is_power_btn = cmd in ("sleep", "restart", "shutdown")
        is_button = is_power_btn or cmd in ("display_sleep", "lock_screen")
        window = 10.0 if is_power_btn else (5.0 if is_button else 1.5)
        key = cmd if is_button else (cmd, payload)
        with self.dedup_lock:
            stale = [k for k, ts in self.recent_cmds.items() if now - ts > 15.0]
            for k in stale:
                del self.recent_cmds[k]
            last = self.recent_cmds.get(key)
            if last is not None and (now - last) < window:
                return True
            self.recent_cmds[key] = now
            return False

    def _parse_switch_payload(self, payload):
        norm = payload.strip().upper()
        if norm in ("ON", "1", "TRUE"):
            return True
        if norm in ("OFF", "0", "FALSE"):
            return False
        return None

    def _abort_sleep_state(self, reason):
        log(f"Power command aborted ({reason}) -> resuming MQTT")
        self.sleeping = False
        self._sleep_cmd_deadline = None
        self.wake_event.set()
        self.refresh_event.set()

    def _run_power_cmd(self, cmd_name, primary_cmd, fallback_cmd=None):
        log(f"Remote {cmd_name} requested -> publishing offline & disconnecting")
        self.sleeping = True
        self._sleep_cmd_deadline = time.monotonic() + 30.0
        self.publish_offline_blocking()
        self._disconnect_client()
        cmds = [primary_cmd] + ([fallback_cmd] if fallback_cmd else [])
        last_err = "failed"
        for argv in cmds:
            try:
                res = subprocess.run(argv, capture_output=True, text=True, timeout=5, check=False)
            except Exception as exc:
                last_err = f"{argv[0]}: {exc}"
                log(f"{cmd_name} ({argv[0]}) exception: {exc}")
                continue
            err_txt = res.stderr.strip()[:120]
            log(f"{cmd_name} ({argv[0]}) -> rc={res.returncode} {err_txt}".rstrip())
            if res.returncode == 0:
                return
            last_err = f"{argv[0]} rc={res.returncode}"
        self._abort_sleep_state(last_err)

    def _handle_command(self, cmd, payload):
        if not self.controls.get(cmd, False):
            return
        want_switch = None
        if cmd in ("mute", "low_power_mode"):
            want_switch = self._parse_switch_payload(payload)
            if want_switch is None:
                log(f"Ignoring invalid {cmd} payload: {payload!r}")
                return
        if self._is_duplicate_cmd(cmd, payload):
            log(f"Dedup skipped echoed cmd={cmd} payload={payload!r}")
            return
        log(f"CMD recv: {cmd}={payload!r}")
        try:
            if cmd == "brightness":
                val = max(0, min(100, int(round(float(payload)))))
                rc = self.native.set_brightness(val)
                log(f"set_brightness({val}) -> rc={rc}")
                self.refresh_event.set()
            elif cmd == "volume":
                val = max(0, min(100, int(round(float(payload)))))
                rc = self.native.set_volume(val)
                log(f"set_volume({val}) -> rc={rc}")
                self.refresh_event.set()
            elif cmd == "mute":
                rc = self.native.set_mute(want_switch)
                log(f"set_mute({want_switch}) -> rc={rc}")
                self.refresh_event.set()
            elif cmd == "low_power_mode":
                res = subprocess.run(
                    ["/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "lowpowermode", "1" if want_switch else "0"],
                    capture_output=True, text=True, timeout=5, check=False,
                )
                log(f"low_power_mode({want_switch}) -> rc={res.returncode} {res.stderr.strip()[:120]}")
                self.refresh_event.set()
            elif cmd == "display_sleep":
                res = subprocess.run(["/usr/bin/pmset", "displaysleepnow"], capture_output=True, text=True, timeout=5, check=False)
                log(f"display_sleep -> rc={res.returncode}")
            elif cmd == "lock_screen":
                rc = self.native.lock_screen()
                log(f"lock_screen -> rc={rc}")
            elif cmd == "sleep":
                self._run_power_cmd("sleep", ["/usr/bin/pmset", "sleepnow"])
            elif cmd == "restart":
                self._run_power_cmd(
                    "restart",
                    ["/usr/bin/sudo", "-n", "/sbin/shutdown", "-r", "now"],
                    ["/usr/bin/osascript", "-e", 'tell application "System Events" to restart'],
                )
            elif cmd == "shutdown":
                self._run_power_cmd(
                    "shutdown",
                    ["/usr/bin/sudo", "-n", "/sbin/shutdown", "-h", "now"],
                    ["/usr/bin/osascript", "-e", 'tell application "System Events" to shut down'],
                )
        except Exception as exc:
            log(f"Command {cmd} failed: {exc}")

    def _connect_endpoint(self, ep, reason, keep_existing=False):
        if not keep_existing:
            self._disconnect_client()
        cli_id = f"{self.device_id}-{os.getpid()}"
        cli = mqtt.Client(callback_api_version=mqtt.CallbackAPIVersion.VERSION2, client_id=cli_id)
        if ep.get("username"):
            cli.username_pw_set(ep["username"], ep.get("password", ""))
        if ep.get("tls"):
            cli.tls_set(cert_reqs=ssl.CERT_REQUIRED)
        cli.will_set(f"{self.base}/availability", "offline", qos=1, retain=True)
        cli.reconnect_delay_set(min_delay=2, max_delay=30)

        ready = threading.Event()
        candidate_cancelled = threading.Event()
        connect_error = []
        cmd_prefix = f"{self.base}/cmd/"

        def on_connect(client, userdata, flags, reason_code, properties):
            if reason_code == 0:
                old_cli = None
                with self.client_lock:
                    if self.sleeping or self.stop_event.is_set() or self._stopping:
                        if not ready.is_set():
                            connect_error.append("cancelled")
                            ready.set()
                        return
                    if keep_existing:
                        if self.client is not client:
                            if candidate_cancelled.is_set():
                                return
                            old_cli = self.client
                            self.client = client
                    elif self.client is not client:
                        return
                    self.connected = True
                    self._active_ep = ep
                    self.active_link = ep.get("name", "MQTT")
                    self.active_broker = f"{ep['host']}:{ep['port']}"
                    self.active_reason = reason
                if ep is self.primary:
                    self._cached_ip_ts = None
                if old_cli is not None and old_cli is not client:
                    self._stop_client_obj(old_cli)
                log(f"MQTT connected via {self.active_link} ({self.active_broker}, {reason})")
                client.subscribe(f"{cmd_prefix}#", qos=1)
                client.publish(f"{self.base}/availability", "online", qos=1, retain=True)
                self._last_avail_ts = time.monotonic()
                self.publish_discovery()
                self.refresh_event.set()
                ready.set()
            else:
                log(f"MQTT connect rejected ({ep.get('name')}): {reason_code}")
                with self.client_lock:
                    if self.client is client:
                        self.connected = False
                if not ready.is_set():
                    connect_error.append(reason_code)
                    ready.set()

        def on_disconnect(client, userdata, flags, reason_code, properties):
            with self.client_lock:
                if self.client is not client:
                    return
                self.connected = False
            if not self.sleeping and not self.stop_event.is_set() and not self._stopping:
                log(f"MQTT disconnected ({ep.get('name')}): rc={reason_code}")
                self.refresh_event.set()

        def on_message(client, userdata, msg):
            if not msg.topic.startswith(cmd_prefix):
                return
            cmd = msg.topic[len(cmd_prefix):]
            if not self.controls.get(cmd, False):
                return
            payload = msg.payload.decode("utf-8", errors="replace").strip()
            threading.Thread(target=self._handle_command, args=(cmd, payload), daemon=True).start()

        cli.on_connect = on_connect
        cli.on_disconnect = on_disconnect
        cli.on_message = on_message

        if not keep_existing:
            with self.client_lock:
                self.client = cli
        try:
            cli.connect(ep["host"], int(ep["port"]), keepalive=60)
            cli.loop_start()
        except Exception as exc:
            log(f"MQTT connect failed ({ep.get('name')} {ep['host']}:{ep['port']}): {exc}")
            with self.client_lock:
                candidate_cancelled.set()
                if not keep_existing and self.client is cli:
                    self.client = None
                    self.connected = False
                    self._active_ep = None
            self._stop_client_obj(cli)
            return False

        if not ready.wait(timeout=8.0) or connect_error:
            with self.client_lock:
                candidate_cancelled.set()
                if self.client is cli:
                    self.client = None
                    self.connected = False
                    self._active_ep = None
            if not connect_error:
                log(f"MQTT connect timed out ({ep.get('name')})")
            self._stop_client_obj(cli)
            return False
        return True

    def _try_failback_to_primary(self):
        if tcp_reachable(self.primary["host"], self.primary["port"], timeout=1.5):
            log("LAN broker reachable again -> switching back to primary")
            return self._connect_endpoint(self.primary, self.tr["reason_lan_back"], keep_existing=True)
        return False

    def _choose_and_connect(self, reason):
        if tcp_reachable(self.primary["host"], self.primary["port"], timeout=1.5):
            if self._connect_endpoint(self.primary, reason):
                return True
        if self.fallback and tcp_reachable(self.fallback["host"], self.fallback["port"], timeout=3.0):
            if self._connect_endpoint(self.fallback, f"{reason} ({self.tr['reason_failover']})"):
                return True
        return False

    def collect_and_publish(self):
        with self.collect_lock:
            if not self.connected or self.sleeping:
                return
            data = self.native.sample()
            ok = data.pop("_ok", None) or {}
            pwr_keys = ("cpu_power", "gpu_power", "ane_power", "dram_power", "ecpu_power", "pcpu_power")
            if ok.get("pwr"):
                self._last_power = {k: data[k] for k in pwr_keys if k in data}
            elif self._last_power:
                data.update(self._last_power)
            else:
                for k in pwr_keys:
                    data.pop(k, None)
            if "sys_w" in ok and not ok.get("sys_w"):
                data.pop("system_power", None)
            if "pdtr" in ok and not ok.get("pdtr"):
                data.pop("adapter_dc_power", None)
            if "cpu_t" in ok and not ok.get("cpu_t"):
                data.pop("cpu_temp", None)
                data.pop("cpu_temp_max", None)
            if "gpu_t" in ok and not ok.get("gpu_t"):
                data.pop("gpu_temp", None)
            if "skin_t" in ok and not ok.get("skin_t"):
                data.pop("skin_temp", None)
            if "bat_t" in ok and not ok.get("bat_t"):
                data.pop("battery_temp", None)
            if "bat_p" in ok and not ok.get("bat_p"):
                data.pop("battery_power", None)
            if data.get("brightness", 0) < 0:
                data.pop("brightness", None)
            if data.get("volume", 0) < 0:
                data.pop("volume", None)

            now = time.monotonic()
            if now - self._last_avail_ts >= 60.0:
                self._pub(f"{self.base}/availability", "online", qos=0, retain=True)
                self._last_avail_ts = now

            if self._on_fallback():
                ip_val = ""
            else:
                if self._cached_ip_ts is None or (now - self._cached_ip_ts >= 60.0):
                    self._cached_ip = get_lan_ip(self.primary["host"], self.primary["port"])
                    self._cached_ip_ts = now
                ip_val = self._cached_ip
            if self.has_battery:
                self.on_ac = bool(data.get("external_connected", self.on_ac))
            else:
                self.on_ac = True
            self._localize_power(data)
            interval = int(self.ac_interval if self.on_ac else self.battery_interval)
            data["mqtt_link"] = self.active_link or "?"
            data["mqtt_broker"] = self.active_broker
            data["mqtt_reason"] = self.active_reason
            data["poll_interval_s"] = interval
            data["ip"] = ip_val
            data["macos"] = self.sw_version
            with self.state_lock:
                self.last_state = dict(data)
                self.last_publish_ts = time.time()
            self._pub(f"{self.base}/state", json.dumps(data, ensure_ascii=False), qos=0, retain=True)

    def _status_payload(self):
        with self.state_lock:
            telemetry = dict(self.last_state)
            last_ts = self.last_publish_ts
        return json.dumps(
            {
                "pid": os.getpid(),
                "device_name": self.device_name,
                "device_id": self.device_id,
                "base_topic": self.base,
                "connected": self.connected,
                "active_link": self.active_link or "",
                "active_broker": self.active_broker,
                "active_reason": self.active_reason,
                "on_ac": self.on_ac,
                "poll_interval_s": int(self.ac_interval if self.on_ac else self.battery_interval),
                "entity_count": self.entity_count,
                "last_publish_ts": last_ts,
                "telemetry": telemetry,
            },
            ensure_ascii=False,
        ).encode("utf-8")

    def _status_socket_loop(self):
        sock_path = self.status_socket_path
        try:
            os.makedirs(os.path.dirname(sock_path), mode=0o700, exist_ok=True)
            if os.path.exists(sock_path):
                os.unlink(sock_path)
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(sock_path)
            os.chmod(sock_path, 0o600)
            srv.listen(4)
            srv.settimeout(1.0)
            self._status_sock = srv
        except OSError as exc:
            log(f"status socket disabled: {exc}")
            return

        try:
            while not self.stop_event.is_set():
                try:
                    conn, _ = srv.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                try:
                    conn.settimeout(1.0)
                    conn.sendall(self._status_payload())
                except OSError:
                    pass
                finally:
                    try:
                        conn.close()
                    except OSError:
                        pass
        finally:
            try:
                srv.close()
            except OSError:
                pass
            self._status_sock = None
            try:
                if os.path.exists(sock_path):
                    os.unlink(sock_path)
            except OSError:
                pass

    def _powerwatch_loop(self):
        if not os.path.exists(self.powerwatch_bin):
            log("powerwatch binary missing; sleep/power-source listener disabled")
            return
        while not self.stop_event.is_set() and not self._stopping:
            proc = None
            try:
                proc = subprocess.Popen(
                    [self.powerwatch_bin],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    bufsize=1,
                )
                self.powerwatch_proc = proc
                for line in proc.stdout:
                    ev = line.strip()
                    if ev == "READY":
                        log("powerwatch ready")
                    elif ev == "POWER_AC":
                        if not self.on_ac:
                            log(f"Power source -> AC (interval={int(self.ac_interval)}s)")
                        self.on_ac = True
                        self.refresh_event.set()
                    elif ev == "POWER_BATTERY" and self.has_battery:
                        if self.on_ac:
                            log(f"Power source -> Battery (interval={int(self.battery_interval)}s)")
                        self.on_ac = False
                        self.refresh_event.set()
                    elif ev == "WILL_SLEEP":
                        log("System entering sleep -> publishing offline & disconnecting")
                        self._sleep_cmd_deadline = None
                        self.sleeping = True
                        self.publish_offline_blocking()
                        self._disconnect_client()
                        if proc.stdin is not None:
                            try:
                                proc.stdin.write("ACK_SLEEP\n")
                                proc.stdin.flush()
                            except OSError:
                                pass
                    elif ev == "DID_WAKE":
                        log("System woke up -> resetting baselines & reconnecting")
                        self._sleep_cmd_deadline = None
                        self.native.reset_baselines()
                        self.sleeping = False
                        self.wake_event.set()
                    elif ev:
                        log(f"powerwatch: {ev}")
                    if self.stop_event.is_set() or self._stopping:
                        break
            except Exception as exc:
                log(f"powerwatch error: {exc}")
            finally:
                self.powerwatch_proc = None
                if proc is not None:
                    for pipe in (proc.stdin, proc.stdout):
                        if pipe is not None:
                            try:
                                pipe.close()
                            except OSError:
                                pass
                    if proc.poll() is None:
                        try:
                            proc.terminate()
                        except OSError:
                            pass
                        try:
                            proc.wait(timeout=1.5)
                        except subprocess.TimeoutExpired:
                            try:
                                proc.kill()
                            except OSError:
                                pass
                            try:
                                proc.wait(timeout=2.0)
                            except subprocess.TimeoutExpired:
                                pass
                    else:
                        try:
                            rc = proc.wait(timeout=0.5)
                            if rc not in (0, None) and not self.stop_event.is_set() and not self._stopping:
                                log(f"powerwatch exited rc={rc}")
                        except subprocess.TimeoutExpired:
                            pass
            if not self.stop_event.is_set() and not self._stopping:
                self.stop_event.wait(3.0)

    def _on_signal(self, signum, frame):
        self._stop_signal = signum
        self._stopping = True

    def shutdown(self, signum=None, frame=None):
        with self._shutdown_lock:
            if self._shutdown_done:
                return
            self._shutdown_done = True
        sig = signum if signum is not None else self._stop_signal
        log(f"Shutting down (signal={sig})")
        self._stopping = True
        self.stop_event.set()
        self.wake_event.set()
        self.refresh_event.set()
        self.publish_offline_blocking()
        self._disconnect_client()
        if self._status_sock is not None:
            try:
                self._status_sock.close()
            except OSError:
                pass
        try:
            if os.path.exists(self.status_socket_path):
                os.unlink(self.status_socket_path)
        except OSError:
            pass
        proc = self.powerwatch_proc
        if proc is not None:
            try:
                proc.terminate()
            except Exception:
                pass
        pw_thread = self._pw_thread
        if pw_thread is not None and pw_thread is not threading.current_thread():
            pw_thread.join(timeout=2.5)
        if proc is not None and proc.poll() is None:
            try:
                proc.kill()
            except OSError:
                pass
            try:
                proc.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                pass
        try:
            self.native.cleanup()
        except Exception:
            pass

    def run(self):
        prev_sigterm = signal.signal(signal.SIGTERM, self._on_signal)
        prev_sigint = signal.signal(signal.SIGINT, self._on_signal)
        wake_r, wake_w = os.pipe()
        os.set_blocking(wake_w, False)
        prev_wakeup_fd = signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)

        def _wake_listener():
            try:
                while True:
                    data = os.read(wake_r, 1)
                    if not data:
                        break
                    if self._stopping:
                        self.stop_event.set()
                        self.wake_event.set()
                        self.refresh_event.set()
                        break
            except OSError:
                pass

        wake_thread = threading.Thread(target=_wake_listener, daemon=True)
        wake_thread.start()

        self._pw_thread = threading.Thread(target=self._powerwatch_loop, daemon=True)
        self._pw_thread.start()
        threading.Thread(target=self._status_socket_loop, daemon=True).start()

        last_lan_probe = time.monotonic()
        last_tick = 0.0
        first_connect = True

        log("apple-silicon-ha-mqtt started")
        try:
            while not self.stop_event.is_set() and not self._stopping:
                if self.sleeping:
                    deadline = self._sleep_cmd_deadline
                    wait_t = 5.0
                    if deadline is not None:
                        rem = deadline - time.monotonic()
                        if rem <= 0:
                            log("Power command did not trigger system sleep within timeout; resuming MQTT")
                            self.sleeping = False
                            self._sleep_cmd_deadline = None
                            self.refresh_event.set()
                            continue
                        wait_t = min(5.0, rem)
                    self.wake_event.wait(timeout=wait_t)
                    self.wake_event.clear()
                    continue

                if not self.connected:
                    reason = self.tr["reason_start"] if first_connect else self.tr["reason_reconnect"]
                    if not self._choose_and_connect(reason):
                        log("No MQTT broker reachable; retrying in 10s")
                        if not self._stopping:
                            self.stop_event.wait(10.0)
                        continue
                    first_connect = False
                    last_lan_probe = time.monotonic()
                    last_tick = 0.0
                    continue

                now = time.monotonic()
                if self._on_fallback():
                    if now - last_lan_probe >= self.lan_probe_interval:
                        last_lan_probe = now
                        if self._try_failback_to_primary():
                            last_tick = 0.0
                            continue

                interval = self.ac_interval if self.on_ac else self.battery_interval
                if self.refresh_event.is_set() or (now - last_tick >= interval):
                    self.refresh_event.clear()
                    last_tick = time.monotonic()
                    try:
                        self.collect_and_publish()
                    except Exception as exc:
                        log(f"Telemetry error: {exc}")

                now = time.monotonic()
                interval = self.ac_interval if self.on_ac else self.battery_interval
                wait_sec = max(0.2, (last_tick + interval) - now)
                if self._on_fallback():
                    probe_wait = max(0.2, (last_lan_probe + self.lan_probe_interval) - now)
                    wait_sec = min(wait_sec, probe_wait)
                self.refresh_event.wait(timeout=wait_sec)
        finally:
            try:
                signal.set_wakeup_fd(prev_wakeup_fd)
            except (ValueError, OSError):
                pass
            try:
                os.close(wake_w)
            except OSError:
                pass
            wake_thread.join(timeout=1.0)
            try:
                os.close(wake_r)
            except OSError:
                pass
            signal.signal(signal.SIGTERM, prev_sigterm)
            signal.signal(signal.SIGINT, prev_sigint)
            self.shutdown(signum=self._stop_signal)

        log("apple-silicon-ha-mqtt stopped")


def main():
    parser = argparse.ArgumentParser(description="Native Apple Silicon telemetry and control daemon for Home Assistant MQTT")
    parser.add_argument(
        "--config",
        default=os.environ.get("APPLE_SILICON_HA_MQTT_CONFIG", DEFAULT_CONFIG_PATH),
        help="Path to config.json",
    )
    args = parser.parse_args()
    cfg_path = os.path.expanduser(args.config)
    with open(cfg_path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    daemon = MacHADaemon(cfg, config_path=cfg_path)
    daemon.run()


if __name__ == "__main__":
    main()
