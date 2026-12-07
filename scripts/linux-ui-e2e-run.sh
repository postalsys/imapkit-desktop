#!/usr/bin/env bash
# Runs the built UI end-to-end test of the Linux app headless: Xvfb, a D-Bus session of its own, GTK's cairo
# renderer. Used by scripts/linux-ui-e2e.sh in the container and by CI.
#
#   scripts/linux-ui-e2e-run.sh <build/linux/<arch>, from TEST=1 scripts/linux-build.sh> <output folder>
set -euo pipefail
build=$1
out=$2
mkdir -p "$out"
export IMAPKIT_DESKTOP_RESOURCES="$build/usr/lib/imapkit-desktop"
export GSK_RENDERER=cairo
# WebKit's web process sandbox (bubblewrap) needs user namespaces, which a container does not give: it is off
# for the test only
export WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1
export LIBGL_ALWAYS_SOFTWARE=1
export NO_AT_BRIDGE=1
export GTK_A11Y=none
export LANG=${LANG:-C.UTF-8}
# a GLib or GTK critical ends the test where it happens rather than passing unseen
export G_DEBUG=${G_DEBUG:-fatal-criticals}
xvfb-run -a -s "-screen 0 1600x1100x24" dbus-run-session -- "$build/imapkit-desktop-e2e" --e2e "$out" 2>&1 |
    tee "$out/log.txt"
