#!/usr/bin/env bash
# Builds the Linux packages in the Debian 13 container of linux/Dockerfile (Debian 13 has the oldest GTK 4,
# libadwaita and WebKitGTK the app supports, so what is built there runs on Debian 13, Ubuntu 26.04 and newer) into
# dist/, the names sidecar/src/update.js downloadName() gives them:
#
#   ImapKitDesktop-<amd64|arm64>.deb              /usr/bin, /usr/lib/imapkit-desktop/{node,sidecar}, the desktop
#                                                 file, the icon, the AppStream metadata and the license texts;
#                                                 Depends from dpkg-shlibdeps (GTK 4, libadwaita, WebKitGTK 6)
#   ImapKitDesktop-linux-<x86_64|arm64>.tar.gz    the same tree under ImapKitDesktop-linux-<arch>/ with install.sh
#                                                 (into ~/.local) and uninstall.sh
#
# Then the boot test of each: the .deb installed in a clean debian:13 and ubuntu:26.04, the tarball's install.sh
# in a clean debian:13 (first without the libraries, where it must name them, then with them), and
# `imapkit-desktop --version` after each.
#
#   scripts/linux-package.sh [arm64|amd64]     both when none is given; amd64 is emulated on Apple silicon
#   NO_BOOT_TEST=1 scripts/linux-package.sh    the packages only
set -euo pipefail
cd "$(dirname "$0")/.."
arches="arm64 amd64"
if [ "${1:-}" = arm64 ] || [ "${1:-}" = amd64 ]; then
    arches=$1
fi
VERSION=$(node -p "require('./package.json').version")
# the date of the release entry in the AppStream metadata: the day of the commit the package is built from
DATE=$(git log -1 --format=%cs)
mkdir -p dist

for arch in $arches; do
    echo "== ImapKit Desktop $VERSION for $arch"
    LINUX_ARCH=$arch scripts/linux-build.sh "$arch" >/dev/null
    LINUX_ARCH=$arch bash -c '. scripts/linux-env.sh && linux_run "$1"' _ "
        version=$VERSION
        date=$DATE
        arch=\$(dpkg --print-architecture)
        case \$arch in amd64) tar_arch=x86_64 ;; *) tar_arch=arm64 ;; esac
        tree=\$ROOT/build/linux/\$arch
        doc=\$tree/usr/share/doc/imapkit-desktop

        # the license texts: Node.js, the Rust crates built into the app, the npm packages of the sidecar
        cargo=\$ROOT/build/linux-cargo-\$arch
        mkdir -p \"\$cargo\"
        cargo metadata --format-version 1 --locked >\"\$cargo/metadata.json\"
        cargo tree -e normal --prefix none --locked --format '{p}' | sed 's/ (\\*)\$//' | sort -u >\"\$cargo/tree.txt\"
        node \$ROOT/scripts/notices.mjs \"\$doc\" \$(tr -d '[:space:]' <\$ROOT/scripts/node-version) \$ROOT/build linux \
            \"\$cargo\" \"\$tree/usr/lib/imapkit-desktop/sidecar\"
        # beside the app too, where Third-party notices finds it: minimal systems leave /usr/share/doc out
        cp \"\$doc/THIRD-PARTY-NOTICES.txt\" \"\$tree/usr/lib/imapkit-desktop/\"

        mkdir -p \"\$tree/usr/share/metainfo\"
        # the newest release entry says the version and the day of this build; release-please keeps the version in
        # the file, a date it can not write
        sed '0,/<release version=\"[^\"]*\" date=\"[^\"]*\"/s//<release version=\"'\$version'\" date=\"'\$date'\"/' \
            \$ROOT/linux/data/com.postalsys.ImapKitDesktop.metainfo.xml >\"\$tree/usr/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml\"
        grep -q \"<release version=\\\"\$version\\\" date=\\\"\$date\\\"\" \"\$tree/usr/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml\"
        desktop-file-validate \"\$tree/usr/share/applications/com.postalsys.ImapKitDesktop.desktop\"
        appstreamcli validate --no-net --explain \"\$tree/usr/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml\"

        # the .deb: the tree, with the libraries the binaries link to as its Depends
        stage=\$ROOT/build/deb-\$arch
        rm -rf \"\$stage\" && mkdir -p \"\$stage/DEBIAN\"
        cp -a \"\$tree/usr\" \"\$stage/\"
        work=\$(mktemp -d)
        mkdir -p \"\$work/debian\"
        printf 'Source: imapkit-desktop\n\nPackage: imapkit-desktop\nArchitecture: any\n' >\"\$work/debian/control\"
        depends=\$(cd \"\$work\" && dpkg-shlibdeps -O \"\$stage/usr/bin/imapkit-desktop\" \
            \"\$stage/usr/lib/imapkit-desktop/node\" 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
        rm -rf \"\$work\"
        size=\$(du -sk \"\$stage/usr\" | cut -f1)
        cat >\"\$stage/DEBIAN/control\" <<CONTROL
Package: imapkit-desktop
Version: \$version
Architecture: \$arch
Maintainer: Postal Systems OÜ <info@postalsys.com>
Installed-Size: \$size
Depends: \$depends
Section: devel
Priority: optional
Homepage: https://imapkit.com
Description: Mock IMAP and SMTP server for testing email clients
 ImapKit Desktop runs a mock IMAP and SMTP server on this computer, so an
 email client can be tested against it without a real mail account: test
 accounts, IMAP extensions, limits and faults, an SMTP server that keeps what
 clients send, an OAuth 2.0 provider, the protocol log of every session, the
 messages of every mailbox and a plaintext client.
CONTROL
        dpkg-deb --root-owner-group -Zxz --build \"\$stage\" \$ROOT/dist/ImapKitDesktop-\$arch.deb >/dev/null
        echo \"Depends: \$depends\"

        # the tarball: the same tree under one folder, with install.sh and uninstall.sh
        name=ImapKitDesktop-linux-\$tar_arch
        top=\$ROOT/build/tar-\$arch/\$name
        rm -rf \$ROOT/build/tar-\$arch && mkdir -p \"\$top\"
        cp -a \"\$tree/usr/bin\" \"\$tree/usr/lib\" \"\$tree/usr/share\" \"\$top/\"
        install -m 755 \$ROOT/linux/data/install.sh \$ROOT/linux/data/uninstall.sh \"\$top/\"
        tar -czf \$ROOT/dist/\$name.tar.gz --owner=0 --group=0 -C \$ROOT/build/tar-\$arch \$name
    "
    tar_arch=$([ "$arch" = amd64 ] && echo x86_64 || echo arm64)
    ls -l "dist/ImapKitDesktop-$arch.deb" "dist/ImapKitDesktop-linux-$tar_arch.tar.gz"

    [ -n "${NO_BOOT_TEST:-}" ] && continue
    for image in debian:13 ubuntu:26.04; do
        echo "-- the .deb in a clean $image ($arch)"
        docker run --rm --platform "linux/$arch" -v "$PWD/dist:/dist:ro" "$image" bash -euo pipefail -c "
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq >/dev/null
            apt-get install -y -qq /dist/ImapKitDesktop-$arch.deb >/dev/null
            test -x /usr/lib/imapkit-desktop/node && test -f /usr/lib/imapkit-desktop/sidecar/src/index.js
            test -f /usr/lib/imapkit-desktop/THIRD-PARTY-NOTICES.txt
            /usr/lib/imapkit-desktop/node --version >/dev/null
            imapkit-desktop --version
        "
    done
    echo "-- the tarball in a clean debian:13 ($arch)"
    docker run --rm --platform "linux/$arch" -v "$PWD/dist:/dist:ro" debian:13 bash -euo pipefail -c "
        export DEBIAN_FRONTEND=noninteractive
        useradd -m tester
        su tester -c 'cd ~ && tar -xzf /dist/ImapKitDesktop-linux-$tar_arch.tar.gz'
        # without the libraries install.sh names the packages and installs nothing
        if su tester -c '~/ImapKitDesktop-linux-$tar_arch/install.sh' 2>/tmp/missing; then
            echo 'install.sh ran without the libraries' >&2
            exit 1
        fi
        grep -q 'sudo apt install libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4' /tmp/missing
        apt-get update -qq >/dev/null
        apt-get install -y -qq --no-install-recommends libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4 >/dev/null
        su tester -c '~/ImapKitDesktop-linux-$tar_arch/install.sh'
        su tester -c '~/.local/bin/imapkit-desktop --version'
        su tester -c 'grep -q \"^Exec=/home/tester/.local/bin/imapkit-desktop\" ~/.local/share/applications/com.postalsys.ImapKitDesktop.desktop'
        su tester -c '~/.local/lib/imapkit-desktop/uninstall.sh'
        su tester -c 'test ! -e ~/.local/bin/imapkit-desktop'
    "
done
echo "PASS"
