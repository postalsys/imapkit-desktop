#!/usr/bin/env bash
# Runs a GUI test on the Windows machine: starts the built app (scripts/win-build.sh) with a throwaway data
# directory and the config of the test, drives it with scripts/ui-steps.ps1 and fails unless every step passed.
# The user's own data on that machine is not touched. It needs a logged in, unlocked desktop session there.
#
#   scripts/win-ui-test.sh accounts      runs scripts/ui-tests/accounts.steps with scripts/ui-tests/accounts.json
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/win-env.sh
TEST=${1:?name of a test in scripts/ui-tests}
DIR='C:\Users\andri\ikd-ui-test'
DIR_FWD=${DIR//\\//}

ssh -n "$WIN_HOST" "taskkill /im ImapKitDesktop.exe /f >nul 2>&1 & if exist $DIR rmdir /s /q $DIR" || true
ssh -n "$WIN_HOST" "mkdir $DIR"
scp -q "scripts/ui-tests/$TEST.json" "$WIN_HOST:$DIR_FWD/config.json"
scp -q "scripts/ui-tests/$TEST.steps" scripts/ui-steps.ps1 "$WIN_HOST:$DIR_FWD/"

# both run on the desktop of the logged in user, an SSH session has none
ssh -n "$WIN_HOST" "schtasks /create /tn ImapKitDesktopUiTest /tr \"$WIN_DIR\\build\\ImapKitDesktop.exe --data-dir $DIR\" /sc once /st 23:59 /it /f >nul && schtasks /run /tn ImapKitDesktopUiTest >nul"
sleep 4
ssh -n "$WIN_HOST" "schtasks /create /tn ImapKitDesktopUiSteps /tr \"powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $DIR\\ui-steps.ps1 $DIR\\$TEST.steps -Log $DIR\\result.txt\" /sc once /st 23:59 /it /f >nul && schtasks /run /tn ImapKitDesktopUiSteps >nul"

RESULT=''
for _ in $(seq 1 60); do
    if RESULT=$(ssh -n "$WIN_HOST" "type $DIR\\result.txt" 2>/dev/null) && [ -n "$RESULT" ]; then
        break
    fi
    sleep 1
done
ssh -n "$WIN_HOST" "taskkill /im ImapKitDesktop.exe /f >nul 2>&1 & schtasks /delete /tn ImapKitDesktopUiTest /f >nul 2>&1 & schtasks /delete /tn ImapKitDesktopUiSteps /f >nul 2>&1" || true
ssh -n "$WIN_HOST" "rmdir /s /q $DIR" || true

RESULT=$(printf '%s' "$RESULT" | tr -d '\r')
echo "$TEST: ${RESULT:-no result, is a desktop session logged in and not locked?}"
[ "$RESULT" = "PASS" ]
