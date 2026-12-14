#!/bin/bash
# Builds a universal (Apple Silicon + Intel) AudioHub.app with `make`, signs it and zips it for another Mac.
# Needs only the Command Line Tools (`xcode-select --install`).
#
#   scripts/package.sh                 sign with your Developer ID / Apple Development identity, else ad hoc
#   SIGN="..." scripts/package.sh      a specific identity ("-" = ad hoc)
#   VERSION=1.1 scripts/package.sh     set the version (default: the Makefile's)
#   NOTARY_PROFILE=name scripts/package.sh
#                                      also notarize and staple (needs a Developer ID identity and
#                                      `xcrun notarytool store-credentials name` done once)
#
# Output: build/package/AudioHub-<version>-<build>.zip
# On the other Mac: unzip into /Applications, and unless it was notarized run
#   xattr -dr com.apple.quarantine /Applications/AudioHub.app
# then open it and use Setup -> Install driver.
set -euo pipefail
cd "$(dirname "$0")/.."

make ARCHS="arm64 x86_64" CONFIG=release ${SIGN:+SIGN="$SIGN"} ${VERSION:+VERSION="$VERSION"} app

# make signs in this staging folder (outside iCloud-synced folders); zip from there.
APP="$(make -s print-STAGED)"
[ -d "$APP" ] || { echo "error: no signed app at $APP" >&2; exit 1; }
lipo -archs "$APP/Contents/MacOS/AudioHub" | sed 's/^/   architectures: /'

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
OUT=build/package
mkdir -p "$OUT"
ZIP="$(dirname "$APP")/AudioHub-$VERSION-$BUILD.zip"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "== notarizing"
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
fi

ditto -c -k --keepParent "$APP" "$ZIP"
mv -f "$ZIP" "$OUT/"
echo "== done: $OUT/$(basename "$ZIP")"
