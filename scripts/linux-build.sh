#!/usr/bin/env bash
# Builds the Linux app in the Debian 13 container of linux/Dockerfile and lays it out in build/linux/<arch>/ as it is
# installed: usr/bin/imapkit-desktop, usr/lib/imapkit-desktop/node (the pinned node, scripts/fetch-node.sh) and
# usr/lib/imapkit-desktop/sidecar (with its production dependencies, installed from the lockfile in a copy), the
# desktop file and the icon under usr/share. Run it from that tree with
# IMAPKIT_DESKTOP_RESOURCES=build/linux/<arch>/usr/lib/imapkit-desktop, or as it finds lib/imapkit-desktop beside its
# bin folder.
#
#   scripts/linux-build.sh [arm64|amd64]     arm64 is the default (native on Apple silicon), amd64 is emulated
#   TEST=1 scripts/linux-build.sh            also the UI end-to-end test, build/linux/<arch>/imapkit-desktop-e2e
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = arm64 ] || [ "${1:-}" = amd64 ]; then
    LINUX_ARCH=$1
    shift
fi
. scripts/linux-env.sh
linux_run "
    cargo build --release --locked
    ${TEST:+cargo build --locked --features e2e}
    case \$(dpkg --print-architecture) in amd64) node_platform=linux-x64 ;; *) node_platform=linux-arm64 ;; esac
    out=\$ROOT/build/linux/\$LINUX_ARCH
    lib=\$out/usr/lib/imapkit-desktop
    rm -rf \"\$out\"
    mkdir -p \"\$out/usr/bin\" \"\$lib/sidecar\" \"\$out/usr/share/applications\" \
        \"\$out/usr/share/icons/hicolor/scalable/apps\" \"\$out/usr/share/doc/imapkit-desktop\"
    cp \"\$CARGO_TARGET_DIR/release/imapkit-desktop\" \"\$out/usr/bin/\"

    stage=\$ROOT/build/linux-sidecar-\$LINUX_ARCH
    rm -rf \"\$stage\" && mkdir -p \"\$stage\"
    cp \$ROOT/sidecar/package.json \$ROOT/sidecar/package-lock.json \"\$stage/\"
    cp -R \$ROOT/sidecar/src \"\$stage/src\"
    (cd \"\$stage\" && npm ci --omit=dev --no-audit --no-fund --loglevel=error)
    cp -R \"\$stage/package.json\" \"\$stage/src\" \"\$stage/node_modules\" \"\$lib/sidecar/\"
    \$ROOT/scripts/fetch-node.sh \$node_platform \"\$lib/node\"

    cp \$ROOT/linux/data/com.postalsys.ImapKitDesktop.desktop \"\$out/usr/share/applications/\"
    cp \$ROOT/linux/data/com.postalsys.ImapKitDesktop.svg \"\$out/usr/share/icons/hicolor/scalable/apps/\"
    cp \$ROOT/LICENSE \"\$out/usr/share/doc/imapkit-desktop/LICENSE\"
    if [ -n '${TEST:-}' ]; then
        cp \"\$CARGO_TARGET_DIR/debug/imapkit-desktop\" \"\$out/imapkit-desktop-e2e\"
    fi
"
echo "build/linux/$LINUX_ARCH/usr/bin/imapkit-desktop"
