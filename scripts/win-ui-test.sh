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

cleanup() {
    close_app "$TASK" || true
    remove_dir "$DATA" || true
    delete_tasks "$TASK" "$APP_TASK" || true
}

require_desktop
# a copy left over from an earlier run is closed first, then the data directory starts empty
close_app "$TASK"
reset_dir "$DATA"
trap cleanup EXIT
win_copy "scripts/ui-tests/$TEST.json" "$WIN_DIR_FWD/ui-test-data/config.json"
win_copy "scripts/ui-tests/$TEST.steps" "$WIN_DIR_FWD/ui-test-data/"
# the steps runner of this checkout, also when the machine has an older copy of the scripts
win_copy scripts/ui-steps.ps1 scripts/win-native.ps1 "$WIN_DIR_FWD/scripts/"
win_copy shell/generated/ui.json "$WIN_DIR_FWD/shell/generated/"

run_task "$APP_TASK" "$WIN_DIR\\build\\ImapKitDesktop.exe --data-dir $DATA"
# ui-steps.ps1 waits for the window
if ui_steps "$TASK" "$DATA\\$TEST.steps"; then
    echo "$TEST: PASS"
else
    echo "$TEST: FAIL" >&2
    exit 1
fi
