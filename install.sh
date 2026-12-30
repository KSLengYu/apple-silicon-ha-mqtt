#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]] || [[ "$(uname -m)" != "arm64" ]]; then
  echo "Error: apple-silicon-ha-mqtt requires Apple Silicon (arm64) macOS." >&2
  exit 1
fi

command -v clang >/dev/null 2>&1 || { echo "Error: clang not found. Run: xcode-select --install" >&2; exit 1; }
PYTHON_BIN="$(command -v python3 || true)"
[[ -n "${PYTHON_BIN}" ]] || { echo "Error: python3 not found." >&2; exit 1; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WITH_MENUBAR=0
for arg in "$@"; do
  case "${arg}" in
    --with-menubar) WITH_MENUBAR=1 ;;
    -h|--help)
      echo "Usage: $0 [--with-menubar]"
      exit 0
      ;;
    *)
      echo "Unknown flag: ${arg}" >&2
      exit 1
      ;;
  esac
done

INSTALL_DIR="${HOME}/.local/share/apple-silicon-ha-mqtt"
CONFIG_DIR="${HOME}/.config/apple-silicon-ha-mqtt"
CONFIG_FILE="${CONFIG_DIR}/config.json"
LOG_FILE="${HOME}/Library/Logs/apple-silicon-ha-mqtt.log"
PLIST_DIR="${HOME}/Library/LaunchAgents"
PLIST_FILE="${PLIST_DIR}/io.github.apple-silicon-ha-mqtt.plist"
LABEL="io.github.apple-silicon-ha-mqtt"
UID_NUM="$(id -u)"

mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}" "${PLIST_DIR}" "${HOME}/Library/Logs"
chmod 700 "${CONFIG_DIR}"

DAEMON_TMP="${INSTALL_DIR}/daemon.py.tmp.$$"
DYLIB_TMP="${INSTALL_DIR}/libmac_native.dylib.tmp.$$"
PW_TMP="${INSTALL_DIR}/apple-silicon-ha-powerwatch.tmp.$$"
trap 'rm -f "${DAEMON_TMP}" "${DYLIB_TMP}" "${PW_TMP}"' EXIT

xml_escape() {
  "${PYTHON_BIN}" -c 'import html, sys; print(html.escape(sys.argv[1], quote=False), end="")' "$1"
}

echo "Copying daemon.py..."
cp "${REPO_DIR}/src/daemon.py" "${DAEMON_TMP}"
chmod 755 "${DAEMON_TMP}"
mv -f "${DAEMON_TMP}" "${INSTALL_DIR}/daemon.py"

echo "Compiling libmac_native.dylib..."
clang -O2 -Wall -arch arm64 -shared -fPIC \
  -o "${DYLIB_TMP}" \
  "${REPO_DIR}/src/mac_native.c" \
  -framework CoreFoundation -framework IOKit -framework CoreGraphics \
  -framework CoreAudio -lobjc
mv -f "${DYLIB_TMP}" "${INSTALL_DIR}/libmac_native.dylib"

echo "Compiling apple-silicon-ha-powerwatch..."
clang -O2 -Wall -arch arm64 \
  -o "${PW_TMP}" \
  "${REPO_DIR}/src/powerwatch.c" \
  -framework IOKit -framework CoreFoundation
mv -f "${PW_TMP}" "${INSTALL_DIR}/apple-silicon-ha-powerwatch"

echo "Setting up Python venv with paho-mqtt..."
if [[ ! -x "${INSTALL_DIR}/venv/bin/python3" ]]; then
  "${PYTHON_BIN}" -m venv "${INSTALL_DIR}/venv"
fi
"${INSTALL_DIR}/venv/bin/pip" install -q --upgrade "paho-mqtt>=2.0,<3.0"

CONFIG_NEEDS_EDIT=0
if [[ ! -f "${CONFIG_FILE}" ]]; then
  cp "${REPO_DIR}/config.example.json" "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"
  CONFIG_NEEDS_EDIT=1
fi

ESC_LABEL="$(xml_escape "${LABEL}")"
ESC_PY="$(xml_escape "${INSTALL_DIR}/venv/bin/python3")"
ESC_DAEMON="$(xml_escape "${INSTALL_DIR}/daemon.py")"
ESC_CONFIG="$(xml_escape "${CONFIG_FILE}")"
ESC_LOG="$(xml_escape "${LOG_FILE}")"

cat > "${PLIST_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${ESC_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${ESC_PY}</string>
        <string>${ESC_DAEMON}</string>
        <string>--config</string>
        <string>${ESC_CONFIG}</string>
    </array>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>LowPriorityBackgroundIO</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>StandardOutPath</key>
    <string>${ESC_LOG}</string>
    <key>StandardErrorPath</key>
    <string>${ESC_LOG}</string>
</dict>
</plist>
EOF

echo "Installed to ${INSTALL_DIR}"
echo "LaunchAgent written to ${PLIST_FILE}"

if [[ "${CONFIG_NEEDS_EDIT}" -eq 1 ]] || grep -q "YOUR_MQTT_PASSWORD" "${CONFIG_FILE}"; then
  echo ""
  echo "Next step: edit ${CONFIG_FILE} with your MQTT broker settings, then run:"
  echo "  launchctl bootstrap gui/${UID_NUM} ${PLIST_FILE}"
  echo "Logs: ${LOG_FILE}"
else
  if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
    launchctl kickstart -k "gui/${UID_NUM}/${LABEL}"
  else
    launchctl bootstrap "gui/${UID_NUM}" "${PLIST_FILE}"
  fi
  echo "Service started. Logs: ${LOG_FILE}"
fi

if [[ "${WITH_MENUBAR}" -eq 1 ]]; then
  if command -v swiftc >/dev/null 2>&1; then
    "${REPO_DIR}/menubar/build-menubar.sh" --install --autostart
  else
    echo "Warning: swiftc not found; skipping AppleSiliconHaBar build." >&2
  fi
else
  echo "Optional menu bar app: ./install.sh --with-menubar (or ./menubar/build-menubar.sh --install)"
fi
