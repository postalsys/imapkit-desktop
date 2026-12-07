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
# The packaging itself is scripts/linux-package-inner.sh, in the container. Then the boot test of each: the .deb
# installed in a clean debian:13 and ubuntu:26.04, the tarball's install.sh in a clean debian:13 (first without the
# libraries, where it must name them, then with them), and `imapkit-desktop --version` after each, which must say
# the version of package.json.
#
#   scripts/linux-package.sh [arm64|amd64]     both when none is given; amd64 is emulated on Apple silicon
#   NO_BOOT_TEST=1 scripts/linux-package.sh    the packages only
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/package-env.sh
arches="arm64 amd64"
if [ "${1:-}" = arm64 ] || [ "${1:-}" = amd64 ]; then
    arches=$1
fi
# the date of the release entry in the AppStream metadata: the day of the commit the package is built from
DATE=$(git log -1 --format=%cs)
mkdir -p dist

for arch in $arches; do
    echo "== ImapKit Desktop $VERSION for $arch"
    names=$(asset_names "deb:$arch" "tar:$arch")
    read -r deb tarball <<<"$names"
    name=${tarball%.tar.gz}
    LINUX_ARCH=$arch scripts/linux-build.sh "$arch" >/dev/null
    LINUX_ARCH=$arch bash -c '. scripts/linux-env.sh && linux_run "$1"' _ \
        "\$ROOT/scripts/linux-package-inner.sh '$VERSION' '$DATE' '$deb' '$tarball'"
    ls -l "dist/$deb" "dist/$tarball"

    [ -n "${NO_BOOT_TEST:-}" ] && continue
    for image in debian:13 ubuntu:26.04; do
        said=$(docker run --rm --platform "linux/$arch" -v "$PWD/dist:/dist:ro" "$image" bash -euo pipefail -c "
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq >/dev/null
            apt-get install -y -qq /dist/$deb >/dev/null
            test -x /usr/lib/imapkit-desktop/node && test -f /usr/lib/imapkit-desktop/sidecar/src/index.js
            test -f /usr/lib/imapkit-desktop/THIRD-PARTY-NOTICES.txt
            /usr/lib/imapkit-desktop/node --version >/dev/null
            imapkit-desktop --version
        ")
        expect_version "The .deb in a clean $image ($arch)" "$said"
    done
    said=$(docker run --rm --platform "linux/$arch" -v "$PWD/dist:/dist:ro" debian:13 bash -euo pipefail -c "
        export DEBIAN_FRONTEND=noninteractive
        useradd -m tester
        su tester -c 'cd ~ && tar -xzf /dist/$tarball'
        # without the libraries install.sh names the packages and installs nothing
        if su tester -c '~/$name/install.sh' 2>/tmp/missing; then
            echo 'install.sh ran without the libraries' >&2
            exit 1
        fi
        grep -q 'sudo apt install libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4' /tmp/missing
        apt-get update -qq >/dev/null
        apt-get install -y -qq --no-install-recommends libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4 >/dev/null
        su tester -c '~/$name/install.sh' >/dev/null
        su tester -c '~/.local/bin/imapkit-desktop --version'
        su tester -c 'grep -q \"^Exec=/home/tester/.local/bin/imapkit-desktop\" ~/.local/share/applications/com.postalsys.ImapKitDesktop.desktop'
        su tester -c '~/.local/lib/imapkit-desktop/uninstall.sh' >/dev/null
        su tester -c 'test ! -e ~/.local/bin/imapkit-desktop'
    ")
    expect_version "The tarball in a clean debian:13 ($arch)" "$said"
done
echo "PASS"
