#!/bin/bash
# Builds a Release AudioHub.app (Apple Silicon + Intel), signs it and zips it for another Mac.
#
#   scripts/package.sh                 sign with your first "Developer ID Application" identity,
#                                      else "Apple Development", else ad hoc
#   IDENTITY="..." scripts/package.sh  sign with a specific identity ("-" = ad hoc)
#   VERSION=1.1 scripts/package.sh     set the version (default: MARKETING_VERSION in project.yml);
#                                      the build number is the date and time, so every package differs
#   NOTARY_PROFILE=name scripts/package.sh
#                                      also notarize and staple (needs a Developer ID identity and
#                                      `xcrun notarytool store-credentials name` done once)
#
# Output: build/package/AudioHub-<version>.zip
# On the other Mac: unzip into /Applications, and unless it was notarized run
#   xattr -dr com.apple.quarantine /Applications/AudioHub.app
# then open it and use Setup -> Install driver.
set -euo pipefail
cd "$(dirname "$0")/.."

# xcode-select may point at the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

if [ -z "${IDENTITY:-}" ]; then
    ids="$(security find-identity -v -p codesigning)"
    IDENTITY="$(echo "$ids" | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
    [ -n "$IDENTITY" ] || IDENTITY="$(echo "$ids" | grep -o '"Apple Development: [^"]*"' | head -1 | tr -d '"' || true)"
    [ -n "$IDENTITY" ] || IDENTITY="-"
fi
echo "== signing identity: $IDENTITY"
if [ "$IDENTITY" = "-" ]; then
    echo "   (ad hoc: macOS asks for Microphone / System Audio Recording again after every new build)"
fi

command -v xcodegen >/dev/null && xcodegen generate >/dev/null

DD=build/package/DerivedData
OUT=build/package
mkdir -p "$OUT"
# Sign outside ~/Documents: iCloud Drive / File Provider keep adding extended attributes there,
# and codesign refuses a bundle that has them.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "== building Release"
# Signed below by hand, so the build itself does not need a team or provisioning.
VERSION_ARGS=(CURRENT_PROJECT_VERSION="$(date +%Y%m%d.%H%M)")
[ -n "${VERSION:-}" ] && VERSION_ARGS+=(MARKETING_VERSION="$VERSION")
xcodebuild -project AudioHub.xcodeproj -scheme AudioHub -configuration Release \
    -destination "generic/platform=macOS" -derivedDataPath "$DD" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    "${VERSION_ARGS[@]}" build -quiet

APP="$STAGE/AudioHub.app"
ditto --norsrc --noextattr "$DD/Build/Products/Release/AudioHub.app" "$APP"
DRIVER="$APP/Contents/Resources/AudioHubLoopback.driver"
[ -d "$DRIVER" ] || { echo "error: driver missing from the app bundle" >&2; exit 1; }

echo "== signing"
# Finder info and other extended attributes make codesign refuse the bundle.
xattr -cr "$APP"
# Inside out: the driver first, then the app (whose signature covers the driver).
codesign --force --timestamp --options runtime --sign "$IDENTITY" "$DRIVER"
codesign --force --timestamp --options runtime \
    --entitlements App/Resources/AudioHub.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
lipo -archs "$APP/Contents/MacOS/AudioHub" | sed 's/^/   architectures: /'

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
ZIP="$STAGE/AudioHub-$VERSION-$BUILD.zip"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "== notarizing"
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm -f "$ZIP"
fi

ditto -c -k --keepParent "$APP" "$ZIP"
cp "$ZIP" "$OUT/"
echo "== done: $OUT/$(basename "$ZIP")"
