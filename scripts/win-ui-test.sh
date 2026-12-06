#!/usr/bin/env bash
# Runs a GUI test on the Windows machine: starts the built app (scripts/win-build.sh) with a throwaway data
# directory and the settings of the test, drives it with scripts/ui-steps.ps1 and fails unless every step passed.
# The data of the user on that machine is not touched. It needs a logged in, unlocked desktop session there.
#
#   scripts/win-ui-test.sh accounts      runs scripts/ui-tests/accounts.steps with scripts/ui-tests/accounts.json
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/win-env.sh

TEST=${1:?name of a test in scripts/ui-tests}
[ -f "scripts/ui-tests/$TEST.json" ] && [ -f "scripts/ui-tests/$TEST.steps" ] || {
    echo "No test scripts/ui-tests/$TEST.json and .steps" >&2
    exit 2
}
TASK=ImapKitDesktopUiSteps
# the app runs under a task of its own, the steps task would otherwise stay running as long as the app does
APP_TASK=ImapKitDesktopUiApp
DATA="$WIN_DIR\\ui-test-data"
DATA_FWD="$WIN_DIR_FWD/ui-test-data"
TMP_RUN=$(mktemp)

# cmd folds a command after "&" into a preceding "if exist", so these run as separate ssh commands
remove_data() {
    ssh -n "$WIN_HOST" "if exist \"$DATA\" rmdir /s /q \"$DATA\""
}

cleanup() {
    rm -f "$TMP_RUN"
    close_app "$TASK" || true
    remove_data || true
    ssh -n "$WIN_HOST" "schtasks /delete /tn $TASK /f >nul 2>&1 & schtasks /delete /tn $APP_TASK /f >nul 2>&1 & exit /b 0" || true
}

require_desktop
# a copy left over from an earlier run is closed first, then the data directory starts empty
close_app "$TASK"
remove_data
ssh -n "$WIN_HOST" "mkdir \"$DATA\""
trap cleanup EXIT
scp -q "scripts/ui-tests/$TEST.json" "$WIN_HOST:$DATA_FWD/config.json"
scp -q "scripts/ui-tests/$TEST.steps" scripts/ui-steps.ps1 "$WIN_HOST:$DATA_FWD/"
# the command of a scheduled task is limited to 261 characters, a script in the data directory keeps it short
printf '%s\r\n' "powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $DATA\\ui-steps.ps1 $DATA\\$TEST.steps -Log $DATA\\result.txt" >"$TMP_RUN"
scp -q "$TMP_RUN" "$WIN_HOST:$DATA_FWD/run.cmd"

run_task "$APP_TASK" "$WIN_DIR\\build\\ImapKitDesktop.exe --data-dir $DATA"
# ui-steps.ps1 waits for the window, the result file holds PASS or the step that failed
desktop "$TASK" "$DATA\\run.cmd"
RESULT=$(ssh -n "$WIN_HOST" "type \"$DATA\\result.txt\"" 2>/dev/null | tr -d '\r' || true)

echo "$TEST: ${RESULT:-no result}"
[ "$RESULT" = "PASS" ]
