#!/bin/bash
# Regenerates App/Assets.xcassets/AppIcon.appiconset from scripts/icon/make_icon.swift.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
SET=App/Assets.xcassets/AppIcon.appiconset
mkdir -p "$SET"
swift scripts/icon/make_icon.swift scripts/icon/AppIcon-1024.png
images=""
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        px=$((size * scale))
        suffix=""
        if [ $scale = 2 ]; then suffix="@2x"; fi
        name="icon_${size}x${size}${suffix}.png"
        sips -z $px $px scripts/icon/AppIcon-1024.png --out "$SET/$name" >/dev/null
        images="$images{\"idiom\":\"mac\",\"size\":\"${size}x${size}\",\"scale\":\"${scale}x\",\"filename\":\"$name\"},"
    done
done
echo "{\"images\":[${images%,}],\"info\":{\"version\":1,\"author\":\"xcode\"}}" | python3 -m json.tool > "$SET/Contents.json"
echo '{"info":{"version":1,"author":"xcode"}}' > App/Assets.xcassets/Contents.json
echo "wrote $SET"
