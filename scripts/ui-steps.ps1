# Drives the app window with a list of steps, one per line, for repeatable screenshots (scripts/docs-screenshots.sh).
# Control ids are the ones of host-win/src/app.h, the steps act on the controls of the section shown, else on those of
# the main window (the sidebar):
#
#   section <id>        shows a section, by its id in shell/ui.toml (overview, accounts, ... client)
#   skip <reason>       ends the steps without a failure, for a test that waits for a view still being built
#   text <id> <text>    sets the text of a control
#   click <id>          clicks a button
#   select <id> <n>     selects item n of a combo box, as the user would
#   keys <id> <vk,...>  presses keys (virtual key codes) in a control, e.g. 39 is Right in a tab control
#   wait <ms>           waits
#   expect <id> <text>  fails unless the text of a control (the chosen item of a drop-down list) contains the text,
#                       retried for up to 3 seconds, the app updates some controls a moment after a change
#   smtp <port> <to> <subject>
#                       sends a plain message to the SMTP server of the app on 127.0.0.1, without a login
#
#   powershell -File ui-steps.ps1 <steps file> [-Log <file>]
#
# With -Log the result goes to that file, PASS, SKIP with the reason, or FAIL with the step that failed
# (scripts/win-ui-test.sh reads it, a scheduled task has no exit code to hand over)
param([Parameter(Mandatory)][string]$StepsFile, [string]$Log)
$ErrorActionPreference = 'Stop'
$current = 'start'
try {
Add-Type -Namespace Native -Name Win -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr hwnd, int id);
[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, string lParam);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, System.Text.StringBuilder lParam);
'@
$WM_SETTEXT = 0x000C; $WM_KEYDOWN = 0x0100; $WM_KEYUP = 0x0101; $WM_COMMAND = 0x0111; $BM_CLICK = 0x00F5
$CB_SETCURSEL = 0x014E; $CBN_SELCHANGE = 1; $WM_GETTEXT = 0x000D

# the text of a control, a drop-down list answers with its chosen item
function TextOf([int]$id) {
    $buffer = New-Object System.Text.StringBuilder 1024
    [Native.Win]::SendMessage((Control $id), $WM_GETTEXT, [IntPtr]1024, $buffer) | Out-Null
    return $buffer.ToString()
}

# the app may still be starting, its window is waited for
$deadline = (Get-Date).AddSeconds(15)
while (($main = [Native.Win]::FindWindow('ImapKitDesktopMain', [NullString]::Value)) -eq [IntPtr]::Zero) {
    if ((Get-Date) -gt $deadline) { throw 'ImapKit Desktop is not running' }
    Start-Sleep -Milliseconds 200
}

# the section shown is a child of the main window (IDC_SECTION), its controls take the steps
function VisiblePage { [Native.Win]::GetDlgItem($main, 400) }
function Control([int]$id) {
    $control = [Native.Win]::GetDlgItem((VisiblePage), $id)
    if ($control -eq [IntPtr]::Zero) { $control = [Native.Win]::GetDlgItem($main, $id) }
    if ($control -eq [IntPtr]::Zero) { throw "No control $id in the section shown or the main window" }
    return $control
}
# the ids of the sections in the order of shell/ui.toml, which is the order of their menu ids (2000 + index, main.cpp)
$sectionIds = @([regex]::Matches((Get-Content -Raw (Join-Path $PSScriptRoot '..\shell\ui.toml')), '\[\[sections\]\]\s*\r?\nid = "([^"]+)"') | ForEach-Object { $_.Groups[1].Value })

foreach ($line in Get-Content $StepsFile) {
    $line = $line.Trim()
    if (-not $line -or $line.StartsWith('#')) { continue }
    $current = $line
    $step, $rest = $line -split '\s+', 2
    switch ($step) {
        'section' {
            $index = [array]::IndexOf($sectionIds, $rest)
            if ($index -lt 0) { throw "No section $rest in shell/ui.toml" }
            [Native.Win]::SendMessage($main, $WM_COMMAND, [IntPtr](2000 + $index), [IntPtr]::Zero) | Out-Null
            Start-Sleep -Milliseconds 300
        }
        'skip' {
            if ($Log) { Set-Content -Path $Log -Value "SKIP $rest" }
            exit 0
        }
        'text' { $id, $value = $rest -split '\s+', 2; [Native.Win]::SendMessage((Control $id), $WM_SETTEXT, [IntPtr]::Zero, [string]$value) | Out-Null }
        'click' { [Native.Win]::SendMessage((Control $rest), $BM_CLICK, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null }
        'select' {
            $id, $index = $rest -split '\s+'
            $combo = Control $id
            [Native.Win]::SendMessage($combo, $CB_SETCURSEL, [IntPtr][int]$index, [IntPtr]::Zero) | Out-Null
            [Native.Win]::SendMessage((VisiblePage), $WM_COMMAND, [IntPtr](($CBN_SELCHANGE -shl 16) -bor [int]$id), $combo) | Out-Null
        }
        'keys' {
            $id, $keys = $rest -split '\s+'
            $control = Control $id
            foreach ($key in $keys.Split(',')) {
                [Native.Win]::PostMessage($control, $WM_KEYDOWN, [IntPtr][int]$key, [IntPtr]::Zero) | Out-Null
                [Native.Win]::PostMessage($control, $WM_KEYUP, [IntPtr][int]$key, [IntPtr]::Zero) | Out-Null
                Start-Sleep -Milliseconds 150
            }
        }
        'wait' { Start-Sleep -Milliseconds ([int]$rest) }
        'expect' {
            $id, $text = $rest -split '\s+', 2
            if (-not $text) { throw 'expect needs a control id and a text' }
            $deadline = (Get-Date).AddSeconds(3)
            while (-not ($seen = TextOf $id).Contains($text)) {
                if ((Get-Date) -gt $deadline) { throw "control $id has '$seen'" }
                Start-Sleep -Milliseconds 100
            }
        }
        'smtp' {
            $port, $to, $subject = $rest -split '\s+', 3
            $client = New-Object System.Net.Mail.SmtpClient('127.0.0.1', [int]$port)
            try { $client.Send('tester@example.com', $to, $subject, 'Sent by scripts/ui-steps.ps1') } finally { $client.Dispose() }
        }
        default { throw "Unknown step: $line" }
    }
}
if ($Log) { Set-Content -Path $Log -Value 'PASS' }
} catch {
    if ($Log) { Set-Content -Path $Log -Value "FAIL at '$current': $($_.Exception.Message)" } else { throw }
}
