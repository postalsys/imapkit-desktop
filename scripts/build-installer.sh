#!/usr/bin/env bash
# Builds the signed installer dist/ImapKitDesktop-Setup.exe, from the Mac:
#
#   1. builds the app and stages it (exe, sidecar, pinned node.exe) on the Windows build machine
#   2. copies the staging folder here
#   3. signs ImapKitDesktop.exe, then makensis builds the installer and signs the uninstaller and the installer
#   4. the boot test: the signed exe, as the installer installs it, started on the build machine with --version
#
# Signing uses scripts/sign-win.sh, it needs SIGN_WIN_ACCOUNT and SIGN_WIN_PROFILE (unset: an unsigned build).
# PREBUILT=yes takes the staging folder that is in dist/ImapKitDesktop already and leaves out the build machine, steps 1, 2
# and 4, for GitHub Actions (.github/workflows/binaries.yml). node.exe is left as nodejs.org signed it. Needs makensis 3.08 or newer (brew install makensis)
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/win-env.sh
. scripts/package-env.sh

if [ "$(node -p 'require("./sidecar/package.json").version')" != "$VERSION" ]; then
    fail "sidecar/package.json and package.json have different versions"
fi

if [ "${PREBUILT:-}" != yes ]; then
    echo "Building ImapKit Desktop ${VERSION} on ${WIN_HOST}"
    ./scripts/win-build.sh
    ssh "$WIN_HOST" "$WIN_DIR\\scripts\\win-package.cmd"
fi

# only what this builds: the packages of the other platforms (scripts/release.sh) stay in dist
OUTFILE="dist/$(asset_names windows)"
rm -f "$OUTFILE"
if [ "${PREBUILT:-}" != yes ]; then
    rm -rf dist/ImapKitDesktop
    mkdir -p dist
    ssh "$WIN_HOST" "tar -czf - -C $WIN_DIR_FWD/dist ImapKitDesktop" | tar -xzf - -C dist
fi

./scripts/sign-win.sh dist/ImapKitDesktop/ImapKitDesktop.exe

SIGN_FLAG=()
if [ -n "${SIGN_WIN_ACCOUNT:-}" ] && [ -n "${SIGN_WIN_PROFILE:-}" ]; then
    SIGN_FLAG=(-DSIGN)
fi
# no version in the name, so releases/latest/download/ImapKitDesktop-Setup.exe always gets the latest release
makensis -V2 -NOCD -DVERSION="$VERSION" -DSTAGING=dist/ImapKitDesktop -DOUTFILE="$OUTFILE" "${SIGN_FLAG[@]}" installer/imapkit-desktop.nsi

shasum -a 256 "$OUTFILE"

[ "${PREBUILT:-}" != yes ] || exit 0

# the boot test: the signed exe, as the installer installs it, started on the build machine
boot="${WIN_DIR}\\release-boot"
reset_dir "$boot"
win_copy dist/ImapKitDesktop/ImapKitDesktop.exe "${WIN_DIR_FWD}/release-boot"
said=$(win "\"${boot}\\ImapKitDesktop.exe\" --version" | tr -d '\r')
remove_dir "$boot" || true
expect_version "The Windows app" "$said"
