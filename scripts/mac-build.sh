#!/usr/bin/env bash
# Builds the Mac app, build/mac/ImapKit Desktop.app, on this Mac: the Swift package in mac/, then the bundle with the
# pinned node binary and the sidecar with its production dependencies (scripts/stage-sidecar.sh), the icons of
# shell/icons as PDFs, the app icon from shell/app-icon-mac.svg, Info.plist and THIRD-PARTY-NOTICES.txt.
#
#   scripts/mac-build.sh            a release build, signed ad hoc to run here
#   CONFIG=debug scripts/mac-build.sh
#   TEST=1 scripts/mac-build.sh     also the UI end-to-end test, put in the bundle beside the app (scripts/mac-ui-e2e.sh)
#
# Signing for others to run is scripts/mac-package.sh. Needs Xcode's command line tools, Node.js and librsvg
# (brew install librsvg).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-release}
VERSION=$(node -p "require('./package.json').version")
APP="build/mac/ImapKit Desktop.app"
export MACOSX_DEPLOYMENT_TARGET=26.0

echo "Building ImapKit Desktop ${VERSION} for the Mac"
for product in ImapKitDesktop ${TEST:+ImapKitDesktopUITest}; do
    swift build --package-path mac -c "$CONFIG" --product "$product" --scratch-path build/swift
done
BIN=$(swift build --package-path mac -c "$CONFIG" --scratch-path build/swift --show-bin-path)

rm -rf "$APP"
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RES/icons"
cp "$BIN/ImapKitDesktop" "$APP/Contents/MacOS/ImapKit Desktop"
if [ -n "${TEST:-}" ]; then
    cp "$BIN/ImapKitDesktopUITest" "$APP/Contents/MacOS/ImapKitDesktopUITest"
fi
sed "s/VERSION/${VERSION}/g" mac/Resources/Info.plist >"$APP/Contents/Info.plist"
printf 'APPL????' >"$APP/Contents/PkgInfo"

# the sidecar with its production dependencies, and node
scripts/stage-sidecar.sh "$RES" darwin-arm64 "$RES/node/node"

# the icons, as PDFs drawn as template images (Icons.swift)
for svg in shell/icons/*.svg; do
    rsvg-convert -f pdf "$svg" -o "$RES/icons/$(basename "$svg" .svg).pdf"
done
# the app icon at every size of an .icns
ICONSET=build/mac/AppIcon.iconset
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    rsvg-convert -w $size -h $size shell/app-icon-mac.svg -o "$ICONSET/icon_${size}x${size}.png"
    rsvg-convert -w $((size * 2)) -h $((size * 2)) shell/app-icon-mac.svg -o "$ICONSET/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
cp LICENSE "$RES/LICENSE.txt"
# the license texts of Node.js and the npm packages, for Help > Third-party notices
node scripts/notices.mjs --mac "$RES" "$(tr -d '[:space:]' <scripts/node-version)" "build/node/$(tr -d '[:space:]' <scripts/node-version)-darwin-arm64/LICENSE" >/dev/null

# ad hoc, to run on this Mac; node first, the bundle's seal covers it
codesign --force -s - "$RES/node/node"
codesign --force -s - "$APP"
echo "$APP"
