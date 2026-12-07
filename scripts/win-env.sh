# Where the Windows build machine is, sourced by the win-*.sh scripts. Override with WIN_HOST and WIN_DIR
WIN_HOST=${WIN_HOST:-andri@10.8.0.8}
# the source and build directory on that machine, in Windows form
WIN_DIR=${WIN_DIR:-'C:\Users\andri\src\imapkit-desktop'}
# the same with forward slashes, for scp and tar
WIN_DIR_FWD=${WIN_DIR//\\//}

# Helpers for the scripts that drive the app on the desktop of the logged in user (an SSH session has no desktop):
# docs-screenshots.sh and win-ui-test.sh

# a connection right after the previous one sometimes fails, so ssh tries again. No shared connection (ControlMaster):
# a long lived one stopped answering scp
WIN_SSH_OPTS=(-o ConnectionAttempts=3)

# runs a cmd command on the machine, without handing the stdin of the script to ssh: win <command>
win() {
    ssh -n "${WIN_SSH_OPTS[@]}" "$WIN_HOST" "$1"
}

# copies files to a directory on the machine: win_copy <file>... <directory with forward slashes>
win_copy() {
    scp -q "${WIN_SSH_OPTS[@]}" "${@:1:$#-1}" "$WIN_HOST:${*: -1}"
}

# empties a directory on the machine. Plain "&", cmd folds a command after "&" into a preceding "if exist"
reset_dir() {
    win "rmdir /s /q \"$1\" >nul 2>&1 & mkdir \"$1\""
}

# deletes a directory on the machine, if it is there
remove_dir() {
    win "rmdir /s /q \"$1\" >nul 2>&1 & exit /b 0"
}

# deletes scheduled tasks and the command files of run_task: delete_tasks <task name>...
delete_tasks() {
    local task command=''
    for task in "$@"; do
        command+="schtasks /delete /tn $task /f >nul 2>&1 & del \"$WIN_DIR\\$task.cmd\" >nul 2>&1 & "
    done
    win "${command}exit /b 0"
}

# runs a command in the desktop session as an interactive scheduled task: run_task <task name> <command>. The command
# goes into <task name>.cmd under WIN_DIR, the command line of a task is limited to 261 characters
run_task() {
    local file
    file=$(mktemp)
    printf '%s\r\n' "$2" >"$file"
    win_copy "$file" "$WIN_DIR_FWD/$1.cmd"
    rm -f "$file"
    win "schtasks /create /tn $1 /tr \"$WIN_DIR\\$1.cmd\" /sc once /st 23:59 /it /f >nul && schtasks /run /tn $1 >nul"
}

# runs a command in the desktop session and waits until it finishes (two minutes at most): desktop <task name> <command>
desktop() {
    run_task "$1" "$2"
    # the wait runs on the machine, one connection instead of one a second
    win "powershell -NoProfile -Command \"\$end = (Get-Date).AddMinutes(2); while ((Get-ScheduledTask -TaskName $1).State -eq 'Running') { if ((Get-Date) -gt \$end) { exit 1 }; Start-Sleep -Milliseconds 200 }\"" || {
        echo "$2 did not finish" >&2
        return 1
    }
}

# closes the app like the installer does (WM_CLOSE, it saves its data), then for sure: close_app <task name>.
# Returns right away when it does not run
close_app() {
    win "tasklist /fi \"imagename eq ImapKitDesktop.exe\" | find /i \"ImapKitDesktop.exe\" >nul" || return 0
    desktop "$1" "taskkill /im ImapKitDesktop.exe"
    win "powershell -NoProfile -Command \"Wait-Process -Name ImapKitDesktop -Timeout 5 -ErrorAction SilentlyContinue\" & taskkill /f /im ImapKitDesktop.exe >nul 2>&1 & exit /b 0"
}

# runs scripts/ui-steps.ps1 (copied to the machine first) with a steps file there and fails unless every step passed
# (or the steps skipped themselves):
# ui_steps <task name> <steps file on the machine>
ui_steps() {
    local result
    desktop "$1" "powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $WIN_DIR\\scripts\\ui-steps.ps1 $2 -Log $2.result"
    result=$(win "type \"$2.result\"" 2>/dev/null | tr -d '\r' || true)
    case "$result" in
        PASS) ;;
        # the steps wait for a view still being built (the skip step)
        SKIP*) echo "$result" >&2 ;;
        *)
            echo "${result:-no result from $2}" >&2
            return 1
            ;;
    esac
}

# fails unless a desktop session is logged in on the machine (query user exits with 1 even when it lists them)
require_desktop() {
    if ! grep -q " Active " <<<"$(win "query user" 2>/dev/null || true)"; then
        echo "No active desktop session on $WIN_HOST, log in (or reconnect the remote desktop) and keep it unlocked" >&2
        exit 1
    fi
}
