#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${HOME}/.local/share/apple-silicon-ha-mqtt"
CONFIG_DIR="${HOME}/.config/apple-silicon-ha-mqtt"
PLIST_FILE="${HOME}/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist"
LABEL="io.github.apple-silicon-ha-mqtt"
UID_NUM="$(id -u)"

if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${LABEL}" || true
fi

rm -f "${PLIST_FILE}"
rm -rf "${INSTALL_DIR}"

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "${CONFIG_DIR}"
  echo "Removed apple-silicon-ha-mqtt and ${CONFIG_DIR}."
else
  echo "Removed apple-silicon-ha-mqtt. Config kept at ${CONFIG_DIR} (pass --purge to delete)."
fi
