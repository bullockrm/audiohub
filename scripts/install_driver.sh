#!/bin/bash
# Manual driver install (the app's Setup tab does the same thing). Usage: sudo scripts/install_driver.sh path/to/AudioHubLoopback.driver
set -e
SRC="${1:?path to AudioHubLoopback.driver}"
mkdir -p /Library/Audio/Plug-Ins/HAL
rm -rf /Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver
cp -R "$SRC" /Library/Audio/Plug-Ins/HAL/
chown -R root:wheel /Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver
mkdir -p "/Library/Application Support/AudioHub"
chown "${SUDO_USER:-$USER}":admin "/Library/Application Support/AudioHub"
chmod 775 "/Library/Application Support/AudioHub"
killall coreaudiod || true
