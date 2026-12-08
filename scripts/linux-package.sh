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
# installed in a clean debian:13 and ubuntu:26.04, the tarball's install.sh in a clean debian:13, fedora:latest and
# archlinux:latest (amd64 only, Arch Linux has no arm64 image; first without the libraries, where it must name them,
# then with them), and `imapkit-desktop --version` after each, which must say the version of package.json.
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

# the boot test of the tarball in a clean container: install.sh run as a user without the libraries must install
# nothing and name the packages, then with them it installs, the app says its version, the menu entry starts it by
# its full path, and uninstall.sh removes it.
#   tarball_test <image> <command that makes su available, or :> <what install.sh must name> <command that installs them>
tarball_test() {
    local image=$1 prepare=$2 names=$3 install=$4 said
    said=$(docker run --rm --platform "linux/$arch" -v "$PWD/dist:/dist:ro" "$image" bash -euo pipefail -c "
        export DEBIAN_FRONTEND=noninteractive
        $prepare >/dev/null
        useradd -m tester
        su tester -c 'cd ~ && tar -xzf /dist/$tarball'
        if su tester -c '~/$name/install.sh' 2>/tmp/missing; then
            echo 'install.sh ran without the libraries' >&2
            exit 1
        fi
        grep -qF '$names' /tmp/missing || { cat /tmp/missing >&2; exit 1; }
        $install >/dev/null
        su tester -c '~/$name/install.sh' >/dev/null
        su tester -c '~/.local/bin/imapkit-desktop --version'
        su tester -c 'grep -q \"^Exec=/home/tester/.local/bin/imapkit-desktop\" ~/.local/share/applications/com.postalsys.ImapKitDesktop.desktop'
        su tester -c '~/.local/lib/imapkit-desktop/uninstall.sh' >/dev/null
        su tester -c 'test ! -e ~/.local/bin/imapkit-desktop'
    ")
    expect_version "The tarball in a clean $image ($arch)" "$said"
}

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
    tarball_test debian:13 : 'sudo apt install libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4' \
        'apt-get update -qq && apt-get install -y -qq --no-install-recommends libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4'
    # Fedora's tar cannot unpack the tarball ("Cannot open: Function not implemented") when its amd64 image runs
    # emulated, as on an Apple silicon Mac; it works natively, and CI's amd64 runner tests it there
    if [ "$arch" = amd64 ] && [ "$(docker info -f '{{.Architecture}}')" != x86_64 ]; then
        echo "The tarball in a clean fedora:latest ($arch): skipped, emulated here, tested natively in CI"
    else
        # the Fedora image has no su
        tarball_test fedora:latest 'dnf install -y -q util-linux' 'sudo dnf install gtk4 libadwaita webkitgtk6.0' \
            'dnf install -y -q --setopt=install_weak_deps=False gtk4 libadwaita webkitgtk6.0'
    fi
    if [ "$arch" = amd64 ]; then
        # pacman's download sandbox fails where seccomp is limited, as in emulated containers
        tarball_test archlinux:latest : 'sudo pacman -S gtk4 libadwaita webkitgtk-6.0' \
            'pacman -Syu --noconfirm --needed --disable-sandbox gtk4 libadwaita webkitgtk-6.0'
    else
        echo "The tarball in a clean archlinux:latest ($arch): skipped, Arch Linux has amd64 images only"
    fi
done
echo "PASS"
