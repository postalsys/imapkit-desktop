# The UI end-to-end test of the Windows app (docs/cross-platform-plan.md, decision 7): starts the built app with a
# throwaway data directory (free ports in config.json, the appearance in preferences.json), checks the sidebar, clicks
# every section with the mouse and takes a picture of the window for each, in a light pass and a dark pass, then one of
# the stopped server. The pictures are win-<light|dark>-<section id>.png and win-light-stopped.png in -Out, with
# log.txt; result.txt says passed, or FAILED and why. The sections, their titles and the words come from
# shell/generated/ui.json.
#
#   powershell -ExecutionPolicy Bypass -File scripts\ui-e2e.ps1 [-Exe build\ImapKitDesktop.exe] [-Out build\ui-e2e-win] [-Dpi 144] [-TestDpi 144]
#
# -TestDpi 144 runs the app at 150 percent on a desktop at 100 percent (its --test-dpi flag), without touching the
# desktop's settings: scripts/win-ui-e2e.sh with UI_E2E_ARGS="-TestDpi 144" OUT=build/ui-e2e-win-150. Windows still
# draws the title bar and the menus at the desktop's scaling then.
#
# Needs a desktop (a logged in, unlocked session, or a CI runner) at 100 percent scaling for pictures of the same size
# on every run, Node.js and the sidecar's dependencies (scripts\win-build.cmd). The control ids are those of
# host-win/src/app.h. The data of the user (%APPDATA%\ImapKitDesktop) is never touched.
param(
    [string]$Exe = (Join-Path $PSScriptRoot '..\build\ImapKitDesktop.exe'),
    [string]$Out = (Join-Path $PSScriptRoot '..\build\ui-e2e-win'),
    # the scaling the desktop runs at, in DPI (96 is 100 percent, 144 150 percent); the window's sizes follow it
    [int]$Dpi = 96,
    # the DPI the app lays out and draws at whatever the desktop's scaling (its --test-dpi flag): 144 for 150 percent
    # on a desktop at 100 percent, without changing its settings
    [int]$TestDpi = 0,
    # only the steps of one section, in the light pass, to work on it: overview, extensions, accounts, connections,
    # client or messages
    [string]$Only = '',
    # with -Only: in the dark pass instead of the light one
    [switch]$Dark,
    # a smaller screen than the machine's, as a CI runner's (width x height, 96 DPI pixels), to try the steps there
    [string]$Screen = ''
)
$ErrorActionPreference = 'Stop'
# the DPI the app draws at: the desktop's (-Dpi), or the one the test forces (-TestDpi). The test process is per-monitor
# DPI aware (below), so the screen's work area and the window's places and sizes are physical pixels in both cases, and
# one conversion holds for them: a size of the app in 96 DPI pixels is size * $Dpi / 96 physical pixels. A desktop at
# 150 percent with -Dpi 144 and one at 100 percent with -TestDpi 144 come out the same; the first is not tried here (the
# test machine keeps its settings), it follows from the same conversion.
if ($TestDpi) { $Dpi = $TestDpi }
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
. (Join-Path $PSScriptRoot 'win-native.ps1')
# physical pixels, as the app (per-monitor DPI v2) and the pictures have them (see $Dpi above)
[void][Native.Win]::SetProcessDpiAwarenessContext([IntPtr](-4))

# the sections of the table, in order, and the titles of the groups
$sections = @($ui.sections | ForEach-Object { [pscustomobject]@{ Id = $_.id; Title = $_.title } })
$groups = @($ui.groups.PSObject.Properties | ForEach-Object { $_.Value })
Check ($sections.Count -eq 11 -and $groups.Count -eq 3) "the tables have 11 sections in 3 groups ($($sections.Count), $($groups.Count))"
$uiWords = $ui.words

function ListText([IntPtr]$list, [int]$row) {
    $buffer = New-Object System.Text.StringBuilder 256
    [void][Native.Win]::SendMessage($list, $LB_GETTEXT, [IntPtr]$row, $buffer)
    $buffer.ToString()
}
# the items of a drop-down (CB_GETCOUNT, CB_GETLBTEXT)
function ComboItems([IntPtr]$combo) {
    $count = [int][Native.Win]::SendMessage($combo, 0x0146, [IntPtr]::Zero, [IntPtr]::Zero)
    @(0..($count - 1) | Where-Object { $count -gt 0 } | ForEach-Object {
        $buffer = New-Object System.Text.StringBuilder 256
        [void][Native.Win]::SendMessage($combo, 0x0148, [IntPtr]$_, $buffer)
        $buffer.ToString()
    })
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
# a section shown through its sidebar row, clicked once more when the remote desktop dropped the click
function GoToSection([string]$title) {
    [void](ClickRow $title)
    if (-not (WaitFor { (SectionTitle) -eq $title } 2)) { [void](ClickRow $title) }
    [void](WaitFor { (SectionTitle) -eq $title } 5)
}
# a click in the middle of a window (a button)
function ClickWindow([IntPtr]$window) {
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($window, [ref]$rect)
    [Native.Win]::Click([int](($rect.Left + $rect.Right) / 2), [int](($rect.Top + $rect.Bottom) / 2))
}
# the items of a menu: their words without the access key and the key, whether checked and whether grayed
function MenuItems([IntPtr]$menu) {
    # an empty or missing menu has no items (0..-1 would count down over two that do not exist)
    $count = [Native.Win]::GetMenuItemCount($menu)
    if ($count -le 0) { return @() }
    @(0..($count - 1) | ForEach-Object {
        $text = New-Object System.Text.StringBuilder 256
        [void][Native.Win]::GetMenuString($menu, [uint32]$_, $text, 256, 0x400)
        $state = [Native.Win]::GetMenuState($menu, [uint32]$_, 0x400)
        [pscustomobject]@{ Raw = $text.ToString(); Text = ($text.ToString() -split "`t")[0].Replace('&', ''); Checked = ($state -band 0x8) -ne 0; Grayed = ($state -band 0x3) -ne 0 }
    })
}
# the section's window and the words of its labels
function Section { [Native.Win]::GetDlgItem($script:main, $IDC_SECTION) }
function Texts { @([Native.Win]::Children((Section), 'Static') | ForEach-Object { TextOf $_ }) }
function HasText([string]$part) { [bool](@(Texts) | Where-Object { $_.Contains($part) }) }
# a field of the section by its name (the title of its row), a button or switch by its words
function FieldNamed([string]$name) { @([Native.Win]::Children((Section), 'Edit') | Where-Object { [Native.Win]::AccessibleName($_) -eq $name })[0] }
function ButtonNamed([IntPtr]$parent, [string]$words) { @([Native.Win]::Children($parent, 'Button') | Where-Object { (TextOf $_) -eq $words })[0] }
function SetText([IntPtr]$window, [string]$text) { [void][Native.Win]::SendMessage($window, $WM_SETTEXT, [IntPtr]::Zero, $text) }
function BarShown { [Native.Win]::IsWindowVisible([Native.Win]::GetDlgItem((Section), $IDC_RESTART)) }

# Overview: where it listens, the client settings, a changed port with the restart bar, Restart
function OverviewSteps {
    Say '-- Overview'
    GoToSection 'Overview'
    Check ([bool](WaitFor { HasText 'A test account' } 10)) 'Overview lists the client settings'
    Check (HasText "$script:imap") "the client settings show the IMAP port ($script:imap)"
    Check (-not (HasText 'Status')) 'Overview has no Status group, the sidebar shows the state'
    $field = FieldNamed 'IMAP port'
    if (-not $field) { Check $false 'Overview has the IMAP port field'; return }
    $changed = (FreePorts 1)[0]
    SetText $field "$changed"
    Check ([bool](WaitFor { BarShown } 5)) 'a changed port shows the restart bar'
    Check ([bool](WaitFor { HasText "$changed" } 10)) 'the client settings show the new port'
    MouseAway
    [void](Shot 'win-light-overview-changed')
    ClickWindow ([Native.Win]::GetDlgItem((Section), $IDC_RESTART))
    Check ([bool](WaitFor { -not (BarShown) -and (TextOf ([Native.Win]::GetDlgItem($script:main, $IDC_DETAIL))).EndsWith(":$changed") } 20)) "Restart applies the change ($(TextOf ([Native.Win]::GetDlgItem($script:main, $IDC_DETAIL))))"
    $script:imap = $changed
}

# Extensions: the catalog in groups, a switch that loads another extension, the restart bar, Discard
function ExtensionsSteps {
    Say '-- Extensions'
    GoToSection 'Extensions'
    Check ([bool](WaitFor { @(Texts) | Where-Object { $_.StartsWith('QRESYNC') } } 10)) 'Extensions lists the catalog'
    # the search field: the section's only text field
    $search = @([Native.Win]::Children((Section), 'Edit'))[0]
    if ($search) { SetText $search 'search' }
    Check ([bool](WaitFor { -not (HasText 'QRESYNC') } 5)) 'the search narrows the list'
    $searchres = ButtonNamed (Section) 'SEARCHRES'
    if (-not $searchres) { Check $false 'SEARCHRES has a switch'; return }
    ClickWindow $searchres
    Check ([bool](WaitFor { HasText 'Needed by SEARCHRES.' } 10)) 'SEARCHRES loads ESEARCH'
    Check (BarShown) 'a changed extension shows the restart bar'
    MouseAway
    [void](Shot 'win-light-extensions-changed')
    ClickWindow ([Native.Win]::GetDlgItem((Section), $IDC_DISCARD))
    Check ([bool](WaitFor { -not (BarShown) -and -not (HasText 'Needed by SEARCHRES.') } 10)) 'Discard drops the change'
    if ($search) { SetText $search '' }
}

# Accounts: the table of 1,001 accounts (seeded through Add several, the sidecar's addAccounts), its search, sorting,
# selection and Remove; in the light pass also Add with a refused name, an account added at once (no restart), and the
# Overview's Show accounts link. The pictures of both passes: the More menu, Add several, the filtered, sorted and
# selected table, the remove confirmation
$IDC_ACC_LIST = 600; $IDC_ACC_SEARCH = 601; $IDC_ACC_COUNT = 602; $IDC_ACC_ADD = 603; $IDC_ACC_REMOVE = 604; $IDC_ACC_MORE = 605
function EditorWindow { WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopEditor', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } } 10 }
# the open popup menu's items (MN_GETHMENU on its window)
function PopupItems {
    $menuWindow = @([Native.Win]::Children([IntPtr]::Zero, '#32768') | Where-Object { [Native.Win]::IsWindowVisible($_) })[0]
    if (-not $menuWindow) { return @() }
    @(MenuItems ([Native.Win]::SendMessage($menuWindow, 0x01E1, [IntPtr]::Zero, [IntPtr]::Zero)) | Where-Object { $_.Text })
}
# the numbers in a count's words ("1 002 accounts", "10 of 1,002 accounts": the user's settings group the digits)
function CountsOf([string]$text) { @([regex]::Matches(($text -replace '(?<=\d)[\s,.\u00A0\u202F''](?=\d{3})', ''), '\d+') | ForEach-Object { [int]$_.Value }) }
# a client logged in to an account, kept open (its stream for reading what the server sends)
function LoginClient([string]$user, [string]$password = 'testpass') {
    $client = New-Object System.Net.Sockets.TcpClient '127.0.0.1', $script:imap
    $client.ReceiveTimeout = 5000
    $stream = $client.GetStream()
    $line = [System.Text.Encoding]::ASCII.GetBytes("a LOGIN $user $password`r`n")
    $stream.Write($line, 0, $line.Length)
    $reader = New-Object System.IO.StreamReader $stream
    while (($answer = $reader.ReadLine()) -and -not $answer.StartsWith('a ')) { }
    [pscustomobject]@{ Client = $client; Reader = $reader; Answer = $answer }
}
function AccountsSteps([string]$appearance = 'light') {
    Say "-- Accounts ($appearance)"
    [void](ClickRow 'Accounts')
    if (-not (WaitFor { (SectionTitle) -eq 'Accounts' } 2)) { [void](ClickRow 'Accounts') }
    [void](WaitFor { (SectionTitle) -eq 'Accounts' } 5)
    $section = Section
    $list = [Native.Win]::GetDlgItem($section, $IDC_ACC_LIST)
    $count = [Native.Win]::GetDlgItem($section, $IDC_ACC_COUNT)
    Check ([bool](WaitFor { (TextOf $count) -eq $uiWords.accounts_count_one } 10)) "Accounts counts one account ($(TextOf $count))"
    Check (([Native.Win]::GetWindowLong($list, -16) -band 0x1000) -ne 0) 'the table is an owner-data list view: it makes no window or row of its own for an account'
    Check (-not [Native.Win]::IsWindowEnabled([Native.Win]::GetDlgItem($section, $IDC_ACC_REMOVE))) 'Remove is off while nothing is selected'

    if ($appearance -eq 'light') {
        ClickWindow ([Native.Win]::GetDlgItem($section, $IDC_ACC_ADD))
        $editor = EditorWindow
        if (-not $editor) { Check $false 'Add opens a form'; return }
        $fields = @([Native.Win]::Children($editor, 'Edit'))
        SetText $fields[0] 'testuser'
        SetText $fields[1] 'secret'
        $ok = [Native.Win]::GetDlgItem($editor, 1)
        Check ((TextOf $ok) -eq $uiWords.add_item) "the form's primary button says Add ($(TextOf $ok))"
        $taken = $uiWords.account_exists.Replace('{name}', 'testuser')
        Check ([bool](WaitFor { (TextOf ([Native.Win]::GetDlgItem($editor, 50))) -eq $taken } 5)) 'a name that is taken shows why as it is typed'
        Check (-not [Native.Win]::IsWindowEnabled($ok)) 'Add stays off while the name is taken'
        [void](Shot 'win-light-accounts-sheet' -Keep)
        SetText $fields[0] 'alice@example.com'
        Check ([bool](WaitFor { [Native.Win]::IsWindowEnabled($ok) } 5)) 'Add turns on for a free name'
        [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, $ok)
        Check ([bool](WaitFor { -not [Native.Win]::IsWindowVisible($editor) } 5)) 'OK adds the account'
        Check ([bool](WaitFor { (TextOf $count) -eq ($uiWords.accounts_count.Replace('{n}', '2')) } 10)) "the table counts it ($(TextOf $count))"
        $alice = LoginClient 'alice@example.com' 'secret'
        Check ($alice.Answer -match '^a OK') "the new account logs in at once, without a restart ($($alice.Answer))"
        $alice.Client.Dispose()
        Check (-not (BarShown)) 'an account change shows no restart bar'
        # Overview: no Account group, the Login rows link to the accounts
        GoToSection 'Overview'
        Check ([bool](WaitFor { HasText 'A test account' } 10)) 'the Overview says A test account for the IMAP login'
        Check (@([Native.Win]::Children((Section), 'ComboBox') | Where-Object { (ComboItems $_) -contains 'alice@example.com' }).Count -eq 0) 'the Overview has no account picker'
        Check (-not (HasText 'testpass')) 'the Overview shows no password'
        $show = ButtonNamed (Section) $uiWords.show_accounts
        Check ([bool]$show) 'the IMAP login row has Show accounts'
        if ($show) {
            ClickWindow $show
            Check ([bool](WaitFor { (SectionTitle) -eq 'Accounts' } 5)) "Show accounts opens Accounts ($(SectionTitle))"
        } else {
            GoToSection 'Accounts'
        }
        [void](WaitFor { (SectionTitle) -eq 'Accounts' } 5)
        $section = Section
        $list = [Native.Win]::GetDlgItem($section, $IDC_ACC_LIST)
        $count = [Native.Win]::GetDlgItem($section, $IDC_ACC_COUNT)
    }
    $start = @(CountsOf (TextOf $count))[0]

    # More: its menu, then Add several from it with 1,000 padded names
    ClickWindow ([Native.Win]::GetDlgItem($section, $IDC_ACC_MORE))
    [void](WaitFor { MenuShown } 5)
    $items = @(PopupItems | ForEach-Object { $_.Text })
    $more = @('add_accounts', 'import_users', 'export_users', 'copy_credentials', 'make_default' | ForEach-Object { $id = $_; @($ui.commands.windows | Where-Object { $_.id -eq $id })[0].label })
    Check (($items -join '|') -eq ($more -join '|')) "More has the commands of the accounts ($($items -join ', '))"
    [void](Shot "win-$appearance-accounts-menu" -Keep)
    [Native.Win]::Press(0x41, 0)
    $editor = EditorWindow
    if (-not $editor) { Check $false 'Add several opens its form'; return }
    $fields = @([Native.Win]::Children($editor, 'Edit'))
    Check ($fields.Count -eq 4 -and (TextOf $fields[0]) -eq $uiWords.add_several_pattern_default) "Add several has the pattern, the count, the first number and the password ($(TextOf $fields[0]))"
    SetText $fields[1] '1000'
    $pad = ButtonNamed $editor $uiWords.add_several_pad
    if ($pad) { ClickWindow $pad }
    $preview = [Native.Win]::GetDlgItem($editor, 51)
    # "1,000 accounts: user0001@example.com to user1000@example.com" (the count grouped as the user's settings say)
    $names = $uiWords.add_several_preview.Replace('{count} accounts', '').Replace('{first}', 'user0001@example.com').Replace('{last}', 'user1000@example.com')
    Check ([bool](WaitFor { $words = TextOf $preview; $words.EndsWith($names) -and @(CountsOf $words.Substring(0, $words.Length - $names.Length))[0] -eq 1000 } 5)) "the form shows how many, the first and the last name ($(TextOf $preview))"
    [void](Shot "win-$appearance-accounts-add-several" -Keep)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, [Native.Win]::GetDlgItem($editor, 1))
    $total = $start + 1000
    Check ([bool](WaitFor { (@(CountsOf (TextOf $count)) -join ',') -eq "$total" } 30)) "Add several adds 1,000 accounts at once ($(TextOf $count) after $($watch.ElapsedMilliseconds) ms)"
    $windows = @([Native.Win]::Children($section, '')).Count
    Check ($windows -lt 30) "the section has $windows windows with $total accounts (a table of only the visible rows)"

    # the search: every keystroke filters at once
    $search = [Native.Win]::GetDlgItem($section, $IDC_ACC_SEARCH)
    # what the addition set off (the list asked again, the counters) done first: the keystrokes are timed alone
    Settle
    $slowest = 0
    $times = @()
    foreach ($typed in 'u', 'us', 'use', 'user', 'user0', 'user07') {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        SetText $search $typed
        $shown = TextOf $count
        $slowest = [Math]::Max($slowest, $watch.ElapsedMilliseconds)
        $times += $watch.ElapsedMilliseconds
    }
    # user0700 to user0799
    Check ((@(CountsOf $shown) -join ',') -eq "100,$total") "user07 leaves 100 accounts ($shown)"
    Check ($slowest -lt 100) "a keystroke in the search updates the table in under 100 ms (the slowest $slowest ms of $($times -join ', '))"
    MouseAway
    [void](Shot "win-$appearance-accounts-filtered")
    # the search's clear button empties it
    $clear = @([Native.Win]::Children($search, 'Button'))[0]
    Check ($clear -and [Native.Win]::IsWindowVisible($clear)) 'the search shows its clear button while it has words'
    if ($clear) {
        ClickWindow $clear
        Check ([bool](WaitFor { (TextOf $search) -eq '' -and @(CountsOf (TextOf $count)).Count -eq 1 } 5)) "the clear button empties the search ($(TextOf $count))"
    }
    SetText $search 'nobody-has-this-name'
    Check (@(CountsOf (TextOf $count))[0] -eq 0) "a search without matches counts 0 ($(TextOf $count))"
    SetText $search ''

    # sessions of two accounts, the table sorted by them (a click on the Sessions header, the most first)
    $clients = @((LoginClient 'user0500@example.com'), (LoginClient 'user0500@example.com'), (LoginClient 'user0042@example.com'))
    Check (@($clients | Where-Object { $_.Answer -match '^a OK' }).Count -eq 3) 'three clients log in to the new accounts'
    $header = @([Native.Win]::Children($list, 'SysHeader32'))[0]
    $headerRect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($header, [ref]$headerRect)
    $client = New-Object Native.Win+RECT
    [void][Native.Win]::GetClientRect($list, [ref]$client)
    $corner = New-Object Native.Win+POINT
    [void][Native.Win]::ClientToScreen($list, [ref]$corner)
    [Native.Win]::Click($corner.X + $client.Right - [int](40 * $Dpi / 96), [int](($headerRect.Top + $headerRect.Bottom) / 2))
    $top = WaitFor { $rows = @([Native.Win]::AccessibleFirst($list, 2)); if ($rows.Count -eq 2 -and $rows[0].StartsWith('user0500@example.com') -and $rows[1].StartsWith('user0042@example.com')) { $rows } } 10
    Check ([bool]$top) "the Sessions header sorts by sessions, the most first ($(@([Native.Win]::AccessibleFirst($list, 2)) -join ' | '))"
    MouseAway
    [void](Shot "win-$appearance-accounts-sorted")

    # two rows selected (the first, then Shift+Down): Remove asks, as their sessions go with them
    [Native.Win]::Click($corner.X + [int](120 * $Dpi / 96), $headerRect.Bottom + [int](12 * $Dpi / 96))
    [Native.Win]::Press(0x24, 0)
    [Native.Win]::Press(0x28, 0x10)
    $remove = [Native.Win]::GetDlgItem($section, $IDC_ACC_REMOVE)
    Check ([bool](WaitFor { [Native.Win]::IsWindowEnabled($remove) } 5)) 'Remove turns on with a selection'
    $picked = @([Native.Win]::AccessibleSelection($list))
    Check ($picked.Count -eq 2) "Shift+Down selects two rows ($($picked -join ', '))"
    MouseAway
    [void](Shot "win-$appearance-accounts-multi")
    ClickWindow $remove
    # the app's own dialog, its heading the question (accountSessions' title)
    $question = EditorWindow
    $asked = if ($question) { TextOf ([Native.Win]::GetDlgItem($question, 52)) } else { '' }
    Check ($asked -eq 'Remove 2 accounts?') "Remove asks first when connected sessions go with the accounts ($asked)"
    if ($question) {
        [void](Shot "win-$appearance-accounts-remove" -Keep)
        if ($appearance -eq 'light') {
            # Enter is Cancel: removing is for good
            [Native.Win]::Press(0x0D, 0)
            Check ([bool](WaitFor { -not [Native.Win]::IsWindowVisible($question) } 5) -and (@(CountsOf (TextOf $count)) -join ',') -eq "$total") 'Enter cancels the removal'
            ClickWindow $remove
            $question = EditorWindow
            if ($question) { ClickWindow ([Native.Win]::GetDlgItem($question, 1)) }
            Check ([bool](WaitFor { (@(CountsOf (TextOf $count)) -join ',') -eq "$($total - 2)" } 10)) "Remove removes the two accounts ($(TextOf $count))"
            $bye = try { $clients[0].Reader.ReadLine() } catch { '' }
            Check ($bye -match '^\* BYE') "their sessions get BYE ($bye)"
        } else {
            [Native.Win]::Press(0x1B, 0)
            [void](WaitFor { -not [Native.Win]::IsWindowVisible($question) } 5)
        }
    }
    foreach ($c in $clients) { $c.Client.Dispose() }

    if ($appearance -eq 'light') {
        # More > Make default and Copy credentials act on the selected row; testuser is the default again after it
        $chooseOne = {
            param($name)
            SetText $search $name
            $row = { [Native.Win]::Click($corner.X + [int](120 * $Dpi / 96), $headerRect.Bottom + [int](12 * $Dpi / 96)) }
            & $row
            # a click the remote desktop drops now and then: clicked once more
            if (-not (WaitFor { @([Native.Win]::AccessibleSelection($list)).Count -eq 1 } 2)) { & $row }
            Check ([bool](WaitFor { @([Native.Win]::AccessibleSelection($list)).Count -eq 1 } 5)) "a click selects $name ($(@([Native.Win]::AccessibleSelection($list)) -join ', '))"
        }
        $fromMore = {
            param($key)
            ClickWindow ([Native.Win]::GetDlgItem($section, $IDC_ACC_MORE))
            [void](WaitFor { MenuShown } 5)
            [Native.Win]::Press($key, 0)
            [void](WaitFor { -not (MenuShown) } 5)
        }
        & $chooseOne 'user0001@'
        & $fromMore 0x4D
        Check ([bool](WaitFor { @([Native.Win]::AccessibleFirst($list, 1))[0] -like "user0001@example.com, $($uiWords.default_badge)*" } 5)) "Make default moves the Default tag ($(@([Native.Win]::AccessibleFirst($list, 1))[0]))"
        & $fromMore 0x43
        Check ([bool](WaitFor { (Get-Clipboard -Raw) -match '^user0001@example\.com:testpass\s*$' } 5)) "Copy credentials copies user:password of the selection ($(Get-Clipboard -Raw))"
        & $chooseOne 'testuser'
        & $fromMore 0x4D
        Check ([bool](WaitFor { @([Native.Win]::AccessibleFirst($list, 1))[0] -like "testuser, $($uiWords.default_badge)*" } 5)) 'testuser is the default again'
        SetText $search ''
    }
}

# Messages' account picker: a search over the accounts; picks user0070, then testuser again
function AccountPickerSteps([string]$appearance = 'light') {
    Say "-- the account picker ($appearance)"
    [void](ClickRow 'Messages')
    if (-not (WaitFor { (SectionTitle) -eq 'Messages' } 2)) { [void](ClickRow 'Messages') }
    [void](WaitFor { (SectionTitle) -eq 'Messages' } 5)
    # where the folders fold into a flyout, its picker opens it first (the account box lies on it)
    $folded = [Native.Win]::GetDlgItem((Section), 466)
    if ($folded -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($folded)) {
        ClickWindow $folded
        Start-Sleep -Milliseconds 500
    }
    $boxes = { @([Native.Win]::Children((Section), 'ComboBox')) + @([Native.Win]::Children([Native.Win]::FindWindow('ImapKitDesktopFolders', [NullString]::Value), 'ComboBox')) | Where-Object { $_ -ne [IntPtr]::Zero -and [Native.Win]::GetDlgCtrlID($_) -eq 460 } }
    $box = WaitFor { @(& $boxes | Where-Object { [Native.Win]::IsWindowVisible($_) -and (TextOf $_) -eq 'testuser' })[0] } 10
    if (-not $box) { Check $false 'Messages shows the account testuser'; return }
    $openPicker = {
        if (-not [Native.Win]::IsWindowVisible($box) -and [Native.Win]::IsWindowVisible($folded)) {
            ClickWindow $folded
            [void](WaitFor { [Native.Win]::IsWindowVisible($box) } 5)
        }
        ClickWindow $box
        WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopAccountPicker', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } } 5
    }
    $picker = & $openPicker
    Check ([bool]$picker) 'a click on the account opens the account picker'
    if (-not $picker) { return }
    $field = @([Native.Win]::Children($picker, 'Edit'))[0]
    $rows = @([Native.Win]::Children($picker, 'ListBox'))[0]
    Check ([int][Native.Win]::SendMessage($rows, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) -gt 990) 'the picker lists every account'
    SetText $field 'user07'
    Check ([bool](WaitFor { [int][Native.Win]::SendMessage($rows, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) -eq 100 } 5)) 'user07 leaves 100 accounts in the picker (user0700 to user0799)'
    [void](Shot "win-$appearance-messages-accounts" -Keep)
    [Native.Win]::Press(0x0D, 0)
    Check ([bool](WaitFor { (TextOf $box) -eq 'user0700@example.com' } 5)) "Enter picks the first account ($(TextOf $box))"
    # its Inbox: the title of the list, or the folded folders' picker
    $where = { (TextOf ([Native.Win]::GetDlgItem((Section), 465))) + ' ' + (TextOf ([Native.Win]::GetDlgItem((Section), 466))) }
    Check ([bool](WaitFor { (& $where) -match 'Inbox' } 10)) "its Inbox shows ($(& $where))"
    $picker = & $openPicker
    if ($picker) {
        SetText @([Native.Win]::Children($picker, 'Edit'))[0] 'testuser'
        [Native.Win]::Press(0x0D, 0)
    }
    Check ([bool](WaitFor { (TextOf $box) -eq 'testuser' } 5)) "the picker goes back to testuser ($(TextOf $box))"
}

# The item forms of SMTP (Reject a recipient) and OAuth (Add client): the default button says Add, is off while the
# required field is empty and on once it is filled (the dark pass: OAuth only)
function ItemSheetsSteps([string]$appearance = 'light') {
    Say "-- the item forms ($appearance)"
    $forms = @(@{ Section = 'SMTP'; Shot = 'smtp-reject-sheet'; Value = 'nobody@example.com' }, @{ Section = 'OAuth'; Shot = 'oauth-client-sheet'; Value = 'my-app' })
    foreach ($form in $forms) {
        if ($appearance -eq 'dark' -and $form.Section -ne 'OAuth') { continue }
        # (no waiting for the section's data: the form is opened as soon as its button is there)
        GoToSection $form.Section
        $add = WaitFor { ButtonNamed (Section) $uiWords.add } 10
        if (-not $add) { Check $false "$($form.Section) has Add"; continue }
        # (the Clients group lies below the window at 150 percent: scrolled to, WM_VSCROLL SB_BOTTOM, as a user does)
        [void][Native.Win]::SendMessage((Section), 0x0115, [IntPtr]7, [IntPtr]::Zero)
        ClickWindow $add
        $editor = EditorWindow
        if (-not $editor) { Check $false "Add opens the $($form.Section) form"; continue }
        $ok = [Native.Win]::GetDlgItem($editor, 1)
        $first = @([Native.Win]::Children($editor, 'Edit'))[0]
        if ($form.Section -eq 'OAuth') {
            # opened right after the section showed, before the OAuth answer could be there: Sign-in has its value
            $signIn = @([Native.Win]::Children($editor, 'ComboBox'))[0]
            Check ($signIn -and (TextOf $signIn) -ne '' -and (ComboItems $signIn).Count -gt 1) "Add client's Sign-in has its choices at once ($(if ($signIn) { TextOf $signIn }))"
        }
        # the required field empty (Reject a recipient's address starts empty, as the client ID)
        SetText $first ''
        Check ((TextOf $ok) -eq $uiWords.add_item) "the $($form.Section) form's default button says $($uiWords.add_item) ($(TextOf $ok))"
        Check ([bool](WaitFor { -not [Native.Win]::IsWindowEnabled($ok) } 5)) "it is off while the required field is empty"
        SetText $first $form.Value
        Check ([bool](WaitFor { [Native.Win]::IsWindowEnabled($ok) } 5)) "it turns on once the field is filled"
        SetText $first ''
        [void](WaitFor { -not [Native.Win]::IsWindowEnabled($ok) } 5)
        [void](Shot "win-$appearance-$($form.Shot)" -Keep)
        [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]2, [Native.Win]::GetDlgItem($editor, 2))
        [void](WaitFor { -not [Native.Win]::IsWindowVisible($editor) } 5)
    }
}

# the steps of the accounts at scale together (-Only accountsall), to work on them
function AccountsAllSteps { AccountsSteps; AccountPickerSteps; RestartBarSteps }

# The restart bar takes its own room on every section: no control of the content lies over it (by the frames)
function RestartBarSteps([string]$appearance = 'light') {
    Say "-- the restart bar on every section ($appearance)"
    GoToSection 'Overview'
    [void](WaitFor { (SectionTitle) -eq 'Overview' } 5)
    $field = WaitFor { FieldNamed 'IMAP port' } 10
    if (-not $field) { Check $false 'Overview has the IMAP port field'; return }
    SetText $field "$((FreePorts 1)[0])"
    Check ([bool](WaitFor { BarShown } 5)) 'a changed port shows the restart bar'
    foreach ($section in $sections) {
        [void](ClickRow $section.Title)
        if (-not (WaitFor { (SectionTitle) -eq $section.Title } 2)) { [void](ClickRow $section.Title) }
        [void](WaitFor { (SectionTitle) -eq $section.Title } 5)
        Settle
        $view = Section
        $own = @($IDC_RESTART, $IDC_DISCARD, $IDC_BAR_TEXT)
        $viewRect = New-Object Native.Win+RECT
        [void][Native.Win]::GetWindowRect($view, [ref]$viewRect)
        # the bar under the title: 52 high around its buttons (host-win/src/section.cpp); the title above it, the
        # content under it, nothing over it
        $restartRect = New-Object Native.Win+RECT
        [void][Native.Win]::GetWindowRect([Native.Win]::GetDlgItem($view, $IDC_RESTART), [ref]$restartRect)
        $middle = [int](($restartRect.Top + $restartRect.Bottom) / 2)
        $barTop = $middle - [int](26 * $Dpi / 96); $barBottom = $middle + [int](26 * $Dpi / 96)
        $titleRect = New-Object Native.Win+RECT
        [void][Native.Win]::GetWindowRect([Native.Win]::GetDlgItem($view, $IDC_TITLE), [ref]$titleRect)
        $over = @([Native.Win]::Children($view, '') | Where-Object {
                $id = [Native.Win]::GetDlgCtrlID($_)
                $rect = New-Object Native.Win+RECT
                [void][Native.Win]::GetWindowRect($_, [ref]$rect)
                [Native.Win]::IsWindowVisible($_) -and $own -notcontains $id -and $rect.Bottom -gt $barTop -and $rect.Top -lt $barBottom -and $rect.Bottom -gt $rect.Top
            } | ForEach-Object { "$([Native.Win]::ClassOf($_)) $([Native.Win]::GetDlgCtrlID($_))" })
        Check (BarShown -and $over.Count -eq 0 -and $titleRect.Bottom -le $barTop) "$($section.Title): the restart bar takes its own room under the title ($($over -join ', '))"
        if ($section.Id -eq 'messages') {
            MouseAway
            [void](Shot "win-$appearance-messages-restart")
        }
    }
    ClickWindow ([Native.Win]::GetDlgItem((Section), $IDC_DISCARD))
    # a click the remote desktop drops now and then: clicked once more
    if (-not (WaitFor { -not (BarShown) } 3)) { ClickWindow ([Native.Win]::GetDlgItem((Section), $IDC_DISCARD)) }
    $dropped = [bool](WaitFor { -not (BarShown) } 5)
    if (-not $dropped) { [void](Shot "win-$appearance-discard-failed") }
    Check $dropped 'Discard drops the change'
}

# Connections: a client logs in and out, its session and its lines show
function ConnectionsSteps {
    Say '-- Connections'
    GoToSection 'Connections'
    $client = New-Object System.Net.Sockets.TcpClient '127.0.0.1', $script:imap
    try {
        $stream = $client.GetStream()
        $send = { param($text) $bytes = [System.Text.Encoding]::ASCII.GetBytes($text); $stream.Write($bytes, 0, $bytes.Length) }
        & $send "a LOGIN testuser testpass`r`nb SELECT INBOX`r`n"
        $list = [Native.Win]::GetDlgItem((Section), $IDC_SESSIONS)
        Check ([bool](WaitFor { @([Native.Win]::AccessibleItems($list)) | Where-Object { $_.Contains('testuser') } } 10)) 'the session shows with its user'
        Check ([bool](WaitFor { (TextOf ([Native.Win]::GetDlgItem((Section), $IDC_LOG))).Contains('C: a LOGIN testuser testpass') } 10)) 'the log shows the client''s LOGIN'
        # the newest session is the first row: a click selects it
        $rect = New-Object Native.Win+RECT
        [void][Native.Win]::GetWindowRect($list, [ref]$rect)
        $header = @([Native.Win]::Children($list, 'SysHeader32'))[0]
        $headerRect = New-Object Native.Win+RECT
        [void][Native.Win]::GetWindowRect($header, [ref]$headerRect)
        [Native.Win]::Click($rect.Left + 60, $headerRect.Bottom + 10)
        MouseAway
        [void](Shot 'win-light-connections-session')
        & $send "c LOGOUT`r`n"
        # the server ends its side after the BYE, the client closes its own as a client does
        [void](WaitFor { (TextOf ([Native.Win]::GetDlgItem((Section), $IDC_LOG))).Contains('c OK') } 5)
        $client.Close()
        Check ([bool](WaitFor { @([Native.Win]::AccessibleItems($list)) | Where-Object { $_.Contains('Closed') } } 10)) "the session closes ($(@([Native.Win]::AccessibleItems($list)) -join '; '))"
    } finally {
        $client.Dispose()
    }
}

# Client: the IMAP server's preset, Connect, the greeting, a command and its answer, STARTTLS, Disconnect
function ClientSteps {
    Say '-- Client'
    GoToSection 'Client'
    $item = { param($id) [Native.Win]::GetDlgItem((Section), $id) }
    $session = { TextOf (& $item 442) }
    $state = { TextOf (& $item 443) }
    Check ([bool](WaitFor { (TextOf (& $item 447)) -eq "$script:imap" } 10)) "the IMAP preset fills host and port ($(TextOf (& $item 447)))"
    ClickWindow (& $item 444)
    Check ([bool](WaitFor { (& $session).Contains('S: * OK') } 10)) 'the server greets the client'
    $command = & $item 441
    SetText $command 'a CAPABILITY'
    ClickWindow (& $item 445)
    Check ([bool](WaitFor { (& $session).Contains('C: a CAPABILITY') -and (& $session).Contains('S: a OK') } 10)) 'the command and its answer show'
    # Enter sends too
    SetText $command 'b STARTTLS'
    [void][Native.Win]::SetForegroundWindow($script:main)
    ClickWindow $command
    [Native.Win]::Press(0x0D, 0)
    Check ([bool](WaitFor { (& $state).EndsWith('with TLS') } 10)) "STARTTLS upgrades the connection ($(& $state))"
    MouseAway
    [void](Shot 'win-light-client-session')
    ClickWindow (& $item 444)
    Check ([bool](WaitFor { (& $state) -eq 'Not connected' } 10)) 'Disconnect closes it'
}

# mail for the SMTP server: as incoming mail, or as a client sends it after a login over STARTTLS (the Outbox)
function Deliver([string]$subject, [string]$html, [switch]$Login, [string[]]$Bcc = @()) {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    $client = New-Object System.Net.Mail.SmtpClient '127.0.0.1', $smtp
    if ($Login) {
        $client.EnableSsl = $true
        $client.Credentials = New-Object System.Net.NetworkCredential 'testuser', 'testpass'
    }
    $mail = New-Object System.Net.Mail.MailMessage 'Picture Sender <sender@example.com>', 'Test User <testuser@example.com>', $subject, $html
    $mail.IsBodyHtml = $true
    foreach ($address in $Bcc) { $mail.Bcc.Add($address) }
    try { $client.Send($mail) } finally { $mail.Dispose(); $client.Dispose() }
}

# Messages: the welcome message, remote pictures, a flag, Delete to the Trash, the Outbox's envelope, the source, a new
# folder and a new message
# a View menu command by its words (in a submenu when $submenu is given), as a click on it does
function ViewCommand([string]$words, [string]$submenu = '') {
    $menu = [Native.Win]::GetSubMenu([Native.Win]::GetMenu($script:main), 1)
    if ($submenu) {
        $menu = [Native.Win]::GetSubMenu($menu, [array]::IndexOf(@(MenuItems $menu | ForEach-Object { $_.Text }), $submenu))
    }
    $id = [Native.Win]::GetMenuItemID($menu, [array]::IndexOf(@(MenuItems $menu | ForEach-Object { $_.Text }), $words))
    [void][Native.Win]::PostMessage($script:main, $WM_COMMAND, [IntPtr][int]$id, [IntPtr]::Zero)
}
# the screen's work area (96 DPI pixels): a CI runner's screen is often 1024 by 768
function ScreenRoom {
    if ($Screen) {
        $size = $Screen -split 'x'
        return [pscustomobject]@{ Width = [int]$size[0]; Height = [int]$size[1] }
    }
    Add-Type -AssemblyName System.Windows.Forms
    $area = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    [pscustomobject]@{ Width = [int]($area.Width * 96 / $Dpi); Height = [int]($area.Height * 96 / $Dpi) }
}
# the window at a size (96 DPI pixels), no larger than the screen has room for
function WindowSize([int]$width, [int]$height, [int]$x = 20, [int]$y = 20) {
    $room = ScreenRoom
    $width = [Math]::Min($width, $room.Width - 30)
    $height = [Math]::Min($height, $room.Height - 30)
    [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), $x, $y, ($width * $Dpi / 96), ($height * $Dpi / 96), 0x0040)
}

# the helpers of the Messages steps, dot-sourced into each: a control by its id, the rows of a list box, a click on a row, a
# folder, a message opened
$script:MessageHelpers = {
    # a control of the section, or of the folders' flyout (a window of its own while it shows)
    $item = { param($id)
        $found = [Native.Win]::ItemOf((Section), $id)
        if ($found -eq [IntPtr]::Zero) { $found = [Native.Win]::ItemOf([Native.Win]::FindWindow('ImapKitDesktopFolders', [NullString]::Value), $id) }
        $found
    }
    $rowsOf = { param($id) $box = & $item $id; $count = [int][Native.Win]::SendMessage($box, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero); if ($count -le 0) { return @() }; @(0..($count - 1) | ForEach-Object { ListText $box $_ }) }
    $rowOf = { param($id, $words) $all = @(& $rowsOf $id); for ($i = 0; $i -lt $all.Count; $i++) { if ($all[$i].StartsWith($words)) { return $i } }; return -1 }
    $clickRow = { param($id, $words)
        $box = & $item $id
        $index = & $rowOf $id $words
        if ($index -lt 0) { return $false }
        # a row out of view is scrolled to first (LB_GETTOPINDEX, LB_SETTOPINDEX)
        $top = [int][Native.Win]::SendMessage($box, 0x018E, [IntPtr]::Zero, [IntPtr]::Zero)
        $client = New-Object Native.Win+RECT
        [void][Native.Win]::GetClientRect($box, [ref]$client)
        $probe = New-Object Native.Win+RECT
        [void][Native.Win]::SendMessage($box, $LB_GETITEMRECT, [IntPtr]$index, [ref]$probe)
        if ($index -lt $top -or $probe.Bottom -gt $client.Bottom) {
            [void][Native.Win]::SendMessage($box, 0x0197, [IntPtr]$index, [IntPtr]::Zero)
            Start-Sleep -Milliseconds 150
        }
        $rect = New-Object Native.Win+RECT
        [void][Native.Win]::SendMessage($box, $LB_GETITEMRECT, [IntPtr]$index, [ref]$rect)
        $point = New-Object Native.Win+POINT
        $point.X = [int](($rect.Left + $rect.Right) / 2); $point.Y = [int](($rect.Top + $rect.Bottom) / 2)
        [void][Native.Win]::ClientToScreen($box, [ref]$point)
        [Native.Win]::Click($point.X, $point.Y)
        return $true
    }
    # a folder: from the folder pane, or through the picker's flyout when the folders are folded
    $folder = { param($name)
        if ([Native.Win]::IsWindowVisible((& $item 466))) {
            ClickWindow (& $item 466)
            [void](WaitFor { [Native.Win]::IsWindowVisible((& $item 461)) } 5)
        }
        & $clickRow 461 $name
    }
    $open = { param($subject)
        if (-not (& $clickRow 462 $subject)) { Check $false "the list has $subject"; return }
        # a click the remote desktop drops now and then: clicked once more
        if (-not (WaitFor { (TextOf (& $item 481)) -eq $subject } 3)) { [void](& $clickRow 462 $subject) }
        Check ([bool](WaitFor { (TextOf (& $item 481)) -eq $subject } 10)) "$subject opens ($(TextOf (& $item 481)))"
    }
}

function MessagesSteps {
    Say '-- Messages'
    # wide: the folders, the list and the reading pane side by side
    # as wide as the screen allows, at most 1440 by 900: the steps pick folders through the picker where they fold
    $room = ScreenRoom
    $wide = $room.Width -ge 1460 -and $room.Height -ge 920
    WindowSize ([Math]::Min(1440, $room.Width - 20)) ([Math]::Min(900, $room.Height - 20))
    GoToSection 'Messages'
    . $script:MessageHelpers
    $welcome = 'Welcome to ImapKit Desktop'
    Check ([bool](WaitFor { (& $rowOf 462 $welcome) -ge 0 } 15)) 'the Inbox shows the welcome message'
    Check (@(& $rowsOf 461).Count -ge 7) "the folder list has the mailboxes and the Outbox ($(@(& $rowsOf 461) -join ', '))"
    $loads = PreviewLoads
    & $open $welcome
    Check ([bool](WaitFor { -not @(& $rowsOf 462)[(& $rowOf 462 $welcome)].Contains('unread') } 5)) 'opening the message marks it read'
    Check (-not [Native.Win]::IsWindowVisible((& $item 484))) 'a message without remote pictures has no bar'
    MouseAway
    WaitPreview $loads
    [void](Shot 'win-light-messages-reading')

    $remote = 'Remote pictures'
    Deliver $remote '<p>A picture from the internet:</p><p><img src="https://example.com/x.png" alt="x" width="64" height="64"></p>'
    Check ([bool](WaitFor { (& $rowOf 462 $remote) -ge 0 } 10)) 'mail from SMTP shows in the list'
    $loads = PreviewLoads
    & $open $remote
    Check ([bool](WaitFor { [Native.Win]::IsWindowVisible((& $item 484)) } 5)) 'the bar says pictures from the internet are blocked'
    MouseAway
    WaitPreview $loads
    [void](Shot 'win-light-messages-remote')
    ClickWindow (& $item 485)
    Check ([bool](WaitFor { -not [Native.Win]::IsWindowVisible((& $item 484)) } 5)) 'Show pictures loads the message again without the bar'

    & $open $welcome
    ClickWindow (& $item 474)
    Check ([bool](WaitFor { @(& $rowsOf 462)[(& $rowOf 462 $welcome)].Contains('flagged') } 5)) 'Flag flags the message'

    & $open $remote
    ClickWindow (& $item 472)
    Check ([bool](WaitFor { (& $rowOf 462 $remote) -lt 0 } 5)) 'Delete takes the message out of the Inbox'
    [void](& $folder 'Trash')
    Check ([bool](WaitFor { (& $rowOf 462 $remote) -ge 0 } 5)) 'the deleted message is in the Trash'

    # a client logs in and sends: the Outbox keeps it with its SMTP envelope, the Bcc recipient only there
    $sent = 'Sent by a client'
    Deliver $sent '<p>Hello from the client under test.</p>' -Login -Bcc 'hidden@example.com'
    Check ([bool](WaitFor { @(& $rowsOf 461) | Where-Object { $_.StartsWith('Outbox, 1 unread') } } 10)) 'the Outbox counts the sent message'
    [void](& $folder 'Outbox')
    # the folder's name: the list's title, or the picker's words when the folders are folded
    Check ([bool](WaitFor { (TextOf (& $item 465)).StartsWith('Outbox') -or (TextOf (& $item 466)).EndsWith('Outbox') } 5)) "a click opens the Outbox ($(TextOf (& $item 466)))"
    Check ([bool](WaitFor { (& $rowOf 462 $sent) -ge 0 } 10)) 'the Outbox shows the sent message'
    $loads = PreviewLoads
    & $open $sent
    $details = TextOf (& $item 482)
    Check ($details.Contains('RCPT TO: testuser@example.com, hidden@example.com')) "the header shows the SMTP envelope with the Bcc ($details)"
    Check ($details.Contains('Logged in as: testuser')) 'the header shows who logged in'
    Check ([bool](WaitFor { @(& $rowsOf 461) | Where-Object { $_ -eq 'Outbox' } } 5)) "opening the message drops the Outbox's unread count ($((@(& $rowsOf 461) | Where-Object { $_.StartsWith('Outbox') }) -join ''))"
    MouseAway
    WaitPreview $loads
    [void](Shot 'win-light-messages-outbox')
    # Structure in the reading pane: the editor's Outline, the header fields, Wire
    $visible = { param($id) [Native.Win]::IsWindowVisible((& $item $id)) }
    ClickWindow (& $item 458)
    Check ([bool](WaitFor { (& $visible 909) -and (@(& $rowsOf 909) | Where-Object { $_.Contains('text/html') }) } 10)) "Show structure lists the parts with text/html ($(@(& $rowsOf 909) -join '; '))"
    Check (-not (& $visible 480)) 'the header of the message hides while the structure shows'
    MouseAway
    [void](Shot 'win-light-messages-structure')
    ClickWindow (& $item 902)
    Check ([bool](WaitFor { (& $visible 455) -and (@([Native.Win]::AccessibleItems((& $item 455))) | Where-Object { $_.StartsWith('Subject ') }) } 5)) 'Headers lists the Subject field'
    ClickWindow (& $item 901)
    Check ([bool](WaitFor { (& $visible 910) -and (@(& $rowsOf 910) | Where-Object { $_.Contains('"TEXT" "HTML"') }) } 5)) "Wire shows the list a FETCH sends ($(@(& $rowsOf 910) -join ' '))"
    ClickWindow (& $item 900)
    # Source in the pane too, from the bar
    $loads = PreviewLoads
    ClickWindow (& $item 459)
    Check ([bool](WaitFor { -not (& $visible 909) -and -not (& $visible 480) -and (& $visible 459) } 5)) 'Show source switches the pane to the source'
    MouseAway
    WaitPreview $loads
    [void](Shot 'win-light-messages-source')
    ClickWindow (& $item 457)
    Check ([bool](WaitFor { & $visible 480 } 5)) 'Message shows the message again'
    [void](& $folder 'Inbox')
    Check ([bool](WaitFor { (& $rowOf 462 $welcome) -ge 0 } 5)) 'back in the Inbox'

    # New folder from the folder list's menu (the menu key, then N); folded, in the picker's flyout
    if ([Native.Win]::IsWindowVisible((& $item 466))) {
        ClickWindow (& $item 466)
        [void](WaitFor { [Native.Win]::IsWindowVisible((& $item 461)) } 5)
    }
    [Native.Win]::Press(0x79, 0x10)
    [void](WaitFor { MenuShown } 5)
    [Native.Win]::Press(0x4E, 0)
    $editor = EditorWindow
    if ($editor) {
        SetText (@([Native.Win]::Children($editor, 'Edit'))[0]) 'Test results'
        [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, [Native.Win]::GetDlgItem($editor, 1))
        Check ([bool](WaitFor { (& $rowOf 461 'Test results') -ge 0 } 10)) 'the new folder shows in the folder list'
    } else {
        Check $false 'New folder asks for a name'
    }

    ClickWindow (& $item 470)
    $editor = EditorWindow
    if ($editor) {
        $fields = @([Native.Win]::Children($editor, 'Edit'))
        Check ((TextOf $fields[0]) -eq 'testuser@imapkit.local') "From is the account's address ($(TextOf $fields[0]))"
        SetText $fields[1] 'Alice Example <alice@example.com>'
        SetText $fields[3] 'Notes from the test'
        SetText $fields[4] "The client showed every folder.`r`n`r`nThanks"
        [void](Shot 'win-light-messages-compose' -Keep)
        [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, [Native.Win]::GetDlgItem($editor, 1))
        Check ([bool](WaitFor { (& $rowOf 462 'Notes from the test') -ge 0 } 10)) 'the new message shows in the list'
    } else {
        Check $false 'New message opens a form'
    }
    $loads = PreviewLoads
    & $open $welcome
    MouseAway
    WaitPreview $loads
    if ($wide) {
        Check ((& $visible 461) -and -not (& $visible 466)) 'a wide window shows the folders as a pane, no picker'
        [void](Shot 'win-light-messages-wide')
    } else {
        Say "skipped: the wide window, the screen has room for $($room.Width) by $($room.Height) only"
    }

    # focus mode: the reading pane takes the whole width, back and the steps in its bar
    ClickWindow (& $item 479)
    Check ([bool](WaitFor { -not (& $visible 462) -and (& $visible 467) -and (& $visible 487) } 5)) "Focus on message gives the reading pane the width ($(TextOf (& $item 487)))"
    $position = TextOf (& $item 487)
    if ($position -match '^(\d+) of (\d+)$') {
        $at = [int]$Matches[1]; $of = [int]$Matches[2]
        Check (([Native.Win]::IsWindowEnabled((& $item 468)) -eq ($at -gt 1)) -and ([Native.Win]::IsWindowEnabled((& $item 469)) -eq ($at -lt $of))) "focus mode's steps stop at the ends ($position)"
    }
    MouseAway
    [void](Shot 'win-light-messages-focus')
    ClickWindow (& $item 467)
    Check ([bool](WaitFor { (& $visible 462) -and -not (& $visible 467) } 5)) 'back leaves focus mode'

    # Reading pane Bottom: the list over the message
    ViewCommand 'Bottom' 'Reading pane'
    Check ([bool](WaitFor { $list = New-Object Native.Win+RECT; $reader = New-Object Native.Win+RECT; [void][Native.Win]::GetWindowRect((& $item 462), [ref]$list); [void][Native.Win]::GetWindowRect((& $item 481), [ref]$reader); $reader.Top -gt $list.Bottom } 5)) 'Reading pane Bottom puts the message under the list'
    MouseAway
    [void](Shot 'win-light-messages-bottom')
    ViewCommand 'Right' 'Reading pane'
    [void](WaitFor { $list = New-Object Native.Win+RECT; $reader = New-Object Native.Win+RECT; [void][Native.Win]::GetWindowRect((& $item 462), [ref]$list); [void][Native.Win]::GetWindowRect((& $item 481), [ref]$reader); $reader.Left -ge $list.Right } 5)

    # the default window: the folders folded into the picker over the list, its flyout
    WindowSize ([Math]::Min(1040, $room.Width - 20)) ([Math]::Min(700, $room.Height - 20))
    Check ([bool](WaitFor { (& $visible 466) -and -not (& $visible 461) } 5)) "a default window folds the folders into the picker ($(TextOf (& $item 466)))"
    MouseAway
    [void](Shot 'win-light-messages-folded')
    ClickWindow (& $item 466)
    Check ([bool](WaitFor { & $visible 461 } 5)) 'the picker opens the folders'
    # the flyout keeps the keyboard: the picture without bringing the window forward
    MouseAway
    [void](Shot 'win-light-messages-picker' -Keep)
    [void](& $clickRow 461 'Inbox')
    Check ([bool](WaitFor { -not (& $visible 461) } 5)) 'choosing a folder closes the flyout'

    # Source of a message with long lines, in this narrower reading pane: wrapped lines get the marker in the gutter
    $long = 'Long lines'
    Deliver $long ('<p>' + (('The quick brown fox jumps over the lazy dog, ' * 10).Trim()) + '</p>')
    Check ([bool](WaitFor { (& $rowOf 462 $long) -ge 0 } 10)) 'the message with long lines arrives'
    & $open $long
    $loads = PreviewLoads
    ClickWindow (& $item 459)
    WaitPreview $loads
    MouseAway
    [void](Shot 'win-light-messages-source-wrap')
    ClickWindow (& $item 457)

    # one pane: the list, and a message with back
    WindowSize 760 600
    Check ([bool](WaitFor { (& $visible 462) -and -not (& $visible 481) } 5)) 'a narrow window shows the list alone'
    [void](& $clickRow 462 $welcome)
    Check ([bool](WaitFor { -not (& $visible 462) -and (& $visible 467) -and (& $visible 481) } 5)) 'a click opens the message in its place, with back'
    MouseAway
    [void](Shot 'win-light-narrow-messages-reading')
    ClickWindow (& $item 467)
    Check ([bool](WaitFor { & $visible 462 } 5)) 'back shows the list again'
    WindowSize 1080 760
}

# the mouse off the sidebar and its button, onto the section, so no row is drawn as under the mouse
# Import sample messages into a folder, from its menu (the menu key on the folder list, then I); once more when the menu
# key went elsewhere (the menu did not show). True when the samples are listed
function ImportSamples([string]$target) {
    . $script:MessageHelpers
    $invoice = 'Invoice with a logo'
    for ($try = 0; $try -lt 2 -and (& $rowOf 462 $invoice) -lt 0; $try++) {
        if ([Native.Win]::IsWindowVisible((& $item 466))) {
            ClickWindow (& $item 466)
            [void](WaitFor { [Native.Win]::IsWindowVisible((& $item 461)) } 5)
        }
        [void](& $clickRow 461 $target)
        if ([Native.Win]::IsWindowVisible((& $item 466))) {
            ClickWindow (& $item 466)
            [void](WaitFor { [Native.Win]::IsWindowVisible((& $item 461)) } 5)
        }
        Settle
        [Native.Win]::Press(0x79, 0x10)
        if (WaitFor { MenuShown } 5) {
            [Native.Win]::Press(0x49, 0)
            [void](WaitFor { (& $rowOf 462 $invoice) -ge 0 } 15)
        }
    }
    return (& $rowOf 462 $invoice) -ge 0
}

# Structure: the sample messages imported into a folder, the editor's Outline and Wire, the hints, folding, the filter, the
# inspector with the content Raw and Decoded (text and the inline picture), a problem, the link with Message's attachments
function StructureSteps {
    Say '-- Structure'
    $room = ScreenRoom
    WindowSize ([Math]::Min(1280, $room.Width - 20)) ([Math]::Min(860, $room.Height - 20))
    GoToSection 'Messages'
    [void](WaitFor { (SectionTitle) -eq 'Messages' } 5)
    . $script:MessageHelpers
    $visible = { param($id) [Native.Win]::IsWindowVisible((& $item $id)) }
    $selectedRow = { param($id) $box = & $item $id; $index = [int][Native.Win]::SendMessage($box, $LB_GETCURSEL, [IntPtr]::Zero, [IntPtr]::Zero); if ($index -lt 0) { return '' }; ListText $box $index }
    $target = if ((& $rowOf 461 'Test results') -ge 0) { 'Test results' } else { 'Inbox' }
    [void](& $folder $target)
    [void](WaitFor { (TextOf (& $item 465)).StartsWith($target) -or (TextOf (& $item 466)).EndsWith($target) } 5)
    $invoice = 'Invoice with a logo'
    [void](ImportSamples $target)
    Check ((& $rowOf 462 $invoice) -ge 0) "Import sample messages adds the samples to $target"
    if ((& $rowOf 462 $invoice) -lt 0) { return }

    # Outline: a row per part, what screen readers read of it
    & $open $invoice
    ClickWindow (& $item 458)
    $logo = '1.2.2, image/png, inline, logo.png, 96 bytes, base64'
    Check ([bool](WaitFor { (& $visible 909) -and (@(& $rowsOf 909) -contains $logo) } 10)) "Outline reads each part ($(@(& $rowsOf 909) -join '; '))"
    Check ((TextOf (& $item 908)) -eq 'No problems') "the bar counts no problems ($(TextOf (& $item 908)))"
    MouseAway
    [void](Shot 'win-light-structure-outline')
    # folding: Collapse all leaves the top parts, Expand all every one
    $all = @(& $rowsOf 909).Count
    ClickWindow (& $item 905)
    Check ([bool](WaitFor { @(& $rowsOf 909).Count -lt $all } 5)) "Collapse all folds the multiparts ($(@(& $rowsOf 909).Count) of $all rows)"
    ClickWindow (& $item 904)
    Check ([bool](WaitFor { @(& $rowsOf 909).Count -eq $all } 5)) 'Expand all shows every part again'

    # Wire: the list pretty-printed, the hints on, then off
    ClickWindow (& $item 901)
    Check ([bool](WaitFor { (& $visible 910) -and (@(& $rowsOf 910) | Where-Object { $_.Contains('"IMAGE" "PNG"') }) } 5)) 'Wire lays out the BODYSTRUCTURE a part per block'
    Check ((& $visible 903) -and [int][Native.Win]::SendMessage((& $item 903), 0x00F0, [IntPtr]::Zero, [IntPtr]::Zero) -eq 1) 'Wire has the hints on'
    MouseAway
    [void](Shot 'win-light-structure-wire')
    ClickWindow (& $item 903)
    Check ([bool](WaitFor { [int][Native.Win]::SendMessage((& $item 903), 0x00F0, [IntPtr]::Zero, [IntPtr]::Zero) -eq 0 } 5)) 'the hints turn off'
    MouseAway
    [void](Shot 'win-light-structure-wire-plain')
    $plainRows = @(& $rowsOf 910).Count
    ClickWindow (& $item 903)
    # the rows laid out again with the hints before one is chosen
    [void](WaitFor { [int][Native.Win]::SendMessage((& $item 903), 0x00F0, [IntPtr]::Zero, [IntPtr]::Zero) -eq 1 -and @(& $rowsOf 910).Count -ne $plainRows } 5)
    Settle
    # a part chosen in Wire is the one selected in Outline
    $pdf = @(& $rowsOf 910) | Where-Object { $_.Contains('"APPLICATION" "PDF"') } | Select-Object -First 1
    if ($pdf) { [void](& $clickRow 910 $pdf) }
    ClickWindow (& $item 900)
    Check ([bool](WaitFor { (& $selectedRow 909).StartsWith('2, application/pdf') } 5)) "the part chosen in Wire is selected in Outline ($(& $selectedRow 909))"
    # the PDF's attachment is the accent one in Message
    ClickWindow (& $item 457)
    Check ([bool](WaitFor { [int][Native.Win]::GetProp((& $item 490), 'ImapKitDesktopKind') -eq 2 } 5)) "Message highlights the attachment of the selected part ($(TextOf (& $item 490)))"
    ClickWindow (& $item 458)
    [void](WaitFor { & $visible 909 } 5)

    # Wire with a multipart folded (1.2, Left): its opening and closing lines, nothing between
    [void](& $clickRow 909 '1.2, multipart/related')
    [void](WaitFor { (& $selectedRow 909).StartsWith('1.2, multipart/related') } 5)
    ClickWindow (& $item 901)
    [void](WaitFor { & $visible 910 } 5)
    $unfolded = @(& $rowsOf 910).Count
    [Native.Win]::Press(0x25, 0)
    Check ([bool](WaitFor { $rows = @(& $rowsOf 910); $rows.Count -lt $unfolded -and -not ($rows | Where-Object { $_.Contains('"TEXT" "HTML"') }) -and ($rows | Where-Object { $_.Contains('"RELATED"') }) } 5)) "Left folds 1.2 in Wire to its opening and closing lines ($(@(& $rowsOf 910).Count) of $unfolded rows)"
    MouseAway
    [void](Shot 'win-light-structure-wire-folded')
    [Native.Win]::Press(0x27, 0)
    [void](WaitFor { @(& $rowsOf 910).Count -eq $unfolded } 5)
    ClickWindow (& $item 900)
    [void](WaitFor { & $visible 909 } 5)

    # a fold that hides the selected part selects the folded one, and the inspector follows; unfolding leaves it there
    [void](& $clickRow 909 $logo)
    [Native.Win]::Press(0x0D, 0)
    [void](WaitFor { (TextOf (& $item 911)).StartsWith('1.2.2') } 5)
    ClickWindow (& $item 905)
    Check ([bool](WaitFor { (& $selectedRow 909).StartsWith('1, multipart/alternative') -and (TextOf (& $item 911)).StartsWith('1  multipart/alternative') } 5)) "a fold over the selected part selects the folded one ($(& $selectedRow 909); the inspector: $(TextOf (& $item 911)))"
    ClickWindow (& $item 904)
    Check ([bool](WaitFor { @(& $rowsOf 909).Count -eq $all } 5) -and (& $selectedRow 909).StartsWith('1, multipart/alternative')) "unfolding leaves the selection on the folded part ($(& $selectedRow 909))"
    ClickWindow (& $item 912)
    [void](WaitFor { -not (& $visible 911) } 5)

    # the inspector of the picture: its FETCH names, the command, the picture decoded, then Raw
    [void](& $clickRow 909 $logo)
    Check ([bool](WaitFor { (& $selectedRow 909) -eq $logo } 5)) "a click selects the picture's row ($(& $selectedRow 909))"
    [Native.Win]::Press(0x0D, 0)
    Check ([bool](WaitFor { (& $visible 911) -and (TextOf (& $item 913)) -eq 'BODY[1.2.2]' } 5)) "Enter opens the inspector with the FETCH names ($(TextOf (& $item 913)), $(TextOf (& $item 914)))"
    Check ((TextOf (& $item 921)).StartsWith('UID FETCH ') -and (TextOf (& $item 921)).EndsWith('(BODY.PEEK[1.2.2])')) "the inspector has the command ($(TextOf (& $item 921)))"
    Check ([bool](WaitFor { (& $visible 927) -and (TextOf (& $item 927)) -eq 'Picture, 1 x 1 px' } 10)) "Decoded shows the inline picture ($(TextOf (& $item 927)), $(TextOf (& $item 925)))"
    MouseAway
    [void](Shot 'win-light-structure-inspector')
    ClickWindow (& $item 923)
    Check ([bool](WaitFor { (& $visible 926) -and (TextOf (& $item 926)).StartsWith('iVBORw0KGgo') } 10)) "Raw shows the part as BODY gives it ($(TextOf (& $item 925)))"
    # a text part decoded: quoted-printable as text
    [void](& $clickRow 909 '1.1, text/plain')
    ClickWindow (& $item 924)
    Check ([bool](WaitFor { (& $visible 926) -and (TextOf (& $item 926)).Contains('Th' + [char]0xE4 + 'nks') } 10)) "Decoded shows the text part as text ($(TextOf (& $item 926)))"
    # the filter by type, file name or Content-ID
    SetText (& $item 907) 'pdf'
    Check ([bool](WaitFor { $rows = @(& $rowsOf 909); ($rows | Where-Object { $_.StartsWith('2, application/pdf') }) -and -not ($rows | Where-Object { $_.StartsWith('1.1,') }) } 5)) "the filter leaves the matching part and the parts it is in ($(@(& $rowsOf 909) -join '; '))"
    SetText (& $item 907) ''
    [void](WaitFor { @(& $rowsOf 909).Count -eq $all } 5)
    # Ctrl+2 and Ctrl+1 switch the modes while the editor has the keyboard
    [void](& $clickRow 909 '1.1, text/plain')
    [Native.Win]::Press(0x32, 0x11)
    Check ([bool](WaitFor { & $visible 910 } 5)) 'Ctrl+2 switches to Wire'
    [Native.Win]::Press(0x31, 0x11)
    Check ([bool](WaitFor { & $visible 909 } 5)) 'Ctrl+1 switches to Outline'
    # the top part's content (BODY[TEXT]), then another message: the inspector shows the new message's top part
    [void](& $clickRow 909 'message body, multipart/mixed')
    Check ([bool](WaitFor { (TextOf (& $item 926)).Contains('--m') } 10)) "the inspector shows the top part of the invoice ($(TextOf (& $item 925)))"

    # a forwarded chain: the embedded messages, their envelopes unfolded by Expand all
    & $open 'Fwd: Fwd: Fwd: The original'
    Check ([bool](WaitFor { @(& $rowsOf 909) | Where-Object { $_.Contains('message/rfc822') } } 10)) 'Outline shows the forwarded messages'
    Check ([bool](WaitFor { $text = TextOf (& $item 926); $text.Contains('--f0') -and -not $text.Contains('--m') } 10)) "after another message the inspector shows its content, not the one before ($(TextOf (& $item 925)))"
    ClickWindow (& $item 912)
    Check ([bool](WaitFor { -not (& $visible 911) } 5)) 'Close hides the inspector'
    ClickWindow (& $item 904)
    Check ([bool](WaitFor { @(& $rowsOf 909) | Where-Object { $_.StartsWith('From: ') } } 5)) "Expand all unfolds the envelopes ($((@(& $rowsOf 909) | Where-Object { $_.Contains(': ') -and -not $_.Contains(',') }) -join '; '))"
    MouseAway
    [void](Shot 'win-light-structure-forward')
    # a signed message, and one with problems
    & $open 'An S/MIME signed message'
    Check ([bool](WaitFor { @(& $rowsOf 909) | Where-Object { $_.Contains('application/pkcs7-signature') } } 10)) 'Outline shows the S/MIME signature part'
    & $open 'A cid reference nothing matches'
    Check ([bool](WaitFor { (TextOf (& $item 908)).Contains('warning') } 10)) "the bar counts the problems ($(TextOf (& $item 908)))"
    Check ([bool](@(& $rowsOf 909) | Where-Object { $_.Contains('cid: reference that no part matches') })) 'a row reads its problem'
    # the count opens the Problems list; a row of it selects its part
    ClickWindow (& $item 908)
    Check ([bool](WaitFor { (& $visible 930) -and (@(& $rowsOf 930) | Where-Object { $_.Contains('cid: reference that no part matches') }) } 5)) "the count opens the Problems list ($(@(& $rowsOf 930) -join '; '))"
    $problem = @(& $rowsOf 930) | Where-Object { $_.StartsWith('4, ') } | Select-Object -First 1
    if ($problem) { [void](& $clickRow 930 $problem) }
    Check ([bool](WaitFor { (& $selectedRow 909).StartsWith('4, image/png') } 5)) "a problem's row selects its part ($(& $selectedRow 909))"
    MouseAway
    [void](Shot 'win-light-structure-problems')
    ClickWindow (& $item 912)
    Check ([bool](WaitFor { -not (& $visible 930) } 5)) 'Close hides the Problems list'

    # a narrow window: the message in place of the list, its rows on two lines
    WindowSize 760 600
    [void](WaitFor { (& $visible 462) -and -not (& $visible 481) } 5)
    [void](& $clickRow 462 $invoice)
    Check ([bool](WaitFor { (& $visible 909) -and (& $visible 467) } 5)) 'a narrow window opens the structure in place of the list'
    MouseAway
    [void](Shot 'win-light-narrow-structure')
    ClickWindow (& $item 467)
    [void](WaitFor { & $visible 462 } 5)
    WindowSize 1080 760
    ClickWindow (& $item 457)
}

# Structure in dark: Outline and Wire of the sample with the inline picture
function StructureDarkSteps {
    . $script:MessageHelpers
    $visible = { param($id) [Native.Win]::IsWindowVisible((& $item $id)) }
    # the folders once they are listed
    [void](WaitFor { (& $rowOf 461 'Test results') -ge 0 } 10)
    $target = if ((& $rowOf 461 'Test results') -ge 0) { 'Test results' } else { 'Inbox' }
    [void](& $folder $target)
    $invoice = 'Invoice with a logo'
    if (-not (ImportSamples $target)) {
        Check $false "Import sample messages adds the samples to $target in dark"
        return
    }
    & $open $invoice
    ClickWindow (& $item 458)
    Check ([bool](WaitFor { & $visible 909 } 10)) 'Structure shows in dark'
    ClickWindow (& $item 900)
    MouseAway
    [void](Shot 'win-dark-structure-outline')
    ClickWindow (& $item 901)
    [void](WaitFor { & $visible 910 } 5)
    MouseAway
    [void](Shot 'win-dark-structure-wire')
    ClickWindow (& $item 900)
    ClickWindow (& $item 457)
}

# Screen readers (UI Automation): in every section each element a user can reach with the keyboard or click has a name
# and a control type that says what it is (not a bare Pane or Custom); the sidebar's rows have their sections' names
# and the selected one is selected. Read through native UI Automation (UIAutomationCore), what Narrator and NVDA use:
# its interop is made from the type library in UIAutomationCore.dll (the managed client of PowerShell reads Win32
# controls without their providers, as bare panes)
function NativeUia {
    if ($script:uia) { return $script:uia }
    # the interop assembly, made once per machine and used again (TEMP\imapkit-uia-interop)
    $folder = Join-Path $env:TEMP 'imapkit-uia-interop'
    $path = Join-Path $folder 'Interop.UIAutomationClient.dll'
    if (-not (Test-Path $path)) {
        Add-Type -TypeDefinition @'
using System;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class UiaInterop {
    [DllImport("oleaut32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void LoadTypeLibEx(string file, int kind, out ITypeLib library);
    class Sink : ITypeLibImporterNotifySink {
        public void ReportEvent(ImporterEventKind kind, int code, string text) { }
        public Assembly ResolveRef(object library) { return null; }
    }
    public static void Make(string path) {
        ITypeLib library;
        LoadTypeLibEx(Environment.ExpandEnvironmentVariables(@"%windir%\System32\UIAutomationCore.dll"), 2, out library);
        var builder = new TypeLibConverter().ConvertTypeLibToAssembly(library, path, 0, new Sink(), null, null, "Interop.UIAutomationClient", null);
        ((System.Reflection.Emit.AssemblyBuilder)builder).Save(System.IO.Path.GetFileName(path));
    }
}
'@
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        Push-Location $folder
        try { [UiaInterop]::Make($path) } finally { Pop-Location }
    }
    Add-Type -Path $path
    Add-Type -ReferencedAssemblies $path -TypeDefinition @'
using System;
using System.Collections.Generic;
using Interop.UIAutomationClient;
public static class UiaWalk {
    static readonly CUIAutomation uia = new CUIAutomation();
    // Invoke, Toggle, SelectionItem, ExpandCollapse and Value: the patterns of an element a user acts on
    static readonly int[] reachable = { 30031, 30041, 30036, 30028, 30043 };
    // the properties the walk reads, fetched with each element in one call (a cache request)
    static readonly IUIAutomationCacheRequest cache = MakeCache();
    static IUIAutomationCacheRequest MakeCache() {
        IUIAutomationCacheRequest request = uia.CreateCacheRequest();
        // control type, name, automation id, class name, keyboard focusable, enabled, off screen
        foreach (int property in new[] { 30003, 30005, 30011, 30012, 30009, 30010, 30022 }) request.AddProperty(property);
        foreach (int property in reachable) request.AddProperty(property);
        return request;
    }
    static bool Has(IUIAutomationElement element, int property) {
        object value = element.GetCurrentPropertyValue(property);
        return value is bool && (bool)value;
    }
    static bool Cached(IUIAutomationElement element, int property) {
        object value = element.GetCachedPropertyValue(property);
        return value is bool && (bool)value;
    }
    // the elements a user reaches (focusable, or with one of the patterns above), "type|focusable|class|automation
    // id|name"; the message's page (WebView2), a rich edit's runs of text and the window's frame and menu bar left out
    public static string[] Reachable(IntPtr hwnd) {
        var found = new List<string>();
        IUIAutomationTreeWalker walker = uia.ControlViewWalker;
        var stack = new Stack<IUIAutomationElement>();
        IUIAutomationElement root = uia.ElementFromHandleBuildCache(hwnd, cache);
        stack.Push(root);
        int seen = 0;
        while (stack.Count > 0 && seen < 3000) {
            IUIAutomationElement element = stack.Pop();
            seen++;
            try {
                if (element != root && element.CachedIsOffscreen != 0) continue;
                string className = element.CachedClassName ?? "";
                if (className.StartsWith("Chrome_")) continue;
                int type = element.CachedControlType;
                bool focusable = element.CachedIsKeyboardFocusable != 0;
                bool reach = focusable;
                foreach (int property in reachable) reach = reach || Cached(element, property);
                if (element != root && element.CachedIsEnabled != 0 && reach && type != 50010 && type != 50037) {
                    found.Add(type + "|" + focusable + "|" + className + "|" + element.CachedAutomationId + "|" + (element.CachedName ?? ""));
                }
                if (className.StartsWith("RICHEDIT")) continue;
                for (IUIAutomationElement child = walker.GetFirstChildElementBuildCache(element, cache); child != null;
                     child = walker.GetNextSiblingElementBuildCache(child, cache)) {
                    stack.Push(child);
                }
            } catch (Exception) {
                // an element that went away while it was read
            }
        }
        return found.ToArray();
    }
    // a control's type, whether it is selected, its name, and its children as "type|name|selected"; a control that went
    // away while it was read (UIA_E_ELEMENTNOTAVAILABLE) has none of them
    public static int Type(IntPtr hwnd) { try { return uia.ElementFromHandle(hwnd).CurrentControlType; } catch (Exception) { return 0; } }
    public static bool IsSelected(IntPtr hwnd) { try { return Has(uia.ElementFromHandle(hwnd), 30079); } catch (Exception) { return false; } }
    public static string Name(IntPtr hwnd) { try { return uia.ElementFromHandle(hwnd).CurrentName ?? ""; } catch (Exception) { return ""; } }
    public static string[] Children(IntPtr hwnd) {
        var found = new List<string>();
        IUIAutomationTreeWalker walker = uia.ControlViewWalker;
        for (IUIAutomationElement child = walker.GetFirstChildElement(uia.ElementFromHandle(hwnd)); child != null; child = walker.GetNextSiblingElement(child)) {
            found.Add(child.CurrentControlType + "|" + (child.CurrentName ?? "") + "|" + Has(child, 30079));
        }
        return found.ToArray();
    }
}
'@
    $script:uia = $true
    return $script:uia
}

# the names of the control types the check meets (UIA_ControlTypeIds)
$script:uiaTypes = @{ 50000 = 'Button'; 50002 = 'CheckBox'; 50003 = 'ComboBox'; 50004 = 'Edit'; 50005 = 'Hyperlink'; 50006 = 'Image'; 50007 = 'ListItem';
    50008 = 'List'; 50009 = 'Menu'; 50010 = 'MenuBar'; 50011 = 'MenuItem'; 50013 = 'RadioButton'; 50014 = 'ScrollBar'; 50018 = 'Tab'; 50019 = 'TabItem';
    50020 = 'Text'; 50021 = 'ToolBar'; 50023 = 'Tree'; 50024 = 'TreeItem'; 50025 = 'Custom'; 50026 = 'Group'; 50028 = 'DataGrid'; 50029 = 'DataItem';
    50030 = 'Document'; 50031 = 'SplitButton'; 50032 = 'Window'; 50033 = 'Pane'; 50034 = 'Header'; 50035 = 'HeaderItem'; 50036 = 'Table'; 50037 = 'TitleBar' }
function UiaType([int]$id) { if ($script:uiaTypes.ContainsKey($id)) { $script:uiaTypes[$id] } else { "type $id" } }

# the reachable elements of the window without a name, or that only say Pane or Custom
function UiaProblems {
    [void](NativeUia)
    $found = @([UiaWalk]::Reachable($script:main))
    $script:uiaReached = $found.Count
    $problems = @()
    foreach ($entry in $found) {
        $type, $focusable, $class, $id, $name = $entry -split '\|', 5
        $what = "$(UiaType ([int]$type)) $class #$id"
        # an empty cell of a list (text without a window of its own) has nothing to read, it is no control without a name
        if ([string]::IsNullOrWhiteSpace($name) -and $type -eq '50020' -and ($focusable -ne 'True' -or -not $class)) { continue }
        if ([string]::IsNullOrWhiteSpace($name)) { $problems += "$what has no name" }
        elseif ($type -eq '50033' -or $type -eq '50025') { $problems += "$what '$name' is a bare $(UiaType ([int]$type))" }
    }
    return $problems
}

# a list's rows for screen readers: their type, name and whether they are selected
function UiaRows([IntPtr]$list) {
    @([UiaWalk]::Children($list) | ForEach-Object { $type, $name, $selected = $_ -split '\|', 3; [pscustomobject]@{ Type = [int]$type; Name = $name; Selected = $selected -eq 'True' } })
}
# a list box's count of rows and its selected row
function ListCount([IntPtr]$list) { [int][Native.Win]::SendMessage($list, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) }
function ListSel([IntPtr]$list) { [int][Native.Win]::SendMessage($list, $LB_GETCURSEL, [IntPtr]::Zero, [IntPtr]::Zero) }
# a section shown from the sidebar, settled; false when the sidebar has no row for it
function ShowSection([string]$title) {
    if (-not (ClickRow $title)) { return $false }
    # a click the remote desktop drops now and then (the pointer still moving): clicked once more
    if (-not (WaitFor { (SectionTitle) -eq $title } 2)) { [void](ClickRow $title) }
    [void](WaitFor { (SectionTitle) -eq $title } 5)
    Settle
    return $true
}

# the sidebar: a list of rows named by their sections, the shown one selected; and every section's controls
function AccessibilitySidebarSteps {
    $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
    $rows = UiaRows $list
    $names = @($rows | ForEach-Object { $_.Name })
    Say "  the sidebar: $(UiaType ([UiaWalk]::Type($list))) with $($rows.Count) rows of $(($rows | ForEach-Object { UiaType $_.Type } | Select-Object -Unique) -join ', ')"
    $missing = @($sections.Title | Where-Object { $title = $_; -not @($names | Where-Object { $_.StartsWith($title) }).Count })
    Check ($missing.Count -eq 0 -and [UiaWalk]::Type($list) -eq 50008) "the sidebar is a list with rows named by their sections ($($names -join ', '))"
    foreach ($section in $sections) {
        if (-not (ShowSection $section.Title)) { continue }
        $rowOfSection = { @(UiaRows $list | Where-Object { $_.Name.StartsWith($section.Title) })[0] }
        $row = WaitFor { $r = & $rowOfSection; if ($r -and $r.Selected) { $r } } 3
        $chosen = @(UiaRows $list | Where-Object { $_.Selected } | ForEach-Object { $_.Name }) -join ', '
        Check ([bool]$row) "the sidebar's row of $($section.Title) is selected for screen readers (selected: $chosen; the list box's: $(ListText $list (ListSel $list)))"
        $problems = @(UiaProblems)
        Check ($problems.Count -eq 0 -and $script:uiaReached -gt 3) "$($section.Title): every one of the $($script:uiaReached) controls to reach has a name and a type ($($problems -join '; '))"
    }
}

# Messages > Structure: the segmented controls are tab items with the selected one selected, Outline, Wire and the
# inspector have names and types; an arrow in the message list opens the next message
function AccessibilityStructureSteps {
    [void](ShowSection 'Messages')
    . $script:MessageHelpers
    $visible = { param($id) [Native.Win]::IsWindowVisible((& $item $id)) }
    $welcome = 'Welcome to ImapKit Desktop'
    # the Inbox (the Structure steps leave another folder open)
    [void](WaitFor { (& $rowOf 461 'Inbox') -ge 0 } 10)
    [void](& $folder 'Inbox')
    if (-not (WaitFor { (& $rowOf 462 $welcome) -ge 0 } 10)) {
        Check $false "the Inbox has the welcome message for the screen reader steps (title: $(TextOf (& $item 465)); picker: $(TextOf (& $item 466)); $(@(& $rowsOf 462).Count) rows: $(@(& $rowsOf 462) | Select-Object -First 3))"
        return
    }
    & $open $welcome
    ClickWindow (& $item 458)
    [void](WaitFor { & $visible 909 } 10)
    Settle
    Check ([UiaWalk]::Type((& $item 458)) -eq 50019 -and [UiaWalk]::IsSelected((& $item 458)) -and -not [UiaWalk]::IsSelected((& $item 457))) "the reading pane's switcher is tab items, Structure selected ($(UiaType ([UiaWalk]::Type((& $item 458)))))"
    Check ([UiaWalk]::Type((& $item 900)) -eq 50019 -and [UiaWalk]::IsSelected((& $item 900)) -and -not [UiaWalk]::IsSelected((& $item 901))) 'Outline, Wire and Headers are tab items, Outline selected'
    Check ([UiaWalk]::Type((& $item 909)) -eq 50008 -and [UiaWalk]::Name((& $item 909)) -eq 'Outline') "Outline is a list named Outline ($([UiaWalk]::Name((& $item 909))))"
    [Native.Win]::Press(0x0D, 0)
    [void](WaitFor { & $visible 911 } 5)
    $problems = @(UiaProblems)
    Check ($problems.Count -eq 0) "Messages > Structure with the inspector: the $($script:uiaReached) controls to reach have names and types ($($problems -join '; '))"
    ClickWindow (& $item 901)
    [void](WaitFor { & $visible 910 } 5)
    Settle
    $problems = @(UiaProblems)
    Check ($problems.Count -eq 0 -and [UiaWalk]::IsSelected((& $item 901))) "Messages > Wire: the $($script:uiaReached) controls to reach have names and types, Wire selected ($($problems -join '; '))"
    ClickWindow (& $item 912)
    ClickWindow (& $item 900)
    ClickWindow (& $item 457)
    [void](WaitFor { & $visible 480 } 5)
    # Down opens the next message (a second one sent first when the Inbox has one)
    $messages = & $item 462
    if ((ListCount $messages) -lt 2) {
        Deliver 'Arrow keys' '<p>The next message.</p>'
        [void](WaitFor { (& $rowOf 462 'Arrow keys') -ge 0 } 10)
    }
    [void](& $clickRow 462 $welcome)
    [void](WaitFor { (TextOf (& $item 481)) -eq $welcome } 5)
    $before = TextOf (& $item 481)
    $key = if ((ListSel $messages) -lt (ListCount $messages) - 1) { 0x28 } else { 0x26 }
    [Native.Win]::Press($key, 0)
    Check ([bool](WaitFor { $now = TextOf (& $item 481); $now -and $now -ne $before } 5)) "an arrow in the message list opens the next message ($before, then $(TextOf (& $item 481)))"
}

# the keyboard alone: F6 from the sidebar into the section and back, Tab through the section's controls, the arrows in
# the sidebar
function KeyboardSteps {
    [void](ShowSection 'Overview')
    $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
    $section = Section
    $inSection = { [Native.Win]::IsChild($section, [Native.Win]::FocusOf($script:main)) }
    [void](WaitFor { [Native.Win]::FocusOf($script:main) -eq $list } 3)
    [Native.Win]::Press(0x75, 0)
    Check ([bool](WaitFor { & $inSection } 3)) 'F6 takes the keyboard from the sidebar into the section'
    $stops = @()
    $moved = $true
    for ($i = 0; $i -lt 12; $i++) {
        $before = [Native.Win]::FocusOf($script:main)
        [Native.Win]::Press(0x09, 0)
        $now = WaitFor { $f = [Native.Win]::FocusOf($script:main); if ($f -ne $before) { $f } } 2
        if (-not $now) { $moved = $false; break }
        $stops += $now
    }
    $shown = @($stops | Where-Object { [Native.Win]::IsWindowVisible($_) -and [Native.Win]::IsWindowEnabled($_) }).Count
    $names = @($stops | Select-Object -First 8 | ForEach-Object { $n = [UiaWalk]::Name($_); "$(UiaType ([UiaWalk]::Type($_))) $(if ($n) { $n } else { TextOf $_ })" })
    Check ($moved -and $shown -eq $stops.Count -and @($stops | Select-Object -Unique).Count -ge 5) "Tab moves through the section's controls, each shown and enabled ($($names -join ' > '))"
    [void](ShowSection 'Overview')
    [void](WaitFor { [Native.Win]::FocusOf($script:main) -eq $list } 3)
    [Native.Win]::Press(0x75, 0)
    [void](WaitFor { & $inSection } 3)
    [Native.Win]::Press(0x75, 0)
    Check ([bool](WaitFor { [Native.Win]::FocusOf($script:main) -eq $list } 3)) 'F6 takes the keyboard back to the sidebar'
    [Native.Win]::Press(0x28, 0)
    Check ([bool](WaitFor { (SectionTitle) -eq 'Accounts' } 5)) "Down in the sidebar shows the next section ($(SectionTitle))"
    [Native.Win]::Press(0x26, 0)
    Check ([bool](WaitFor { (SectionTitle) -eq 'Overview' } 5)) "Up shows the one before ($(SectionTitle))"
}

# the rail of a narrow window: its menu button and its rows have names, every control there too
function AccessibilityRailSteps {
    WindowSize 760 600
    Settle
    $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
    $menu = [Native.Win]::GetDlgItem($script:main, $IDC_RAIL_MENU)
    $railNames = @(UiaRows $list | ForEach-Object { $_.Name })
    Check ([Native.Win]::IsWindowVisible($menu) -and [UiaWalk]::Name($menu) -ne '' -and [UiaWalk]::Type($menu) -eq 50000 -and $railNames -contains 'Messages') "the rail: its menu button is named ($([UiaWalk]::Name($menu))) and its rows are ($($railNames -join ', '))"
    $problems = @(UiaProblems)
    Check ($problems.Count -eq 0) "the narrow window: the $($script:uiaReached) controls to reach have names and types ($($problems -join '; '))"
    WindowSize 1080 760
}

function AccessibilitySteps {
    Say '-- screen readers'
    [void](NativeUia)
    AccessibilitySidebarSteps
    AccessibilityStructureSteps
    KeyboardSteps
    AccessibilityRailSteps
}

function MouseAway {
    $rect = New-Object Native.Win+RECT
    [void][Native.Win]::GetWindowRect($script:main, [ref]$rect)
    [Native.Win]::MoveTo($rect.Right - 60, $rect.Bottom - 60)
}
# a picture of the window as it is on screen (with Mica, which a window's own drawing leaves out)
# (-Keep: as it is, a menu open)
# the window drawn and the app idle before a picture; the short pause is the compositor's frame, which no signal tells
function Settle {
    # RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN
    [void][Native.Win]::RedrawWindow($script:main, [IntPtr]::Zero, [IntPtr]::Zero, 0x0181)
    try { [void]$script:process.WaitForInputIdle(3000) } catch { }
    Start-Sleep -Milliseconds 300
}
# the documents the reading pane's preview finished loading
function PreviewLoads { [int][Native.Win]::GetProp((Section), 'ImapKitDesktopPreviewLoads') }
# waits until the preview loaded another document than the $before-th
function WaitPreview([int]$before) { [void](WaitFor { (PreviewLoads) -gt $before } 10) }
# the preview of a section just shown: loaded, and loading nothing more for half a second (the message after the
# empty page it starts with)
function WaitPreviewSettled {
    [void](WaitFor { (PreviewLoads) -gt 0 } 10)
    for ($i = 0; $i -lt 10; $i++) {
        $before = PreviewLoads
        Start-Sleep -Milliseconds 500
        if ((PreviewLoads) -eq $before) { break }
    }
}
# the popup menus open (their windows), and whether one is
function MenuCount { @([Native.Win]::Children([IntPtr]::Zero, '#32768') | Where-Object { [Native.Win]::IsWindowVisible($_) }).Count }
function MenuShown { (MenuCount) -gt 0 }
function Shot([string]$name, [switch]$Keep) {
    if (-not $Keep) { [void][Native.Win]::SetForegroundWindow($script:main) }
    Settle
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
    # -Only with -Dark: the steps of one section in the dark pass
    if ($Only -and $Dark -and $appearance -eq 'light') { continue }
    Say "-- the $appearance pass"
    $data = Join-Path $env:TEMP ("imapkit-desktop-ui-e2e-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    $imap, $imaps, $smtp = FreePorts 3
    $script:imap = $imap
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText((Join-Path $data 'config.json'), "{`"imapPort`":$imap,`"imapsPort`":$imaps,`"smtpPort`":$smtp}", $utf8)
    [System.IO.File]::WriteAllText((Join-Path $data 'preferences.json'), "{`"appearance`":`"$appearance`"}", $utf8)
    $arguments = @('--data-dir', "`"$data`"")
    if ($TestDpi) { $arguments += @('--test-dpi', "$TestDpi") }
    $process = Start-Process -FilePath $exePath -ArgumentList $arguments -PassThru
    try {
        $script:main = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopMain', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } }
        if (-not $script:main) { throw 'the window did not show' }
        # the same place and size on every run, in front
        WindowSize 1080 760 40 40
        [void][Native.Win]::SetForegroundWindow($script:main)
        # (PowerShell's names ignore case: not $dpi, which is the parameter)
        # the DPI the app lays out at: the window's, or the one the test forced (the window's property)
        $windowDpi = if ($TestDpi) { [int][Native.Win]::GetProp($script:main, 'ImapKitDesktopDpi') } else { [Native.Win]::GetDpiForWindow($script:main) }
        Check ($windowDpi -eq $Dpi) "the window is at the scaling of the run (DPI $windowDpi, expected $Dpi)"

        $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
        $rows = @(0..([int][Native.Win]::SendMessage($list, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) - 1) | ForEach-Object { ListText $list $_ })
        $missing = @($sections.Title + $groups | Where-Object { $rows -notcontains $_ })
        Check ($rows.Count -eq 14 -and $missing.Count -eq 0) "the sidebar lists the 3 groups and 11 sections ($($rows -join ', '))"
        $names = [Native.Win]::AccessibleNames($list)
        Check (($names -join '|') -eq ($rows -join '|')) "screen readers get the same names ($($names -join ', '))"
        Check ([bool](WaitFor { (StateText) -eq $uiWords.state_running })) "the sidebar says Running ($(StateText))"
        if ($Only) {
            & "$($Only)Steps" $appearance
            [void][Native.Win]::PostMessage($script:main, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)
            [void]$process.WaitForExit(15000)
            break
        }
        if ($appearance -eq 'light') {
            OverviewSteps
            ExtensionsSteps
            AccountsSteps
            ItemSheetsSteps
            ConnectionsSteps
            ClientSteps
            MessagesSteps
            AccountPickerSteps
            RestartBarSteps
            StructureSteps
            AccessibilitySteps
        } else {
            AccountsSteps 'dark'
            ItemSheetsSteps 'dark'
            AccountPickerSteps 'dark'
            RestartBarSteps 'dark'
        }
        $imap = $script:imap
        # a client logged in for the whole pass, the count after Connections
        $client = New-Object System.Net.Sockets.TcpClient '127.0.0.1', $imap
        $stream = $client.GetStream()
        $login = [System.Text.Encoding]::ASCII.GetBytes("a LOGIN testuser testpass`r`n")
        $stream.Write($login, 0, $login.Length)
        # the server's greeting and the tagged answer of the login
        $reader = New-Object System.IO.StreamReader $stream
        $client.ReceiveTimeout = 5000
        while (($answer = $reader.ReadLine()) -and -not $answer.StartsWith('a ')) { }

        foreach ($section in $sections) {
            if (-not (ClickRow $section.Title)) {
                Check $false "the sidebar has a row $($section.Title)"
                continue
            }
            # a click the remote desktop drops now and then (the pointer still moving): clicked once more
            if (-not (WaitFor { (SectionTitle) -eq $section.Title } 2)) { [void](ClickRow $section.Title) }
            Check ([bool](WaitFor { (SectionTitle) -eq $section.Title } 5)) "a click on $($section.Title) shows it ($(SectionTitle))"
            if ($section.Id -eq 'messages') { WaitPreviewSettled }
            MouseAway
            $bitmap = Shot "win-$appearance-$($section.Id)"
            if ($section.Id -eq 'overview') {
                # the section's layer is light in the light pass, dark in the dark one
                # (in the margin right of the cards, where no control lies)
                $pixel = $bitmap.GetPixel($bitmap.Width - 50, $bitmap.Height - 120)
                $dark = ($pixel.R + $pixel.G + $pixel.B) / 3 -lt 128
                Check ($dark -eq ($appearance -eq 'dark')) "the window is $appearance (the layer is $($pixel.R),$($pixel.G),$($pixel.B))"
            }
        }

        if ($appearance -eq 'dark') {
            # the welcome message in dark
            [void](ClickRow 'Messages')
            if (-not (WaitFor { (SectionTitle) -eq 'Messages' } 2)) { [void](ClickRow 'Messages') }
            $messagesList = [Native.Win]::GetDlgItem((Section), 462)
            $listed = WaitFor { [int][Native.Win]::SendMessage($messagesList, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) -gt 0 } 10
            Check ([bool]$listed) "the Inbox lists messages in dark ($(SectionTitle))"
            if ($listed) {
                $rect = New-Object Native.Win+RECT
                [void][Native.Win]::SendMessage($messagesList, $LB_GETITEMRECT, [IntPtr]0, [ref]$rect)
                $point = New-Object Native.Win+POINT
                $point.X = [int](($rect.Left + $rect.Right) / 2); $point.Y = [int](($rect.Top + $rect.Bottom) / 2)
                [void][Native.Win]::ClientToScreen($messagesList, [ref]$point)
                [Native.Win]::Click($point.X, $point.Y)
                $loads = PreviewLoads
                Check ([bool](WaitFor { (TextOf ([Native.Win]::GetDlgItem((Section), 481))) -ne '' } 10)) 'the welcome message opens in dark'
                MouseAway
                WaitPreview $loads
                [void](Shot 'win-dark-messages-reading')
                StructureDarkSteps
            }
        }

        if ($appearance -eq 'light') {
            # a narrow window: every section still lays out
            WindowSize 760 600 40 40
            foreach ($section in $sections) {
                [void](ClickRow $section.Title)
                [void](WaitFor { (SectionTitle) -eq $section.Title } 5)
                MouseAway
                [void](Shot "win-light-narrow-$($section.Id)")
            }
            WindowSize 1080 760 40 40
        }

        Say '-- the menus'
        [void](ClickRow 'Overview')
        MouseAway
        # File with Restart and Stop while the server runs, Start only while it does not
        [Native.Win]::Press(0x46, 0x12)
        [void](WaitFor { MenuShown } 5)
        $file = @(MenuItems ([Native.Win]::GetSubMenu([Native.Win]::GetMenu($script:main), 0)) | Where-Object { $_.Text })
        $words = @($file | ForEach-Object { $_.Text })
        Check (($words -contains 'Restart server') -and ($words -contains 'Stop server') -and ($words -notcontains 'Start server') -and ($words -contains 'Exit')) "File has Restart server and Stop server ($($words -join ', '))"
        [void](Shot "win-$appearance-menu-file" -Keep)
        [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
        # View > Appearance with the appearance of the pass checked
        # (Alt+V, then A for Appearance)
        $view = [Native.Win]::GetSubMenu([Native.Win]::GetMenu($script:main), 1)
        [Native.Win]::Press(0x56, 0x12)
        [void](WaitFor { MenuShown } 5)
        $items = @(MenuItems $view)
        $words = @($items | ForEach-Object { $_.Raw })
        Check (($words[0..3] -join '|') -eq "&Overview`tCtrl+1|&Connections`tCtrl+2|M&essages`tCtrl+3|C&lient`tCtrl+4") "View has the sections with their keys ($($words[0..3] -join ', '))"
        Check (($words -contains '&Appearance') -and ($words -contains 'Show &messages as sent')) "View has the access keys A and M ($($words -join ', '))"
        $plain = @($items | ForEach-Object { $_.Raw.Replace('&', '') })
        Check (($plain -contains "Focus on message`tCtrl+Shift+Enter") -and ($plain -contains "Show structure`tCtrl+Shift+U") -and ($plain -contains "Show source`tCtrl+Shift+S")) "View has Focus on message, Show structure and Show source with their keys"
        [Native.Win]::Press(0x41, 0)
        # the submenu: a second popup menu window. Its items are read once they are there (the View menu and its
        # submenu are looked up again on every try, as the menu is filled when it opens)
        [void](WaitFor { (MenuCount) -ge 2 } 5)
        $checked = @(WaitFor {
                $appearanceMenu = [Native.Win]::GetSubMenu($view, [array]::IndexOf(@(MenuItems $view | ForEach-Object { $_.Text }), 'Appearance'))
                $found = @(if ($appearanceMenu -ne [IntPtr]::Zero) { MenuItems $appearanceMenu | Where-Object { $_.Checked } | ForEach-Object { $_.Text } })
                if ($found.Count -gt 0) { , $found }
            } 5)
        Check (($checked -join ',') -eq (Get-Culture).TextInfo.ToTitleCase($appearance)) "View > Appearance has $appearance checked ($($checked -join ','))"
        [void](Shot "win-$appearance-menu-view" -Keep)
        [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
        [void](WaitFor { -not (MenuShown) } 5)
        # Show messages as sent (Alt+V, M) is a check item: checked while on, off again
        foreach ($on in $true, $false) {
            [Native.Win]::Press(0x56, 0x12)
            [void](WaitFor { MenuShown } 5)
            [Native.Win]::Press(0x4D, 0)
            [void](WaitFor { -not (MenuShown) } 5)
            # the menu checks its item when it opens, after the preference came back from the sidecar: opened until
            # it shows the new state, at most five times
            $checked = $false
            for ($try = 0; $try -lt 5 -and -not $checked; $try++) {
                [Native.Win]::Press(0x56, 0x12)
                [void](WaitFor { MenuShown } 5)
                $asSent = @(MenuItems $view | Where-Object { $_.Text -eq 'Show messages as sent' })
                $checked = $asSent.Count -eq 1 -and $asSent[0].Checked -eq $on
                if ($checked -and $on) { [void](Shot "win-$appearance-menu-view-as-sent" -Keep) }
                [Native.Win]::Press(0x1B, 0); [Native.Win]::Press(0x1B, 0)
                [void](WaitFor { -not (MenuShown) } 5)
            }
            Check $checked "Show messages as sent is checked: $on"
        }

        if ($appearance -eq 'light') {
            Say '-- the keyboard'
            [void][Native.Win]::SetForegroundWindow($script:main)
            [void](ClickRow 'Overview')
            # Overview shown and the menus of the step before gone, then the keys
            [void](WaitFor { (SectionTitle) -eq 'Overview' -and -not (MenuShown) } 5)
            Settle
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
            Check ([bool](WaitFor { [Native.Win]::IsChild($section, [Native.Win]::FocusOf($script:main)) } 5)) "F6 moves the keyboard to the section's first control ($([Native.Win]::ClassOf([Native.Win]::FocusOf($script:main))))"
            [void](Shot 'win-light-focus-section')
            [Native.Win]::Press(0x75, 0)
            Check ([bool](WaitFor { [Native.Win]::FocusOf($script:main) -eq $list } 5)) 'F6 moves it back to the sidebar'
            [void](Shot 'win-light-focus-sidebar')

            Say '-- Stop and Start'
            ClickWindow ([Native.Win]::GetDlgItem($script:main, $IDC_SERVER))
            Check ([bool](WaitFor { (StateText) -eq $uiWords.state_stopped })) "Stop stops the server ($(StateText))"
            MouseAway
            [void](Shot 'win-light-stopped')
            ClickWindow ([Native.Win]::GetDlgItem($script:main, $IDC_SERVER))
            Check ([bool](WaitFor { (StateText) -eq $uiWords.state_running })) "Start starts it again ($(StateText))"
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
