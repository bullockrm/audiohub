#!/bin/bash
# Prints the code-signing identity to use: the first "Developer ID Application", else the first
# "Apple Development", else "-" (ad hoc). A real identity lets macOS keep AudioHub's Microphone and
# System Audio Recording permissions across rebuilds; with ad hoc it asks again after each one.
ids="$(security find-identity -v -p codesigning 2>/dev/null)"
id="$(echo "$ids" | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"')"
[ -n "$id" ] || id="$(echo "$ids" | grep -o '"Apple Development: [^"]*"' | head -1 | tr -d '"')"
echo "${id:--}"
