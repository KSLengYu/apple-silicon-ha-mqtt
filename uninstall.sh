#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${HOME}/.local/share/apple-silicon-ha-mqtt"
CONFIG_DIR="${HOME}/.config/apple-silicon-ha-mqtt"
LOG_FILE="${HOME}/Library/Logs/apple-silicon-ha-mqtt.log"
PLIST_FILE="${HOME}/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist"
LABEL="io.github.apple-silicon-ha-mqtt"
UID_NUM="$(id -u)"

MENUBAR_LABEL="io.github.apple-silicon-ha-mqtt.menubar"
MENUBAR_PLIST="${HOME}/Library/LaunchAgents/${MENUBAR_LABEL}.plist"
MENUBAR_APP="${HOME}/Applications/AppleSiliconHaBar.app"

if launchctl print "gui/${UID_NUM}/${MENUBAR_LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${MENUBAR_LABEL}" || true
fi
rm -f "${MENUBAR_PLIST}"
rm -rf "${MENUBAR_APP}"

if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${LABEL}" || true
fi

rm -f "${PLIST_FILE}"
rm -rf "${INSTALL_DIR}"

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "${CONFIG_DIR}" "${LOG_FILE}"
  echo "Removed apple-silicon-ha-mqtt, ${CONFIG_DIR}, and ${LOG_FILE}."
else
  echo "Removed apple-silicon-ha-mqtt. Config kept at ${CONFIG_DIR} and log at ${LOG_FILE} (pass --purge to delete)."
fi
