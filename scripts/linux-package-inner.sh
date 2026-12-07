#!/usr/bin/env bash
# The packaging step of scripts/linux-package.sh, in the container of linux/Dockerfile (through linux_run, which sets
# ROOT and LINUX_ARCH), from the tree scripts/linux-build.sh laid out in build/linux/<arch>: the license texts, the
# AppStream metadata, the .deb and the tarball in dist/.
#
#   scripts/linux-package-inner.sh <version> <date of the release> <.deb name> <tarball name>
set -euo pipefail
version=$1
date=$2
deb=$3
tarball=$4
arch=$LINUX_ARCH
tree=$ROOT/build/linux/$arch
lib=$tree/usr/lib/imapkit-desktop
doc=$tree/usr/share/doc/imapkit-desktop
metainfo=$tree/usr/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml

# the license texts: Node.js, the Rust crates built into the app, the npm packages of the sidecar
cargo=$ROOT/build/linux-cargo-$arch
mkdir -p "$cargo"
cargo metadata --format-version 1 --locked >"$cargo/metadata.json"
cargo tree -e normal --prefix none --locked --format '{p}' | sed 's/ (\*)$//' | sort -u >"$cargo/tree.txt"
node "$ROOT/scripts/notices.mjs" linux "$lib" "$doc" "$cargo"
# beside the app too, where Third-party notices finds it: minimal systems leave /usr/share/doc out
cp "$doc/THIRD-PARTY-NOTICES.txt" "$lib/"

mkdir -p "$(dirname "$metainfo")"
# the newest release entry says the version and the day of this build; release-please keeps the version in the file,
# a date it can not write
sed '0,/<release version="[^"]*" date="[^"]*"/s//<release version="'"$version"'" date="'"$date"'"/' \
    "$ROOT/linux/data/com.postalsys.ImapKitDesktop.metainfo.xml" >"$metainfo"
grep -q "<release version=\"$version\" date=\"$date\"" "$metainfo"
desktop-file-validate "$tree/usr/share/applications/com.postalsys.ImapKitDesktop.desktop"
appstreamcli validate --no-net --explain "$metainfo"

# the .deb: the tree, with the libraries the binaries link to as its Depends
stage=$ROOT/build/deb-$arch
rm -rf "$stage" && mkdir -p "$stage/DEBIAN"
cp -a "$tree/usr" "$stage/"
work=$(mktemp -d)
mkdir -p "$work/debian"
printf 'Source: imapkit-desktop\n\nPackage: imapkit-desktop\nArchitecture: any\n' >"$work/debian/control"
depends=$(cd "$work" && dpkg-shlibdeps -O "$stage/usr/bin/imapkit-desktop" "$stage/usr/lib/imapkit-desktop/node" 2>/dev/null |
    sed -n 's/^shlibs:Depends=//p')
rm -rf "$work"
size=$(du -sk "$stage/usr" | cut -f1)
cat >"$stage/DEBIAN/control" <<CONTROL
Package: imapkit-desktop
Version: $version
Architecture: $arch
Maintainer: Postal Systems OÜ <info@postalsys.com>
Installed-Size: $size
Depends: $depends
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
dpkg-deb --root-owner-group -Zxz --build "$stage" "$ROOT/dist/$deb" >/dev/null
echo "Depends: $depends"

# the tarball: the same tree under one folder, with install.sh and uninstall.sh
name=${tarball%.tar.gz}
top=$ROOT/build/tar-$arch/$name
rm -rf "$ROOT/build/tar-$arch" && mkdir -p "$top"
cp -a "$tree/usr/bin" "$tree/usr/lib" "$tree/usr/share" "$top/"
install -m 755 "$ROOT/linux/data/install.sh" "$ROOT/linux/data/uninstall.sh" "$top/"
tar -czf "$ROOT/dist/$tarball" --owner=0 --group=0 -C "$ROOT/build/tar-$arch" "$name"
