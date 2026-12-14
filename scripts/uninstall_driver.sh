#!/bin/bash
set -e
rm -rf /Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver
killall coreaudiod || true
