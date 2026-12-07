#!/usr/bin/env bash
# The UI end-to-end test of the Linux app: builds it with the test (TEST=1 scripts/linux-build.sh), then runs the test
# in the container of linux/Dockerfile under Xvfb with a D-Bus session of its own and GTK's cairo renderer, so no GPU
# or desktop is needed. The test (linux/src/e2e.rs) runs the app in its process with a throwaway data folder, drives
# the window from inside and saves its pictures, light and dark, into build/ui-e2e-linux (or $OUT, a folder in the
# tree). NO_BUILD=1 skips the build.
#
#   scripts/linux-ui-e2e.sh [arm64|amd64]
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = arm64 ] || [ "${1:-}" = amd64 ]; then
    LINUX_ARCH=$1
    shift
fi
. scripts/linux-env.sh
OUT=${OUT:-build/ui-e2e-linux}
[ -n "${NO_BUILD:-}" ] || TEST=1 scripts/linux-build.sh "$LINUX_ARCH" >/dev/null
rm -rf "$OUT" && mkdir -p "$OUT"
linux_run "\$ROOT/scripts/linux-ui-e2e-run.sh \$ROOT/build/linux/\$LINUX_ARCH \$ROOT/$OUT"
