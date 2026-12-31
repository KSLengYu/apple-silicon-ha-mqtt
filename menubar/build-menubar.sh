#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: AppleSiliconHaBar requires macOS." >&2
  exit 1
fi

command -v swiftc >/dev/null 2>&1 || {
  echo "Error: swiftc not found. Run: xcode-select --install" >&2
  exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRAND_DIR="${SCRIPT_DIR}/brand"
SRC_FILE="${SCRIPT_DIR}/src/AppleSiliconHaBar.swift"
BUILD_DIR="${SCRIPT_DIR}/build"
APP_NAME="AppleSiliconHaBar.app"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}"
INSTALL_APPS_DIR="${HOME}/Applications"
INSTALL_BUNDLE="${INSTALL_APPS_DIR}/${APP_NAME}"
MENUBAR_LABEL="io.github.apple-silicon-ha-mqtt.menubar"
MENUBAR_PLIST="${HOME}/Library/LaunchAgents/${MENUBAR_LABEL}.plist"
UID_NUM="$(id -u)"

DO_INSTALL=0
DO_AUTOSTART=0
NO_LAUNCH=0

for arg in "$@"; do
  case "${arg}" in
    --install) DO_INSTALL=1 ;;
    --autostart) DO_AUTOSTART=1 ;;
    --no-launch) NO_LAUNCH=1 ;;
    -h|--help)
      echo "Usage: $0 [--install] [--autostart] [--no-launch]"
      exit 0
      ;;
    *)
      echo "Unknown flag: ${arg}" >&2
      exit 1
      ;;
  esac
done

# Ensure icon assets exist (regenerate only if missing)
if [[ ! -f "${BRAND_DIR}/trayTemplate.png" || ! -f "${BRAND_DIR}/trayTemplate@2x.png" || ! -f "${BRAND_DIR}/AppIcon.icns" ]]; then
  echo "Generating icon assets..."
  swift "${SCRIPT_DIR}/scripts/generate_icons.swift" --out "${BRAND_DIR}"
  TMP_ICONSET="$(mktemp -d /tmp/asha_iconset.XXXXXX)/AppIcon.iconset"
  mkdir -p "${TMP_ICONSET}"
  for s in 16 32 128 256 512; do
    sips -z "${s}" "${s}" "${BRAND_DIR}/icon-1024.png" --out "${TMP_ICONSET}/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z "${d}" "${d}" "${BRAND_DIR}/icon-1024.png" --out "${TMP_ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "${TMP_ICONSET}" -o "${BRAND_DIR}/AppIcon.icns"
  rm -rf "$(dirname "${TMP_ICONSET}")"
fi

echo "Building ${APP_NAME}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

swiftc -O -target arm64-apple-macosx13.0 \
  -framework Cocoa -framework Network \
  "${SRC_FILE}" \
  -o "${APP_BUNDLE}/Contents/MacOS/AppleSiliconHaBar"

cp "${BRAND_DIR}/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
cp "${BRAND_DIR}/trayTemplate.png" "${APP_BUNDLE}/Contents/Resources/trayTemplate.png"
cp "${BRAND_DIR}/trayTemplate@2x.png" "${APP_BUNDLE}/Contents/Resources/trayTemplate@2x.png"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>AppleSiliconHaBar</string>
    <key>CFBundleExecutable</key>
    <string>AppleSiliconHaBar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.apple-silicon-ha-mqtt.menubar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AppleSiliconHaBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null
echo "Built: ${APP_BUNDLE}"

if [[ "${DO_INSTALL}" -eq 1 ]]; then
  pkill -x AppleSiliconHaBar >/dev/null 2>&1 || true
  mkdir -p "${INSTALL_APPS_DIR}"
  rm -rf "${INSTALL_BUNDLE}"
  cp -R "${APP_BUNDLE}" "${INSTALL_BUNDLE}"
  codesign --force --deep --sign - "${INSTALL_BUNDLE}" >/dev/null
  echo "Installed: ${INSTALL_BUNDLE}"

  if [[ "${DO_AUTOSTART}" -eq 1 ]]; then
    mkdir -p "${HOME}/Library/LaunchAgents"
    cat > "${MENUBAR_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${MENUBAR_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${INSTALL_BUNDLE}/Contents/MacOS/AppleSiliconHaBar</string>
    </array>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
    echo "Autostart LaunchAgent written: ${MENUBAR_PLIST}"
    if [[ "${NO_LAUNCH}" -eq 0 ]]; then
      launchctl bootout "gui/${UID_NUM}/${MENUBAR_LABEL}" >/dev/null 2>&1 || true
      launchctl bootstrap "gui/${UID_NUM}" "${MENUBAR_PLIST}"
    fi
  elif [[ "${NO_LAUNCH}" -eq 0 ]]; then
    open "${INSTALL_BUNDLE}"
  fi
fi
