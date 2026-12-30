[中文](README.zh-CN.md)

Low-power hardware telemetry and remote control daemon for Apple Silicon Macs (M1 and later) over Home Assistant MQTT discovery.

## Features

- Reads `IOReport` energy counters (CPU, E-cores, P-cores, GPU, ANE, DRAM), `AppleSMC` sensors with `IOHID` thermal fallback, `AGXAccelerator` GPU utilization, `AppleSmartBattery`, `DisplayServices`, and `CoreAudio` inside one C shared library (`libmac_native.dylib`).
- Does not spawn `powermetrics` or per-tick shell subprocesses.
- Adjusts polling automatically by power source (default 5 s on AC, 25 s on battery) and sleeps until the next tick instead of polling in a short loop.
- Hooks `IORegisterForSystemPower` (`apple-silicon-ha-powerwatch`) to publish `offline` and disconnect before sleep, then resets energy/CPU baselines on wake.
- Skips fan entities on fanless Macs, battery entities on desktop Macs, and display brightness on Macs without a built-in screen.
- Supports a primary LAN broker with an optional TLS fallback broker (such as HiveMQ Cloud) and probes the LAN broker every 60 s to switch back.
- Deduplicates echoed MQTT commands so bidirectional broker bridges do not trigger commands twice.
- Publishes one retained JSON payload per tick to `<base_topic>/state` and uses `default_entity_id` for Home Assistant 2026.x.

## Measured Overhead

Tested on MacBook Pro 16" (M1 Pro, 16 GB RAM, macOS 26.6.2) over 4 min 17 s including live slider and switch tests:

- `daemon.py`: 0.0% instantaneous CPU, 0.63 s delta CPU after startup (~0.25% of one E-core), 22.7 MB RSS.
- `apple-silicon-ha-powerwatch`: 0.02 s total CPU, 5.2 MB RSS.
- `AppleSiliconHaBar.app` (optional): 1.5 MB bundle (362 KB binary), 36.9 MB RSS on startup, 27.7 MB RSS / 0.0% CPU settled with the settings window closed (0 timers running when menu and window are closed).

## Requirements

- Apple Silicon Mac (`arm64`) running macOS 13 or later.
- Xcode Command Line Tools (`xcode-select --install`).
- Python 3 (`python3`).
- An MQTT broker connected to Home Assistant (such as Mosquitto).

## Install

```bash
git clone https://github.com/KSLengYu/apple-silicon-ha-mqtt.git
cd apple-silicon-ha-mqtt
chmod +x install.sh uninstall.sh
./install.sh
```

`install.sh` compiles `libmac_native.dylib` and `apple-silicon-ha-powerwatch`, creates `~/.local/share/apple-silicon-ha-mqtt/venv` with `paho-mqtt`, copies `config.example.json` to `~/.config/apple-silicon-ha-mqtt/config.json` (`0600`), and writes `~/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist` with `LimitLoadToSessionType=Aqua` and `ProcessType=Background`.

Edit `~/.config/apple-silicon-ha-mqtt/config.json` with your broker address and credentials, then start the daemon:

```bash
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist
```

Logs go to `~/Library/Logs/apple-silicon-ha-mqtt.log`.

## Optional Menu Bar App

`menubar/` builds **AppleSiliconHaBar.app**, a native AppKit companion compiled with system `swiftc` (no Xcode project, no Electron, no third-party dependencies). The headless `launchd` daemon stays separate.

Install both the daemon and menu bar app:

```bash
./install.sh --with-menubar
```

Or build and install only the menu bar app on an existing setup:

```bash
./menubar/build-menubar.sh --install --autostart
```

What it provides:

- Live telemetry in the menu bar dropdown and Overview tab over a local read-only `status.sock` (`0600`, zero disk writes).
- Four native tabs: Overview (start/stop/restart, login items), MQTT & Polling (primary LAN + fallback TLS forms with native MQTT v3.1.1 CONNECT/CONNACK test), Controls (9 checkboxes matching `controls`), and Logs (200-line tail with auto-follow).
- Saves config atomically with `0600` permissions while preserving unknown JSON keys.
- Supports custom paths via CLI flags (`--config`, `--label`, `--plist`, `--log`, `--status-socket`), `Info.plist` keys (`ASHAProfile*`), or `~/.config/apple-silicon-ha-mqtt/menubar-profile.json`.

## Configuration

| Key | Default | Notes |
| --- | --- | --- |
| `device_name` | auto | Home Assistant device display name. |
| `device_id` | auto | MQTT discovery device identifier. |
| `base_topic` | auto | Topic prefix (`<base_topic>/state`, `<base_topic>/cmd/...`). |
| `discovery_prefix` | `homeassistant` | Home Assistant MQTT discovery topic prefix. |
| `language` | `en` | `en` or `zh` entity names and power state labels. |
| `ac_interval` | `5` | Seconds between updates on AC power. |
| `battery_interval` | `25` | Seconds between updates on battery power. |
| `lan_probe_interval` | `60` | Seconds between LAN recovery probes while on fallback. |
| `controls` | see example | Enable or disable individual controls (`low_power_mode`, `restart`, and `shutdown` default to `false`). |
| `primary` | required | Primary MQTT broker (`tls: false` for LAN Mosquitto). |
| `fallback` | `null` | Optional TLS cloud broker for automatic failover outside LAN. |

Example `fallback` block (such as HiveMQ Cloud bridged to Mosquitto):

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

### Low Power Mode, Restart, and Shut Down (Optional)

Remote `low_power_mode`, `restart`, and `shutdown` default to `false`. `restart` and `shutdown` try `sudo -n /sbin/shutdown` first and fall back to `osascript` (`System Events`) if `sudoers` is not configured. To allow only these commands without a password, run `sudo visudo -f /etc/sudoers.d/apple-silicon-ha-mqtt`:

```text
YOUR_USERNAME ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1, /sbin/shutdown -r now, /sbin/shutdown -h now
```

Then enable the keys you want under `controls` in `config.json` and restart the LaunchAgent.

### Wake-on-LAN in Home Assistant

Add a `wake_on_lan` switch in Home Assistant `configuration.yaml` to wake a sleeping Mac and put it back to sleep (enable "Wake for network access" in macOS Energy/Battery settings):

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

Apple Silicon Macs support Wake-on-LAN from sleep only, not cold boot from full shutdown.

## Dashboard Example

See `examples/lovelace-card.yaml` for a Home Assistant Sections grid card that hides itself when `binary_sensor.<base_topic>_online` is `off`.

## Uninstall

```bash
./uninstall.sh
# Or also delete ~/.config/apple-silicon-ha-mqtt:
./uninstall.sh --purge
```

## Limitations

- Apple Silicon only; Intel Macs are not supported.
- Uses private macOS interfaces (`libIOReport.dylib`, `DisplayServices.framework`, `SACLockScreenImmediate` from `login.framework`, and `IOHIDEventSystemClient` fallback), so future major macOS updates can break individual sensors or actions.
- Directly hardware-tested on MacBook Pro 16" (M1 Pro, macOS 26.6.2). M2-M6+ rely on dynamic `IOReport` channel prefix matching, `AGXAccelerator`/`IOAccelerator` lookup, expanded SMC key tables, and `IOHID` thermal fallback (`tdie`, `eACC`/`pACC`/`SOC`/`GPU MTR Temp`), and have not been hardware-tested on M5/M6 yet.
- `apple-silicon-ha-mqtt` and `AppleSiliconHaBar.app` are ad-hoc signed and not sandboxed for Mac App Store distribution.
- Building `AppleSiliconHaBar.app` requires `swiftc` from Xcode Command Line Tools and macOS 13 or later.
- On notched MacBooks with a crowded menu bar, macOS may place the new status item behind the notch; run `open ~/Applications/AppleSiliconHaBar.app` directly (single-instance guard brings up the settings window).
- If the network drops abruptly without a TCP RST, MQTT disconnect detection relies on the 60 s keepalive timeout before switching to `fallback`.

## Changelog

- **v0.2.2** (2026-12-31): Re-publish retained `availability = online` every 60 s during regular telemetry ticks (zero extra wakeups) so Home Assistant recovers automatically if a Cloud MQTT bridge hiccups or restarts.
- **v0.2.1** (2026-12-31): Switched `AppIcon.icns` and `trayTemplate` icons to a minimal single-line ECG + green status dot design (pure CoreGraphics vector, shared with [win-lhm-ha-mqtt](https://github.com/KSLengYu/win-lhm-ha-mqtt)); added companion repo link.
- **v0.2** (2026-12-31): Added read-only `status.sock` (`0600`) to `daemon.py`; added optional native AppKit **AppleSiliconHaBar.app** (1.5 MB bundle, 362 KB binary, 4 tabs, native MQTT CONNECT/CONNACK tester, separate `AppIcon.icns` and 1x/2x `trayTemplate` icons); added `--with-menubar` flag to `install.sh` and cleanup to `uninstall.sh`.
- **v0.1**: Initial Apple Silicon low-power MQTT daemon with `libmac_native.dylib` and `apple-silicon-ha-powerwatch`.

## Related

- Windows companion (same icon and MQTT conventions): [KSLengYu/win-lhm-ha-mqtt](https://github.com/KSLengYu/win-lhm-ha-mqtt)

## License

MIT
