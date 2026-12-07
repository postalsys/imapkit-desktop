#!/bin/sh
# Removes what install.sh installed in ~/.local (or $PREFIX). The settings and mailboxes in
# ~/.local/share/imapkit-desktop stay; delete that folder too to remove them.
set -eu
prefix=${PREFIX:-$HOME/.local}
rm -rf "$prefix/lib/imapkit-desktop" "$prefix/share/doc/imapkit-desktop"
rm -f "$prefix/bin/imapkit-desktop" \
    "$prefix/share/applications/com.postalsys.ImapKitDesktop.desktop" \
    "$prefix/share/icons/hicolor/scalable/apps/com.postalsys.ImapKitDesktop.svg" \
    "$prefix/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "$prefix/share/applications" || true
echo "ImapKit Desktop is removed from $prefix. Its settings and mailboxes are still in $prefix/share/imapkit-desktop."
