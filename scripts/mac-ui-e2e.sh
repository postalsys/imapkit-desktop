#!/usr/bin/env bash
# The UI end-to-end test of the Mac app: builds it with the test (scripts/mac-build.sh), runs the test with a throwaway
# data directory and puts the screenshots into build/ui-e2e-mac (or $OUT). It needs no accessibility or screen
# recording permission, the test drives the app from inside its process.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${OUT:-build/ui-e2e-mac}
[ -n "${NO_BUILD:-}" ] || TEST=1 scripts/mac-build.sh >/dev/null
DATA=$(mktemp -d)
# the sidecar can still be saving into the data directory while it shuts down: stop it, then remove the directory,
# and never let the cleanup turn a passed test into a failure
cleanup() {
    pkill -f -- "--data-dir $DATA" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
        rm -rf "$DATA" 2>/dev/null && return 0
        sleep 1
    done
    echo "could not remove $DATA" >&2
}
trap cleanup EXIT
rm -rf "$OUT" && mkdir -p "$OUT"
# free ports for the servers, so the test does not meet a running copy
read -r IMAP IMAPS SMTP <<<"$(node -e "
const net = require('net');
const free = () => new Promise(r => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => r(p)); }); });
Promise.all([free(), free(), free()]).then(p => console.log(p.join(' ')));")"
printf '{"imapPort":%s,"imapsPort":%s,"smtpPort":%s}\n' "$IMAP" "$IMAPS" "$SMTP" >"$DATA/config.json"
"build/mac/ImapKit Desktop.app/Contents/MacOS/ImapKitDesktopUITest" --data-dir "$DATA" --out "$OUT"
