#!/usr/bin/env bash
# Builds the Mac release, dist/ImapKitDesktop.dmg, on the release Mac: the app (scripts/mac-build.sh) signed with the
# Developer ID Application certificate of Postal Systems OU and the hardened runtime, notarized and stapled, in a disk
# image with an Applications link, which is signed, notarized and stapled too. Then it checks what it made the way
# Gatekeeper does and starts the app from the image with --version. The same approach as Inbox Classic's
# scripts/mac-package.sh.
#
#   scripts/mac-package.sh
#   UNSIGNED=yes scripts/mac-package.sh   signed ad hoc and not notarized, to look at
#   PREBUILT=yes scripts/mac-package.sh   the app that scripts/mac-build.sh left in build/mac, not built again
#   NO_BOOT_TEST=yes                      leaves scripts/mac-check.sh out, for a Mac the app does not run on
#
# Needs the certificate and the notarytool credential profile of scripts/mac-env.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/package-env.sh
. scripts/mac-env.sh
APP="build/mac/ImapKit Desktop.app"
DMG="dist/$(asset_names mac)"

if [ "${UNSIGNED:-}" = yes ]; then
    IDENTITY="-"
else
    mac_preflight
    IDENTITY=$MAC_IDENTITY
fi

# a release build without the UI test, with THIRD-PARTY-NOTICES.txt
[ "${PREBUILT:-}" = yes ] || TEST="" scripts/mac-build.sh
[ -f "$APP/Contents/Resources/THIRD-PARTY-NOTICES.txt" ] || fail "The bundle has no THIRD-PARTY-NOTICES.txt"

sign() {
    if [ "$IDENTITY" = "-" ]; then
        # ad hoc: no hardened runtime, whose library validation wants every part signed by one team
        codesign --force --sign - "$@"
    else
        codesign --force --timestamp --options runtime --sign "$IDENTITY" "$@"
    fi
}
# inside out: node (allowed to JIT, V8 needs it), the app's executable, the bundle
NODE="$APP/Contents/Resources/node/node"
sign --entitlements mac/Resources/node.entitlements "$NODE"
sign --entitlements mac/Resources/ImapKitDesktop.entitlements "$APP/Contents/MacOS/ImapKit Desktop"
sign --entitlements mac/Resources/ImapKitDesktop.entitlements "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

notarize() {
    [ "$IDENTITY" = "-" ] && return
    local result id
    result=$(xcrun notarytool submit "${NOTARY[@]}" --wait --output-format json "$1")
    id=$(printf '%s' "$result" | sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p')
    if ! printf '%s' "$result" | grep -q '"status" *: *"Accepted"'; then
        xcrun notarytool log "${NOTARY[@]}" "$id" >&2 || true
        fail "Notarization of $1 was not accepted: $result"
    fi
    echo "Notarized $1 ($id)"
}

# the app notarized and stapled first, so it opens without asking the network even out of the image
mkdir -p dist
ditto -c -k --keepParent "$APP" "dist/ImapKitDesktop-app.zip"
notarize dist/ImapKitDesktop-app.zip
rm -f dist/ImapKitDesktop-app.zip
[ "$IDENTITY" = "-" ] || xcrun stapler staple "$APP"

# the image: the app and a link to Applications to drag it onto
staging=$(mktemp -d)
ditto "$APP" "$staging/ImapKit Desktop.app"
ln -s /Applications "$staging/Applications"
rm -f "$DMG"
hdiutil create -volname "ImapKit Desktop ${VERSION}" -srcfolder "$staging" -fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet "$DMG"
rm -rf "$staging"
if [ "$IDENTITY" != "-" ]; then
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"
    notarize "$DMG"
    xcrun stapler staple "$DMG"
fi

[ "${NO_BOOT_TEST:-}" = yes ] || scripts/mac-check.sh "$DMG"
