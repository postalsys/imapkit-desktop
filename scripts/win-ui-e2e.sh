#!/usr/bin/env bash
# Runs the UI end-to-end test (scripts/ui-e2e.ps1) against the built app on the desktop of the Windows machine, through
# an interactive scheduled task, and copies its log and pictures to build/ui-e2e-win here (or $OUT). Build first with
# scripts/win-build.sh. Needs a logged in, unlocked desktop session at 100 percent scaling (UI_E2E_ARGS="-Dpi 144" for a
# session at 150 percent); a running copy of the app
# there is closed first (it saves its data), the data of the user is not touched.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/win-env.sh
OUT=${OUT:-build/ui-e2e-win}
TASK=ImapKitDesktopUiE2e
RESULT="$WIN_DIR\\build\\ui-e2e-win\\result.txt"

require_desktop
close_app "$TASK"
trap 'delete_tasks "$TASK" || true' EXIT
# the test of this checkout, also when the machine has an older copy of the scripts
win_copy scripts/ui-e2e.ps1 scripts/win-native.ps1 "$WIN_DIR_FWD/scripts/"
win_copy shell/generated/ui.json "$WIN_DIR_FWD/shell/generated/"
win "del /q \"$RESULT\" >nul 2>&1 & exit /b 0"
run_task "$TASK" "powershell -NoProfile -ExecutionPolicy Bypass -File $WIN_DIR\\scripts\\ui-e2e.ps1 ${UI_E2E_ARGS:-}"
# one session that waits on the Windows side for the result, up to fifteen minutes
result=$(win "powershell -NoProfile -Command \"\$f='$RESULT'; for (\$i = 0; \$i -lt 900 -and -not (Test-Path \$f); \$i++) { Start-Sleep 1 }; if (Test-Path \$f) { (Get-Content \$f).Trim() }\"" | tr -d '\r' || true)
rm -rf "$OUT" && mkdir -p "$OUT"
# tar rather than scp with a wildcard, which stalled on the Windows side
win "tar -cf - -C $WIN_DIR_FWD/build/ui-e2e-win ." | tar -xf - -C "$OUT" || true
cat "$OUT/log.txt" 2>/dev/null || true
if [ -z "$result" ]; then
    echo "no result, is a desktop session logged in and not locked?" >&2
    exit 1
fi
[ "$result" = passed ]
