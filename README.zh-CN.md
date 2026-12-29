[English](README.md)

给 Apple Silicon Mac（M1 及以上）接入 Home Assistant MQTT 自动发现的低功耗硬件监控与远程控制守护进程。

## 做了什么

- 全部采集集中在单个 C 动态库 `libmac_native.dylib` 内完成：通过 `IOReport` 读取 CPU/E 核/P 核/GPU/ANE/DRAM 能耗计数器，通过 `AppleSMC` 读温度和风扇（缺键时自动回退 `IOHID` 热敏传感器），通过 `AGXAccelerator` 读 GPU 负载，通过 `DisplayServices` 和 `CoreAudio` 读写亮度、音量、静音。
- 不调用 `powermetrics`，常规采样不起任何子进程。
- 按供电状态自动调整频率（默认插电 5 秒、电池 25 秒），主循环直接睡到下一轮，不做短周期空轮询。
- 通过 `apple-silicon-ha-powerwatch` 监听 `IORegisterForSystemPower`，休眠前发 `offline` 并断开连接，唤醒后重置能耗和 CPU 基线。
- 自动探测硬件能力：MacBook Air 等无风扇机型不注册风扇实体，Mac mini/Studio 等无电池或无内建屏机型不注册电池和亮度实体。
- 支持局域网主 Broker 加可选公网 TLS 备用 Broker（如 HiveMQ Cloud），断网自动切换，之后每 60 秒探测一次局域网并切回。
- 对收到的 MQTT 命令做去重，防止双向桥接（`topic # both 0`）把同一条指令执行两遍。
- 每轮只往 `<base_topic>/state` 发 1 条保留 JSON 消息，发现配置使用 `default_entity_id`（适配 Home Assistant 2026.x）。

## 实测开销

在 MacBook Pro 16"（M1 Pro，16 GB，macOS 26.6.2）连续运行 4 分 17 秒（含拖动亮度和开关低电量模式）：

- `daemon.py`：瞬时 CPU 0.0%，启动后新增累计 CPU 0.63 秒（约单个能效核 0.25%），RSS 22.7 MB。
- `apple-silicon-ha-powerwatch`：累计 CPU 0.02 秒，RSS 5.2 MB。

## 环境要求

- Apple Silicon Mac（`arm64`），macOS 13 及以上。
- Xcode 命令行工具（`xcode-select --install`）。
- `python3`。
- 已接入 Home Assistant 的 MQTT Broker（如 Mosquitto）。

## 安装

```bash
git clone https://github.com/KSLengYu/apple-silicon-ha-mqtt.git
cd apple-silicon-ha-mqtt
chmod +x install.sh uninstall.sh
./install.sh
```

执行 `install.sh` 会编译 `libmac_native.dylib` 和 `apple-silicon-ha-powerwatch`，在 `~/.local/share/apple-silicon-ha-mqtt/venv` 安装 `paho-mqtt`，把 `config.example.json` 复制到 `~/.config/apple-silicon-ha-mqtt/config.json`（权限 `0600`），并写入 `~/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist`（`Aqua` 会话、`Background` 优先级）。

把你的 MQTT 地址和账号密码填进 `~/.config/apple-silicon-ha-mqtt/config.json`，然后启动：

```bash
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist
```

日志在 `~/Library/Logs/apple-silicon-ha-mqtt.log`。

## 配置说明

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `device_name` | 自动 | Home Assistant 设备显示名称。 |
| `device_id` | 自动 | MQTT 自动发现设备 ID。 |
| `base_topic` | 自动 | 主题前缀（`<base_topic>/state`、`<base_topic>/cmd/...`）。 |
| `language` | `en` | `en` 或 `zh`，控制实体名称与供电状态文案。 |
| `ac_interval` | `5` | 插电时的刷新间隔（秒）。 |
| `battery_interval` | `25` | 电池模式下的刷新间隔（秒）。 |
| `lan_probe_interval` | `60` | 走备用公网链路时探测局域网恢复的间隔（秒）。 |
| `controls` | 见示例 | 开关各项远程控制（`low_power_mode` 默认 `false`）。 |
| `primary` | 必填 | 主 MQTT Broker（局域网 Mosquitto 通常 `tls: false`）。 |
| `fallback` | `null` | 可选的公网 TLS 备用 Broker，离开局域网时自动接管。 |

`fallback` 示例（例如和本地 Mosquitto 做了桥接的 HiveMQ Cloud）：

```json
"fallback": {
  "name": "Cloud",
  "host": "your-cluster.example.com",
  "port": 8883,
  "username": "YOUR_CLOUD_USER",
  "password": "YOUR_CLOUD_PASSWORD",
  "tls": true
}
```

### 低电量模式、重启与关机（可选）

`low_power_mode`、`restart`、`shutdown` 默认都是 `false`。`restart` 和 `shutdown` 会优先执行 `sudo -n /sbin/shutdown`，未配 `sudoers` 时回退到 `osascript`（`System Events`）。想免密只放行这几条命令，可运行 `sudo visudo -f /etc/sudoers.d/apple-silicon-ha-mqtt`：

```text
YOUR_USERNAME ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1, /sbin/shutdown -r now, /sbin/shutdown -h now
```

然后把 `config.json` 的 `controls` 里对应项改为 `true` 并重启 LaunchAgent。

### 在 Home Assistant 里配网络唤醒（Wake-on-LAN）

在 macOS 电池/节能设置中打开“唤醒以供网络访问”，再往 Home Assistant `configuration.yaml` 加一个 `wake_on_lan` 开关：

```yaml
wake_on_lan:

switch:
  - platform: wake_on_lan
    name: "Mac Power"
    mac: "AA-BB-CC-DD-EE-FF"
    host: "mac.local"
    turn_off:
      service: button.press
      target:
        entity_id: button.mac_apple_silicon_sleep
```

Apple Silicon 只支持从休眠状态通过 WoL 唤醒，不支持彻底关机后的冷开机。

## 面板示例

`examples/lovelace-card.yaml` 提供了一份 Home Assistant Sections 卡片模板，`binary_sensor.<base_topic>_online` 为 `off` 时自动隐藏整组卡片。

## 卸载

```bash
./uninstall.sh
# 连同 ~/.config/apple-silicon-ha-mqtt 一起删除：
./uninstall.sh --purge
```

## 局限

- 仅支持 Apple Silicon，不支持 Intel Mac。
- 用到了 macOS 私有接口（`libIOReport.dylib`、`DisplayServices.framework`、`login.framework` 的 `SACLockScreenImmediate` 以及 `IOHIDEventSystemClient` 回退），后续 macOS 大版本升级可能影响部分指标或控制。
- 目前只在 MacBook Pro 16"（M1 Pro，macOS 26.6.2）完成真机实测；M2–M6+ 依赖动态 `IOReport` 通道前缀、`AGXAccelerator`/`IOAccelerator` 回退、扩展 SMC 键表和 `IOHID` 热敏回退（`tdie`、`eACC`/`pACC`/`SOC`/`GPU MTR Temp`），尚未在 M5/M6 真机验证。
- 如果网络直接掉线且没收到 TCP RST，需要等 MQTT 60 秒 keepalive 超时后才会切到 `fallback`（普通断 Wi-Fi 通常几秒内触发）。
- 未签名，不支持上架 Mac App Store。

## 许可

MIT
