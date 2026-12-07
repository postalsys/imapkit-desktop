# The UI end-to-end test of the Windows app (docs/cross-platform-plan.md, decision 7): starts the built app with a
# throwaway data directory (free ports in config.json, the appearance in preferences.json), checks the sidebar, clicks
# every section with the mouse and takes a picture of the window for each, in a light pass and a dark pass, then one of
# the stopped server. The pictures are win-<light|dark>-<section id>.png and win-light-stopped.png in -Out, with
# log.txt; result.txt says passed, or FAILED and why. The sections and their titles come from shell/ui.toml.
#
#   powershell -ExecutionPolicy Bypass -File scripts\ui-e2e.ps1 [-Exe build\ImapKitDesktop.exe] [-Out build\ui-e2e-win]
#
# Needs a desktop (a logged in, unlocked session, or a CI runner) at 100 percent scaling for pictures of the same size
# on every run, Node.js and the sidecar's dependencies (scripts\win-build.cmd). The control ids are those of
# host-win/src/app.h. The data of the user (%APPDATA%\ImapKitDesktop) is never touched.
param(
    [string]$Exe = (Join-Path $PSScriptRoot '..\build\ImapKitDesktop.exe'),
    [string]$Out = (Join-Path $PSScriptRoot '..\build\ui-e2e-win')
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $Out '*.png'), (Join-Path $Out 'result.txt')
$log = Join-Path $Out 'log.txt'
Set-Content -Path $log -Encoding UTF8 -Value "ImapKit Desktop UI test, $(Get-Date -Format s)"
$script:failures = @()

function Say([string]$text) {
    Add-Content -Path $log -Value $text -Encoding UTF8
    Write-Host $text
}
function Check([bool]$ok, [string]$what) {
    $mark = if ($ok) { 'ok   ' } else { 'FAIL ' }
    Say ($mark + $what)
    if (-not $ok) { $script:failures += $what }
}
# waits until $Condition gives something, at most $Seconds; its value, or $null
function WaitFor([scriptblock]$Condition, [int]$Seconds = 30) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $value = & $Condition
        if ($value) { return $value }
        Start-Sleep -Milliseconds 100
    }
    return $null
}

try {
Add-Type -AssemblyName System.Drawing, Accessibility
Add-Type -ReferencedAssemblies Accessibility -Namespace Native -Name Win -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr hwnd, int id);
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, System.Text.StringBuilder lParam);
[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, ref RECT lParam);
[DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT point);
public struct POINT { public int X, Y; }
[DllImport("oleacc.dll")] static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint id, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object obj);
// the names of the items of a control as screen readers get them (MSAA, its client object)
public static string[] AccessibleNames(IntPtr hwnd) {
    Guid iid = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");
    object found;
    if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC, ref iid, out found) != 0) { return new string[0]; }
    var accessible = (Accessibility.IAccessible)found;
    var names = new string[accessible.accChildCount];
    for (int i = 0; i < names.Length; i++) { names[i] = accessible.get_accName(i + 1); }
    return names;
}
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr SetProcessDpiAwarenessContext(IntPtr context);
[DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint process);
public struct RECT { public int Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)] public struct GUITHREADINFO { public int cbSize, flags; public IntPtr active, focus, capture, menuOwner, moveSize, caret; public RECT caretRect; }
[DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref GUITHREADINFO info);
// the window with the keyboard focus in the thread of `window`
public static IntPtr FocusOf(IntPtr window) {
    uint pid;
    var info = new GUITHREADINFO { cbSize = Marshal.SizeOf(typeof(GUITHREADINFO)) };
    return GetGUIThreadInfo(GetWindowThreadProcessId(window, out pid), ref info) ? info.focus : IntPtr.Zero;
}
[StructLayout(LayoutKind.Sequential)] struct MouseInput { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
[StructLayout(LayoutKind.Sequential)] struct KeyInput { public ushort vk, scan; public uint flags, time; public IntPtr extra; public uint pad1, pad2; }
[StructLayout(LayoutKind.Explicit)] struct Input { [FieldOffset(0)] public uint type; [FieldOffset(8)] public MouseInput mouse; [FieldOffset(8)] public KeyInput key; }
[DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] inputs, int size);
// the mouse as a user's: moved to (x, y), screen pixels, with the left button pressed (0x0002), let go (0x0004) or neither
static void Mouse(int x, int y, uint button) {
    var input = new Input { type = 0 };
    input.mouse.dx = x * 65535 / (GetSystemMetrics(0) - 1);
    input.mouse.dy = y * 65535 / (GetSystemMetrics(1) - 1);
    input.mouse.flags = button | 0x0001 | 0x8000;
    SendInput(1, new[] { input }, Marshal.SizeOf(typeof(Input)));
    System.Threading.Thread.Sleep(60);
}
public static void Click(int x, int y) {
    foreach (uint button in new uint[] { 0, 0x0002, 0x0004 }) { Mouse(x, y, button); }
}
public static void MoveTo(int x, int y) { Mouse(x, y, 0); }
static void Key(ushort vk, bool up) {
    var input = new Input { type = 1 };
    input.key.vk = vk;
    input.key.flags = up ? 2u : 0u;
    SendInput(1, new[] { input }, Marshal.SizeOf(typeof(Input)));
    System.Threading.Thread.Sleep(40);
}
// a key pressed as a user presses it, with a modifier held unless it is 0 (0x11 Ctrl, 0x12 Alt)
public static void Press(ushort vk, ushort modifier) {
    if (modifier != 0) { Key(modifier, false); }
    Key(vk, false); Key(vk, true);
    if (modifier != 0) { Key(modifier, true); }
}
[DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr menu, int position);
[DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr menu);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetMenuString(IntPtr menu, uint item, System.Text.StringBuilder text, int max, uint flags);
[DllImport("user32.dll")] public static extern uint GetMenuState(IntPtr menu, uint item, uint flags);
'@
# physical pixels, as the app (per-monitor DPI v2) and the pictures have them
[void][Native.Win]::SetProcessDpiAwarenessContext([IntPtr](-4))
$WM_GETTEXT = 0x000D; $WM_CLOSE = 0x0010; $LB_GETTEXT = 0x0189; $LB_GETCOUNT = 0x018B; $LB_GETCURSEL = 0x0188; $LB_GETITEMRECT = 0x0198
$IDC_SECTIONS = 301; $IDC_STATE = 302; $IDC_SERVER = 304; $IDC_SECTION = 400; $IDC_TITLE = 401

# the sections of shell/ui.toml, in order: their ids and titles
$toml = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\shell\ui.toml')
$sections = @([regex]::Matches($toml, '\[\[sections\]\]\s*\r?\nid = "([^"]+)"[^\[]*?title = "([^"]+)"') | ForEach-Object {
    [pscustomobject]@{ Id = $_.Groups[1].Value; Title = $_.Groups[2].Value }
})
$groups = @([regex]::Matches(($toml -split '\[\[sections\]\]')[0], '(?m)^\w+ = "([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
Check ($sections.Count -eq 11 -and $groups.Count -eq 3) "shell/ui.toml has 11 sections in 3 groups ($($sections.Count), $($groups.Count))"

function TextOf([IntPtr]$window) {
    $buffer = New-Object System.Text.StringBuilder 1024
    [void][Native.Win]::SendMessage($window, $WM_GETTEXT, [IntPtr]1024, $buffer)
    $buffer.ToString()
}
function ListText([IntPtr]$list, [int]$row) {
    $buffer = New-Object System.Text.StringBuilder 256
    [void][Native.Win]::SendMessage($list, $LB_GETTEXT, [IntPtr]$row, $buffer)
    $buffer.ToString()
}
function StateText { TextOf ([Native.Win]::GetDlgItem($script:main, $IDC_STATE)) }
function SectionTitle { TextOf ([Native.Win]::GetDlgItem([Native.Win]::GetDlgItem($script:main, $IDC_SECTION), $IDC_TITLE)) }
# a click in the middle of a row of the sidebar, as a user clicks it
function ClickRow([string]$title) {
    $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
    $count = [int][Native.Win]::SendMessage($list, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero)
    $row = @(0..($count - 1) | Where-Object { (ListText $list $_) -eq $title })
    if ($row.Count -ne 1) { return $false }
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::SendMessage($list, $LB_GETITEMRECT, [IntPtr]$row[0], [ref]$rect)
    $point = New-Object Native.Win+POINT
    $point.X = [int](($rect.Left + $rect.Right) / 2); $point.Y = [int](($rect.Top + $rect.Bottom) / 2)
    [void][Native.Win]::ClientToScreen($list, [ref]$point)
    [Native.Win]::Click($point.X, $point.Y)
    return $true
}
# a click in the middle of a window (a button)
function ClickWindow([IntPtr]$window) {
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($window, [ref]$rect)
    [Native.Win]::Click([int](($rect.Left + $rect.Right) / 2), [int](($rect.Top + $rect.Bottom) / 2))
}
# the items of a menu: their words without the access key and the key, whether checked and whether grayed
function MenuItems([IntPtr]$menu) {
    @(0..([Native.Win]::GetMenuItemCount($menu) - 1) | ForEach-Object {
        $text = New-Object System.Text.StringBuilder 256
        [void][Native.Win]::GetMenuString($menu, [uint32]$_, $text, 256, 0x400)
        $state = [Native.Win]::GetMenuState($menu, [uint32]$_, 0x400)
        [pscustomobject]@{ Raw = $text.ToString(); Text = ($text.ToString() -split "`t")[0].Replace('&', ''); Checked = ($state -band 0x8) -ne 0; Grayed = ($state -band 0x3) -ne 0 }
    })
}
# the mouse off the sidebar and its button, onto the section, so no row is drawn as under the mouse
function MouseAway {
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($script:main, [ref]$rect)
    [Native.Win]::MoveTo($rect.Right - 60, $rect.Bottom - 60)
}
# a picture of the window as it is on screen (with Mica, which a window's own drawing leaves out)
# (-Keep: as it is, a menu open)
function Shot([string]$name, [switch]$Keep) {
    if (-not $Keep) { [void][Native.Win]::SetForegroundWindow($script:main) }
    Start-Sleep -Milliseconds 600
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($script:main, [ref]$rect)
    $bitmap = New-Object System.Drawing.Bitmap ($rect.Right - $rect.Left), ($rect.Bottom - $rect.Top)
    for ($try = 1; ; $try++) {
        try {
            [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bitmap.Size)
            break
        } catch {
            # the desktop of a remote session may refuse a copy for a moment
            if ($try -ge 10) { throw }
            Start-Sleep -Seconds 1
        }
    }
    $file = Join-Path $Out "$name.png"
    $bitmap.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
    Check (Test-Path $file) "a picture of $name"
    return $bitmap
}
# free TCP ports on 127.0.0.1, so the test does not meet a running copy
function FreePorts([int]$count) {
    $listeners = @(1..$count | ForEach-Object {
        $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
        $listener.Start()
        $listener
    })
    $ports = @($listeners | ForEach-Object { $_.LocalEndpoint.Port })
    $listeners | ForEach-Object { $_.Stop() }
    return $ports
}

$exePath = (Resolve-Path $Exe).Path
if (Get-Process ImapKitDesktop -ErrorAction SilentlyContinue) {
    throw 'ImapKit Desktop is running, close it first: one copy runs per user and the test would drive that one'
}

foreach ($appearance in 'light', 'dark') {
    Say "-- the $appearance pass"
    $data = Join-Path $env:TEMP ("imapkit-desktop-ui-e2e-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    $imap, $imaps, $smtp = FreePorts 3
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText((Join-Path $data 'config.json'), "{`"imapPort`":$imap,`"imapsPort`":$imaps,`"smtpPort`":$smtp}", $utf8)
    [System.IO.File]::WriteAllText((Join-Path $data 'preferences.json'), "{`"appearance`":`"$appearance`"}", $utf8)
    $process = Start-Process -FilePath $exePath -ArgumentList '--data-dir', "`"$data`"" -PassThru
    try {
        $script:main = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopMain', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } }
        if (-not $script:main) { throw 'the window did not show' }
        # the same place and size on every run, in front
        [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), 40, 40, 1080, 760, 0x0040)
        [void][Native.Win]::SetForegroundWindow($script:main)
        $dpi = [Native.Win]::GetDpiForWindow($script:main)
        Check ($dpi -eq 96) "the window is at 100 percent scaling (DPI $dpi)"

        $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
        $rows = @(0..([int][Native.Win]::SendMessage($list, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) - 1) | ForEach-Object { ListText $list $_ })
        $missing = @($sections.Title + $groups | Where-Object { $rows -notcontains $_ })
        Check ($rows.Count -eq 14 -and $missing.Count -eq 0) "the sidebar lists the 3 groups and 11 sections ($($rows -join ', '))"
        $names = [Native.Win]::AccessibleNames($list)
        Check (($names -join '|') -eq ($rows -join '|')) "screen readers get the same names ($($names -join ', '))"
        Check ([bool](WaitFor { (StateText) -eq 'Running' })) "the sidebar says Running ($(StateText))"
        # a client logged in for the whole pass, the count after Connections
        $client = New-Object System.Net.Sockets.TcpClient '127.0.0.1', $imap
        $stream = $client.GetStream()
        $login = [System.Text.Encoding]::ASCII.GetBytes("a LOGIN testuser testpass`r`n")
        $stream.Write($login, 0, $login.Length)
        Start-Sleep -Milliseconds 500

        foreach ($section in $sections) {
            if (-not (ClickRow $section.Title)) {
                Check $false "the sidebar has a row $($section.Title)"
                continue
            }
            Check ([bool](WaitFor { (SectionTitle) -eq $section.Title } 5)) "a click on $($section.Title) shows it ($(SectionTitle))"
            MouseAway
            $bitmap = Shot "win-$appearance-$($section.Id)"
            if ($section.Id -eq 'overview') {
                # the section's layer is light in the light pass, dark in the dark one
                $pixel = $bitmap.GetPixel($bitmap.Width - 120, $bitmap.Height - 120)
                $dark = ($pixel.R + $pixel.G + $pixel.B) / 3 -lt 128
                Check ($dark -eq ($appearance -eq 'dark')) "the window is $appearance (the layer is $($pixel.R),$($pixel.G),$($pixel.B))"
            }
        }

        Say '-- the menus'
        [void](ClickRow 'Overview')
        MouseAway
        # File with Restart and Stop while the server runs, Start only while it does not
        [Native.Win]::Press(0x46, 0x12)
        Start-Sleep -Milliseconds 500
        $file = @(MenuItems ([Native.Win]::GetSubMenu([Native.Win]::GetMenu($script:main), 0)) | Where-Object { $_.Text })
        $words = @($file | ForEach-Object { $_.Text })
        Check (($words -contains 'Restart server') -and ($words -contains 'Stop server') -and ($words -notcontains 'Start server') -and ($words -contains 'Exit')) "File has Restart server and Stop server ($($words -join ', '))"
        [void](Shot "win-$appearance-menu-file" -Keep)
        [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
        # View > Appearance with the appearance of the pass checked
        # (Alt+V, then A for Appearance)
        $view = [Native.Win]::GetSubMenu([Native.Win]::GetMenu($script:main), 1)
        [Native.Win]::Press(0x56, 0x12)
        Start-Sleep -Milliseconds 300
        $items = @(MenuItems $view)
        $words = @($items | ForEach-Object { $_.Raw })
        Check (($words[0..3] -join '|') -eq "&Overview`tCtrl+1|&Connections`tCtrl+2|M&essages`tCtrl+3|C&lient`tCtrl+4") "View has the sections with their keys ($($words[0..3] -join ', '))"
        Check (($words -contains '&Appearance') -and ($words -contains 'Show &messages as sent')) "View has the access keys A and M ($($words -join ', '))"
        [Native.Win]::Press(0x41, 0)
        Start-Sleep -Milliseconds 500
        $appearanceMenu = [Native.Win]::GetSubMenu($view, [array]::IndexOf(@($items | ForEach-Object { $_.Text }), 'Appearance'))
        $checked = @(MenuItems $appearanceMenu | Where-Object { $_.Checked } | ForEach-Object { $_.Text })
        Check (($checked -join ',') -eq (Get-Culture).TextInfo.ToTitleCase($appearance)) "View > Appearance has $appearance checked ($($checked -join ','))"
        [void](Shot "win-$appearance-menu-view" -Keep)
        [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
        Start-Sleep -Milliseconds 300
        # Show messages as sent (Alt+V, M) is a check item: checked while on, off again
        foreach ($on in $true, $false) {
            [Native.Win]::Press(0x56, 0x12)
            Start-Sleep -Milliseconds 300
            [Native.Win]::Press(0x4D, 0)
            Start-Sleep -Milliseconds 700
            [Native.Win]::Press(0x56, 0x12)
            Start-Sleep -Milliseconds 500
            $asSent = @(MenuItems $view | Where-Object { $_.Text -eq 'Show messages as sent' })
            Check ($asSent.Count -eq 1 -and $asSent[0].Checked -eq $on) "Show messages as sent is checked: $on"
            if ($on) { [void](Shot "win-$appearance-menu-view-as-sent" -Keep) }
            [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
            Start-Sleep -Milliseconds 300
        }

        if ($appearance -eq 'light') {
            Say '-- the keyboard'
            [void][Native.Win]::SetForegroundWindow($script:main)
            [void](ClickRow 'Overview')
            # Ctrl+3 is Messages, Ctrl+1 Overview (shell/ui.toml)
            [Native.Win]::Press(0x33, 0x11)
            Check ([bool](WaitFor { (SectionTitle) -eq 'Messages' } 5)) "Ctrl+3 shows Messages ($(SectionTitle))"
            [Native.Win]::Press(0x31, 0x11)
            Check ([bool](WaitFor { (SectionTitle) -eq 'Overview' } 5)) "Ctrl+1 shows Overview ($(SectionTitle))"
            # Down from Overview to Accounts, past no group title; Up again
            [Native.Win]::Press(0x28, 0)
            Check ([bool](WaitFor { (SectionTitle) -eq 'Accounts' } 5)) "Down in the sidebar shows Accounts ($(SectionTitle))"
            [Native.Win]::Press(0x26, 0)
            Check ([bool](WaitFor { (SectionTitle) -eq 'Overview' } 5)) "Up shows Overview again ($(SectionTitle))"
            # F6 moves the keyboard to the section and back
            $section = [Native.Win]::GetDlgItem($script:main, $IDC_SECTION)
            [Native.Win]::Press(0x75, 0)
            Check ([bool](WaitFor { [Native.Win]::FocusOf($script:main) -eq $section } 5)) 'F6 moves the keyboard to the section'
            [void](Shot 'win-light-focus-section')
            [Native.Win]::Press(0x75, 0)
            Check ([bool](WaitFor { [Native.Win]::FocusOf($script:main) -eq $list } 5)) 'F6 moves it back to the sidebar'
            [void](Shot 'win-light-focus-sidebar')

            Say '-- Stop and Start'
            ClickWindow ([Native.Win]::GetDlgItem($script:main, $IDC_SERVER))
            Check ([bool](WaitFor { (StateText) -eq 'Stopped' })) "Stop stops the server ($(StateText))"
            MouseAway
            [void](Shot 'win-light-stopped')
            ClickWindow ([Native.Win]::GetDlgItem($script:main, $IDC_SERVER))
            Check ([bool](WaitFor { (StateText) -eq 'Running' })) "Start starts it again ($(StateText))"
        }

        # File > Exit's way: the app saves and ends
        [void][Native.Win]::PostMessage($script:main, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)
        Check ($process.WaitForExit(15000)) 'the app ends when its window is closed'
    } finally {
        if ($client) { $client.Dispose(); $client = $null }
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $data
    }
}
} catch {
    $script:failures += "the run stopped: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    Say "FAIL the run stopped: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
}
$result = if ($script:failures.Count -eq 0) { 'passed' } else { "FAILED: $($script:failures -join '; ')" }
Say $result
Set-Content -Path (Join-Path $Out 'result.txt') -Value $result
if ($script:failures.Count -ne 0) { exit 1 }
