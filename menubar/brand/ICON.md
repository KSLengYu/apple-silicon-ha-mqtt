# 图标说明

- 母题：单线心跳（#2A）——浅灰石色底板（`#FAFAFC` -> `#EAEAEF`）+ 炭黑折线（`#1C1C1E`）+ 状态绿点（`#30D158`）；菜单栏 Tray 为无框纯黑单线折线。
- App 母版：`menubar/brand/icon-1024.png` -> `menubar/brand/AppIcon.icns`（1024×1024，居中 824×824 圆角矩形，四周透明边距 100px，不设 template）。
- Tray 母版：`menubar/brand/tray.svg` -> `menubar/brand/trayTemplate.png`（18×16 px）/ `menubar/brand/trayTemplate@2x.png`（36×32 px）。
- 规则：Tray 分别按 1x / 2x 矢量光栅化，纯黑 `#000000` + alpha、背景 alpha=0、启用 `isTemplate = true`，不在代码里调用 `resize()`；App 图标按 Apple macOS 模板留边距。
- 加载代码位置：`menubar/src/AppleSiliconHaBar.swift`（`statusItem` 强引用，按名称 `trayTemplate` 加载并设 `img.isTemplate = true`）。
- 打包配置：`menubar/build-menubar.sh` 将 `AppIcon.icns`、`trayTemplate.png`、`trayTemplate@2x.png` 写入 `Contents/Resources/`，并在 `Info.plist` 中设置 `CFBundleIconFile = AppIcon`。
- 导出命令：

```bash
swift menubar/scripts/generate_icons.swift --out menubar/brand
mkdir -p /tmp/AppIcon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s menubar/brand/icon-1024.png --out /tmp/AppIcon.iconset/icon_${s}x${s}.png
  sips -z $((s*2)) $((s*2)) menubar/brand/icon-1024.png --out /tmp/AppIcon.iconset/icon_${s}x${s}@2x.png
done
iconutil -c icns /tmp/AppIcon.iconset -o menubar/brand/AppIcon.icns
rm -rf /tmp/AppIcon.iconset
```

- 版本：v0.2.1
