# Where the Windows build machine is, sourced by the win-*.sh scripts. Override with WIN_HOST and WIN_DIR
WIN_HOST=${WIN_HOST:-andri@10.8.0.8}
# the source and build directory on that machine, in Windows form
WIN_DIR=${WIN_DIR:-'C:\Users\andri\src\imapkit-desktop'}
# the same with forward slashes, for scp and tar
WIN_DIR_FWD=${WIN_DIR//\\//}

# Helpers for the scripts that drive the app on the desktop of the logged in user (an SSH session has no desktop):
# docs-screenshots.sh and win-ui-test.sh. ssh -n keeps a script from handing its own stdin to ssh

# creates an interactive scheduled task and runs it: run_task <task name> <command>
run_task() {
    ssh -n "$WIN_HOST" "schtasks /create /tn $1 /tr \"$2\" /sc once /st 23:59 /it /f >nul && schtasks /run /tn $1 >nul"
}

# runs a command in the desktop session and waits until it finishes: desktop <task name> <command>
desktop() {
    run_task "$1" "$2"
    for _ in $(seq 1 120); do
        sleep 1
        ssh -n "$WIN_HOST" "schtasks /query /tn $1 /fo csv /nh" | grep -q Running || return 0
    done
    echo "$2 did not finish" >&2
    return 1
}

# closes the app like the installer does (WM_CLOSE, it saves its data), then for sure: close_app <task name>
close_app() {
    desktop "$1" "taskkill /im ImapKitDesktop.exe"
    sleep 3
    ssh -n "$WIN_HOST" "taskkill /f /im ImapKitDesktop.exe >nul 2>&1 & exit /b 0"
}

# fails unless a desktop session is logged in on the machine (query user exits with 1 even when it lists them)
require_desktop() {
    # a few tries, an ssh connection right after the previous run sometimes fails
    for _ in 1 2 3; do
        grep -q " Active " <<<"$(ssh -n "$WIN_HOST" "query user" 2>/dev/null || true)" && return 0
        sleep 2
    done
    echo "No active desktop session on $WIN_HOST, log in (or reconnect the remote desktop) and keep it unlocked" >&2
    exit 1
}
