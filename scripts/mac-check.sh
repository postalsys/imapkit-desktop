#!/usr/bin/env bash
# Checks a disk image the way a user's Mac does, and starts the app from it with --version: the boot test of
# scripts/mac-package.sh.
#
#   scripts/mac-check.sh dist/ImapKitDesktop.dmg     signed ad hoc is fine (REQUIRE_SIGNED=yes: it is
#                                                    not), a Developer ID signature has to be notarized
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/package-env.sh
DMG=$1

mount=$(mktemp -d)
trap 'hdiutil detach -quiet "$mount" 2>/dev/null || true' EXIT
hdiutil attach -nobrowse -readonly -mountpoint "$mount" -quiet "$DMG"
app="$mount/ImapKit Desktop.app"
codesign --verify --deep --strict --verbose=2 "$app"
# not into grep -q, which ends before codesign has written everything and fails the pipe
signature=$(codesign -dvv "$app" 2>&1)
if grep -q "^Authority=Developer ID Application: Postal Systems OU (8JM6VJ352Q)" <<<"$signature"; then
    # as Gatekeeper sees it
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    xcrun stapler validate "$DMG"
    spctl --assess --type execute --verbose=2 "$app"
elif [ "${REQUIRE_SIGNED:-}" = yes ]; then
    fail "The app in ${DMG} is not signed with the Developer ID"
fi
# node under the hardened runtime with only allow-jit: hot JavaScript (optimized by V8's compilers) and WebAssembly
"$app/Contents/Resources/node/node" -e '
let sum = 0;
for (let i = 0; i < 5e7; i++) sum = (sum + i * 7) % 1000003;
const wasm = new Uint8Array([0,97,115,109,1,0,0,0,1,7,1,96,2,127,127,1,127,3,2,1,0,7,7,1,3,97,100,100,0,0,10,9,1,7,0,32,0,32,1,106,11]);
const add = new WebAssembly.Instance(new WebAssembly.Module(wasm)).exports.add;
if (add(2, 3) !== 5) process.exit(1);
console.log("node " + process.version + " runs JIT and WebAssembly code as signed");
' || fail "The signed node does not run"
expect_version "The app in ${DMG}" "$("$app/Contents/MacOS/ImapKit Desktop" --version)"
