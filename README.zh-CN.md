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
- `AppleSiliconHaBar.app`（可选）：应用包 1.5 MB（二进制 362 KB），刚启动时 RSS 36.9 MB，关掉设置窗稳定后回落到 27.7 MB RSS / 0.0% CPU（菜单和设置窗关闭时无任何定时器运行）。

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

## 可选菜单栏工具

`menubar/` 提供 **AppleSiliconHaBar.app**，直接用系统 `swiftc` 编译原生 AppKit，不需要 Xcode 工程、Electron 或第三方库。后台 `launchd` 守护进程保持独立运行。

安装守护进程和菜单栏应用：

```bash
./install.sh --with-menubar
```

已有环境单独编译安装菜单栏：

```bash
./menubar/build-menubar.sh --install --autostart
```

包含以下内容：

- 通过本地只读 `status.sock`（权限 `0600`，不写盘）读取实时数据，展示在菜单栏下拉菜单和总览页。
- 4 个原生标签页：总览与服务（启动/停止/重启、开机自启）、MQTT 与采样（主备链路配置与原生 MQTT v3.1.1 CONNECT/CONNACK 测试）、远程控制（9 项开关）、运行日志（尾部 200 行与自动跟随）。
- 保存配置时原子写入并保持 `0600` 权限，保留未修改的其他 JSON 字段。
- 支持通过启动参数（`--config`、`--label`、`--plist`、`--log`、`--status-socket`）、`Info.plist`（`ASHAProfile*`）或 `~/.config/apple-silicon-ha-mqtt/menubar-profile.json` 指定自定义路径。

## 配置说明

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `device_name` | 自动 | Home Assistant 设备显示名称。 |
| `device_id` | 自动 | MQTT 自动发现设备 ID。 |
| `base_topic` | 自动 | 主题前缀（`<base_topic>/state`、`<base_topic>/cmd/...`）。 |
| `discovery_prefix` | `homeassistant` | Home Assistant MQTT 自动发现前缀。 |
| `language` | `en` | `en` 或 `zh`，控制实体名称与供电状态文案。 |
| `ac_interval` | `5` | 插电时的刷新间隔（秒）。 |
| `battery_interval` | `25` | 电池模式下的刷新间隔（秒）。 |
| `lan_probe_interval` | `60` | 走备用公网链路时探测局域网恢复的间隔（秒）。 |
| `controls` | 见示例 | 开关各项远程控制（`low_power_mode`、`restart`、`shutdown` 默认 `false`）。 |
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
- 编译菜单栏需要 macOS 13 及以上与 Xcode 命令行工具里的 `swiftc`。
- 刘海屏机型菜单栏图标挤满时，新图标可能被刘海遮挡；直接运行 `open ~/Applications/AppleSiliconHaBar.app` 会通过单实例保护唤醒设置窗口。
- 如果网络直接掉线且没收到 TCP RST，需要等 MQTT 60 秒 keepalive 超时后才会切到 `fallback`（普通断 Wi-Fi 通常几秒内触发）。
- 仅本地 ad-hoc 签名，不支持上架 Mac App Store。

## 更新记录

- **v0.2.2**（2026-12-31）：常规上报顺带每 60 秒重发一次 retained `availability = online`（不增加额外唤醒），避免云端 MQTT 桥接抖动或重启后 Home Assistant 一直停在离线状态。
- **v0.2.1**（2026-12-31）：将 `AppIcon.icns` 与 `trayTemplate` 图标更换为极简「单线心跳」纯矢量样式（浅灰石色底 + 炭黑折线 + 绿点端点，与 [win-lhm-ha-mqtt](https://github.com/KSLengYu/win-lhm-ha-mqtt) 共用）；补充姊妹仓库链接。
- **v0.2**（2026-12-31）：`daemon.py` 新增只读 `status.sock`（`0600`）；新增可选原生 AppKit 菜单栏工具 **AppleSiliconHaBar.app**（应用包 1.5 MB、二进制 362 KB、4 个标签页、原生 MQTT CONNECT/CONNACK 测试、独立 `AppIcon.icns` 与 1x/2x `trayTemplate` 图标）；`install.sh` 支持 `--with-menubar`，`uninstall.sh` 同步清理菜单栏组件。
- **v0.1**：初版 Apple Silicon 低功耗 MQTT 守护进程，包含 `libmac_native.dylib` 和 `apple-silicon-ha-powerwatch`。

## 相关仓库

- Windows 姊妹仓库（共用图标与 MQTT 约定）：[KSLengYu/win-lhm-ha-mqtt](https://github.com/KSLengYu/win-lhm-ha-mqtt)

## 许可

MIT
