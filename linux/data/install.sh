#!/bin/sh
# Installs ImapKit Desktop from this folder into ~/.local (or $PREFIX): bin/imapkit-desktop,
# lib/imapkit-desktop (its own Node.js and the sidecar), the desktop file, the icon, the AppStream metadata and the
# license texts. The app needs GTK 4, libadwaita and WebKitGTK 6 from the system; when one is missing this says which
# package to install and installs nothing. uninstall.sh takes it all away again.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
prefix=${PREFIX:-$HOME/.local}

# the runtime libraries, and the packages that have them on the common distributions
missing=""
cache=$(/sbin/ldconfig -p 2>/dev/null || ldconfig -p 2>/dev/null || true)
for lib in libgtk-4.so.1 libadwaita-1.so.0 libwebkitgtk-6.0.so.4; do
    case $cache in
    *"$lib"*) ;;
    *) missing="$missing $lib" ;;
    esac
done
if [ -n "$missing" ]; then
    echo "ImapKit Desktop needs these libraries, which are not installed:$missing" >&2
    if command -v apt-get >/dev/null 2>&1; then
        echo "Install them with: sudo apt install libgtk-4-1 libadwaita-1-0 libwebkitgtk-6.0-4" >&2
    elif command -v dnf >/dev/null 2>&1; then
        echo "Install them with: sudo dnf install gtk4 libadwaita webkitgtk6.0" >&2
    elif command -v pacman >/dev/null 2>&1; then
        echo "Install them with: sudo pacman -S gtk4 libadwaita webkitgtk-6.0" >&2
    elif command -v zypper >/dev/null 2>&1; then
        echo "Install them with: sudo zypper install libgtk-4-1 libadwaita-1-0 libwebkitgtk-6_0-4" >&2
    else
        echo "Install GTK 4 (4.18 or newer), libadwaita (1.7 or newer) and WebKitGTK 6.0 from your distribution." >&2
    fi
    exit 1
fi

mkdir -p "$prefix/bin" "$prefix/lib" "$prefix/share/applications" "$prefix/share/icons/hicolor/scalable/apps" \
    "$prefix/share/metainfo" "$prefix/share/doc"
rm -rf "$prefix/lib/imapkit-desktop" "$prefix/share/doc/imapkit-desktop"
cp -R "$here/lib/imapkit-desktop" "$prefix/lib/"
cp -R "$here/share/doc/imapkit-desktop" "$prefix/share/doc/"
cp "$here/bin/imapkit-desktop" "$prefix/bin/imapkit-desktop"
cp "$here/share/icons/hicolor/scalable/apps/com.postalsys.ImapKitDesktop.svg" \
    "$prefix/share/icons/hicolor/scalable/apps/"
cp "$here/share/metainfo/com.postalsys.ImapKitDesktop.metainfo.xml" "$prefix/share/metainfo/"
# the menu starts the app by its full path, ~/.local/bin is not on every PATH
sed "s|^Exec=imapkit-desktop|Exec=$prefix/bin/imapkit-desktop|" \
    "$here/share/applications/com.postalsys.ImapKitDesktop.desktop" \
    >"$prefix/share/applications/com.postalsys.ImapKitDesktop.desktop"
cp "$here/uninstall.sh" "$prefix/lib/imapkit-desktop/uninstall.sh"

command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "$prefix/share/applications" || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$prefix/share/icons/hicolor" || true

echo "ImapKit Desktop is installed in $prefix. Start it from the menu or with $prefix/bin/imapkit-desktop."
echo "To remove it: $prefix/lib/imapkit-desktop/uninstall.sh"
