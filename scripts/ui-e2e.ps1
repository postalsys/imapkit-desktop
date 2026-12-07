# The UI end-to-end test of the Windows app (docs/cross-platform-plan.md, decision 7): starts the built app with a
# throwaway data directory (free ports in config.json, the appearance in preferences.json), checks the sidebar, clicks
# every section with the mouse and takes a picture of the window for each, in a light pass and a dark pass, then one of
# the stopped server. The pictures are win-<light|dark>-<section id>.png and win-light-stopped.png in -Out, with
# log.txt; result.txt says passed, or FAILED and why. The sections, their titles and the words come from
# shell/generated/ui.json.
#
#   powershell -ExecutionPolicy Bypass -File scripts\ui-e2e.ps1 [-Exe build\ImapKitDesktop.exe] [-Out build\ui-e2e-win] [-Dpi 144]
#
# Needs a desktop (a logged in, unlocked session, or a CI runner) at 100 percent scaling for pictures of the same size
# on every run, Node.js and the sidecar's dependencies (scripts\win-build.cmd). The control ids are those of
# host-win/src/app.h. The data of the user (%APPDATA%\ImapKitDesktop) is never touched.
param(
    [string]$Exe = (Join-Path $PSScriptRoot '..\build\ImapKitDesktop.exe'),
    [string]$Out = (Join-Path $PSScriptRoot '..\build\ui-e2e-win'),
    # the scaling the desktop runs at, in DPI (96 is 100 percent, 144 150 percent); the window's sizes follow it
    [int]$Dpi = 96,
    # only the steps of one section, in the light pass, to work on it: overview, extensions, accounts, connections,
    # client or messages
    [string]$Only = '',
    # a smaller screen than the machine's, as a CI runner's (width x height, 96 DPI pixels), to try the steps there
    [string]$Screen = ''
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
. (Join-Path $PSScriptRoot 'win-native.ps1')
# physical pixels, as the app (per-monitor DPI v2) and the pictures have them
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
    [void](ClickRow 'Overview')
    Check ([bool](WaitFor { HasText 'testuser' } 10)) 'Overview lists the client settings'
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
    [void](ClickRow 'Extensions')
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

# Accounts: the list, Add through its form with a refused name first, Discard
function AccountsSteps {
    Say '-- Accounts'
    [void](ClickRow 'Accounts')
    Check ([bool](WaitFor { HasText 'message' } 10)) 'Accounts lists testuser with its messages'
    $add = ButtonNamed (Section) $uiWords.add
    if (-not $add) { Check $false 'Accounts has Add'; return }
    ClickWindow $add
    $editor = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopEditor', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } } 10
    if (-not $editor) { Check $false 'Add opens a form'; return }
    $fields = @([Native.Win]::Children($editor, 'Edit'))
    SetText $fields[0] 'testuser'
    SetText $fields[1] 'secret'
    $ok = [Native.Win]::GetDlgItem($editor, 1)
    Check ((TextOf $ok) -eq 'Add') "the form's primary button says Add ($(TextOf $ok))"
    $taken = $uiWords.account_exists.Replace('{name}', 'testuser')
    Check ([bool](WaitFor { (TextOf ([Native.Win]::GetDlgItem($editor, 50))) -eq $taken } 5)) 'a name that is taken shows why as it is typed'
    Check (-not [Native.Win]::IsWindowEnabled($ok)) 'Add stays off while the name is taken'
    [void](Shot 'win-light-accounts-sheet' -Keep)
    SetText $fields[0] 'alice@example.com'
    Check ([bool](WaitFor { [Native.Win]::IsWindowEnabled($ok) } 5)) 'Add turns on for a free name'
    [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, $ok)
    Check ([bool](WaitFor { -not [Native.Win]::IsWindowVisible($editor) } 5)) 'OK adds the account'
    Check ([bool](WaitFor { HasText 'alice@example.com' } 5)) 'the list shows it'
    $marked = @(Texts | Where-Object { $_.Contains('after the restart') })
    Check (($marked.Count -eq 1) -and $marked[0].StartsWith('Password secret')) "only the new account comes after the restart ($($marked -join ' | '))"
    MouseAway
    [void](Shot 'win-light-accounts-changed')
    # two accounts: the Overview's Account group gets a picker of whose user name and password show
    [void](ClickRow 'Overview')
    $picker = WaitFor { @([Native.Win]::Children((Section), 'ComboBox') | Where-Object { (ComboItems $_) -contains 'alice@example.com' })[0] } 10
    Check ([bool]$picker) "the Overview has an account picker ($((ComboItems $picker) -join ', '))"
    if ($picker) {
        $index = [array]::IndexOf(@(ComboItems $picker), 'alice@example.com')
        [void][Native.Win]::SendMessage($picker, $CB_SETCURSEL, [IntPtr]$index, [IntPtr]::Zero)
        $wParam = [IntPtr](([Native.Win]::GetDlgCtrlID($picker) -band 0xFFFF) -bor ($CBN_SELCHANGE -shl 16))
        [void][Native.Win]::PostMessage((Section), $WM_COMMAND, $wParam, $picker)
        Check ([bool](WaitFor { HasText 'alice@example.com' } 10)) 'picking alice shows her user name'
        # the Account group at the end of the page: scrolled to
        [void][Native.Win]::SendMessage((Section), 0x0115, [IntPtr]7, [IntPtr]::Zero)
        MouseAway
        [void](Shot 'win-light-overview-accounts')
    }
    [void](ClickRow 'Accounts')
    [void](WaitFor { HasText 'alice@example.com' } 5)
    ClickWindow ([Native.Win]::GetDlgItem((Section), $IDC_DISCARD))
    Check ([bool](WaitFor { -not (BarShown) -and -not (HasText 'alice@example.com') } 10)) 'Discard drops the account'
}

# Connections: a client logs in and out, its session and its lines show
function ConnectionsSteps {
    Say '-- Connections'
    [void](ClickRow 'Connections')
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
    [void](ClickRow 'Client')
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
# the window at the size of a picture (96 DPI pixels)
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
function WindowSize([int]$width, [int]$height) {
    [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), 20, 20, ($width * $Dpi / 96), ($height * $Dpi / 96), 0x0040)
}

function MessagesSteps {
    Say '-- Messages'
    # wide: the folders, the list and the reading pane side by side
    # as wide as the screen allows, at most 1440 by 900: the steps pick folders through the picker where they fold
    $room = ScreenRoom
    $wide = $room.Width -ge 1460 -and $room.Height -ge 920
    WindowSize ([Math]::Min(1440, $room.Width - 20)) ([Math]::Min(900, $room.Height - 20))
    [void](ClickRow 'Messages')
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
        Check ([bool](WaitFor { (TextOf (& $item 481)) -eq $subject } 10)) "$subject opens ($(TextOf (& $item 481)))"
    }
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
    # Structure in the reading pane: the parts, the header fields, the BODYSTRUCTURE as a FETCH sends it
    $visible = { param($id) [Native.Win]::IsWindowVisible((& $item $id)) }
    ClickWindow (& $item 458)
    Check ([bool](WaitFor { (& $visible 454) -and (@([Native.Win]::AccessibleItems((& $item 454))) | Where-Object { $_.Contains('text/html') }) } 10)) "Show structure lists the parts with text/html ($(@([Native.Win]::AccessibleItems((& $item 454))) -join '; '))"
    Check (-not (& $visible 480)) 'the header of the message hides while the structure shows'
    MouseAway
    [void](Shot 'win-light-messages-structure')
    ClickWindow (& $item 451)
    Check ([bool](WaitFor { (& $visible 455) -and (@([Native.Win]::AccessibleItems((& $item 455))) | Where-Object { $_.StartsWith('Subject ') }) } 5)) 'Headers lists the Subject field'
    ClickWindow (& $item 452)
    Check ([bool](WaitFor { (& $visible 456) -and (TextOf (& $item 456)).Contains('"TEXT" "HTML"') } 5)) "BODYSTRUCTURE shows the list a FETCH sends ($(TextOf (& $item 456)))"
    # Source in the pane too, from the bar
    $loads = PreviewLoads
    ClickWindow (& $item 459)
    Check ([bool](WaitFor { -not (& $visible 456) -and -not (& $visible 480) -and (& $visible 459) } 5)) 'Show source switches the pane to the source'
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
    $editor = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopEditor', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } } 10
    if ($editor) {
        SetText (@([Native.Win]::Children($editor, 'Edit'))[0]) 'Test results'
        [void][Native.Win]::PostMessage($editor, $WM_COMMAND, [IntPtr]1, [Native.Win]::GetDlgItem($editor, 1))
        Check ([bool](WaitFor { (& $rowOf 461 'Test results') -ge 0 } 10)) 'the new folder shows in the folder list'
    } else {
        Check $false 'New folder asks for a name'
    }

    ClickWindow (& $item 470)
    $editor = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopEditor', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } } 10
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
    Say "-- the $appearance pass"
    $data = Join-Path $env:TEMP ("imapkit-desktop-ui-e2e-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    $imap, $imaps, $smtp = FreePorts 3
    $script:imap = $imap
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText((Join-Path $data 'config.json'), "{`"imapPort`":$imap,`"imapsPort`":$imaps,`"smtpPort`":$smtp}", $utf8)
    [System.IO.File]::WriteAllText((Join-Path $data 'preferences.json'), "{`"appearance`":`"$appearance`"}", $utf8)
    $process = Start-Process -FilePath $exePath -ArgumentList '--data-dir', "`"$data`"" -PassThru
    try {
        $script:main = WaitFor { $w = [Native.Win]::FindWindow('ImapKitDesktopMain', [NullString]::Value); if ($w -ne [IntPtr]::Zero -and [Native.Win]::IsWindowVisible($w)) { $w } }
        if (-not $script:main) { throw 'the window did not show' }
        # the same place and size on every run, in front
        [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), 40, 40, (1080 * $Dpi / 96), (760 * $Dpi / 96), 0x0040)
        [void][Native.Win]::SetForegroundWindow($script:main)
        # (PowerShell's names ignore case: not $dpi, which is the parameter)
        $windowDpi = [Native.Win]::GetDpiForWindow($script:main)
        Check ($windowDpi -eq $Dpi) "the window is at the scaling of the run (DPI $windowDpi, expected $Dpi)"

        $list = [Native.Win]::GetDlgItem($script:main, $IDC_SECTIONS)
        $rows = @(0..([int][Native.Win]::SendMessage($list, $LB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero) - 1) | ForEach-Object { ListText $list $_ })
        $missing = @($sections.Title + $groups | Where-Object { $rows -notcontains $_ })
        Check ($rows.Count -eq 14 -and $missing.Count -eq 0) "the sidebar lists the 3 groups and 11 sections ($($rows -join ', '))"
        $names = [Native.Win]::AccessibleNames($list)
        Check (($names -join '|') -eq ($rows -join '|')) "screen readers get the same names ($($names -join ', '))"
        Check ([bool](WaitFor { (StateText) -eq $uiWords.state_running })) "the sidebar says Running ($(StateText))"
        if ($Only) {
            & "$($Only)Steps"
            [void][Native.Win]::PostMessage($script:main, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)
            [void]$process.WaitForExit(15000)
            break
        }
        if ($appearance -eq 'light') {
            OverviewSteps
            ExtensionsSteps
            AccountsSteps
            ConnectionsSteps
            ClientSteps
            MessagesSteps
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
            }
        }

        if ($appearance -eq 'light') {
            # a narrow window: every section still lays out
            [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), 40, 40, (760 * $Dpi / 96), (600 * $Dpi / 96), 0x0040)
            foreach ($section in $sections) {
                [void](ClickRow $section.Title)
                [void](WaitFor { (SectionTitle) -eq $section.Title } 5)
                MouseAway
                [void](Shot "win-light-narrow-$($section.Id)")
            }
            [void][Native.Win]::SetWindowPos($script:main, [IntPtr](-1), 40, 40, (1080 * $Dpi / 96), (760 * $Dpi / 96), 0x0040)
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
