# The design of ImapKit Desktop

What every platform shows, in what order and with which words. Each platform draws it its own way (Windows 11, the Mac, GNOME); the structure, the words and the behavior are the same. The words, the sections, the commands and the settings forms come from the tables in `shell/` (`scripts/gen-shells.mjs` generates them into each shell), so this document describes them and the tables hold them.

## The window

One main window: a sidebar on the left, the selected section on the right.

- **The sidebar** has the server's state at the top (a colored dot, Running, Stopped or Not started, and the Start or Stop button), then three groups of sections:
    - **Server:** Overview, Accounts, Extensions, Limits & ID, Faults, SMTP, OAuth, REST API
    - **Activity:** Connections (with the number of open sessions), Messages (with the number of unread messages in the Outbox)
    - **Tools:** Client
- **A section** has its title at the top, a line under it that says what it is for, and its content. Settings sections are a column of groups, each a heading over rows; Connections, Messages and Client fill the whole area.
- **Changed settings** that need a restart show a bar at the top of every section: "Restart the server to apply the changes. Connected clients are disconnected." with **Restart** and **Discard**. Settings that take effect right away (accounts, the OAuth outcome of the next sign-in, expiring tokens) say nothing.
- **Errors** of the server (a port in use) show as an error bar under the title of Overview and as the sidebar's state ("Could not start").
- Keyboard: Ctrl (the Mac: Command) with 1, 2, 3 and 4 selects Overview, Connections, Messages and Client (as the four tabs of 0.5 did), Ctrl+R starts or restarts the server, Ctrl+. stops it, F6 moves between the sidebar and the section.

## Rows

Every setting is a row: its title, an optional line of description under it in a quieter color, and its control on the right (a switch, a text or number field with its unit after it, a drop-down). This is how Windows 11 Settings, the Mac's System Settings and GNOME's preferences show settings. A row whose setting depends on another (the IMAPS port on its switch) is shown under it and grayed out while it is off.

Lists (accounts, rejected recipients, OAuth clients, tokens, script rules) are a group of rows, one per item, with the item's actions on the row (edit, remove) and an Add button in the group's heading. An empty list says what it is for and how to fill it, in one sentence.

## The sections

### Overview

- **Email client settings:** the values a client needs, each with its Copy button (incoming server, port and security; outgoing server, port and security; the OAuth issuer and client ID when OAuth is on), and Copy All, which leaves credentials out. The Login rows of IMAP and SMTP say "A test account" ("Any user name and password" when SMTP needs no login) with a **Show accounts** link to Accounts. Under it: "The certificate is self-signed for localhost, the email client has to accept it." This comes first: it is what people open the app for.
- **Listening:** Listen on (This computer only, 127.0.0.1; All network interfaces, 0.0.0.0), IMAP port (STARTTLS), IMAPS port (SSL/TLS) with its switch, SMTP port with its switch.

The state, where IMAP listens, and Start and Stop are in the sidebar, so Overview does not repeat them.

### Accounts

The test accounts, from one to many thousands, in a table that creates only the visible rows (NSTableView on the Mac, GtkColumnView on Linux, an owner-data ListView on Windows). Columns: User name (the default account carries a Default badge), Password (shown, these are test accounts), Messages ("-" with the tooltip "Not opened yet" for an account whose mailboxes were not opened), Sessions. Every column sorts by its header, by user name at first, in natural order (user2 before user10).

Above the table: a search field (filters by user name as you type), the count ("1,000 accounts", "12 of 1,000 accounts"), Add..., Remove (for the selected rows, disabled when it would remove the last account) and a More menu: Add several..., Import users file..., Export users file..., Copy credentials (of the selection, or of all), Make default (one row selected). A double click or Enter edits a row, Delete (the Mac: the delete key) removes the selection. Removing accounts with connected sessions asks first ("Remove 3 accounts? 2 connected sessions are disconnected."), without sessions it does not ask.

Account changes apply at once, without the restart bar. The default account receives incoming mail that names no account; removing it makes the next one the default. The sidecar's `accountList`, the `accounts` and `accountCounters` events and the change methods are in docs/protocol.md, Accounts.

### Extensions

The IMAP capabilities the server advertises: a search field, then the extensions in groups (Synchronization, Mailboxes, Messages, Search and sort, Authentication and session, Metadata, quota and access, Protocol versions and vendors), each a row with a switch, its name and what it does. An extension another one needs is switched on with it and says so ("Needed by QRESYNC."); one that conflicts says with what. A Presets drop-down and Restore defaults sit beside the search field.

### Limits & ID

Largest message, quota (storage, messages, and whether it only warns), messages per command, largest literal: number fields with their unit, empty for no limit, each with the extension that enforces it named in the description and a note when that extension is off. The ID response: a switch, then the field values.

### Faults

**Quirk presets** (rows with switches and what each does) and **script rules** (one row per rule with what it matches and does; Load from a file, Clear; a link to the rule reference).

### SMTP

Require a login, the largest message, the rejected recipients (address pattern, reply code, reply text; added and edited in place).

### OAuth

Enable the provider (with its port), the outcome of every sign-in (Ask, Always allow, Always deny), the outcome of the next sign-in only (a drop-down and Queue, the queued ones listed), the access token lifetime and refresh tokens, the clients (one row each; the three ImapKit test clients first), and the issued tokens with Expire and Revoke.

### REST API

Enable, the port, the token, the address with Copy, links to the reference.

### Connections

A list of the sessions (open ones first, closed ones grayed; kind, user, state, mailbox, TLS, address, started) over the protocol log of the selected session or of all of them: client lines and server lines in two colors, a filter field, Copy, Copy Data Only, Save, Clear. The IMAP counters in a strip above the list: sessions, logins, commands with their NO and BAD, the 95th percentile of the latency, bytes in and out. Disconnect and Send Raw Data on a selected session.

### Messages

The folders (the account picker above them, the account's mailboxes with their unread counts, and the Outbox under an SMTP heading), the message list (unread and flag marks, sender, subject, date, size; sortable by Date, Sender, Subject, Size, Flagged and Unread, the sort keys of `shell/ui.toml`, which the sidecar sorts by; a search field over it) and the reading pane (the header, the bars for remote pictures and folded quotes, the attachments, the message in the locked-down preview). The reading pane sits to the right of the list on every platform; View > Reading pane offers Right (the default), Bottom and Off.

The layout follows the content width C (the window minus the app sidebar or rail and the margins), with 16 px of hysteresis (the numbers are `[messages_layout]` in `shell/ui.toml`):

| C           | Layout                                                                                                                                                                                                                 |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1000 and up | Folders (200, min 160, max 280), list (320, min 260, max 480), reading pane (the rest, min 420)                                                                                                                        |
| 700 to 999  | The folders fold into a picker over the list ("testuser · Inbox ▾", a popover or flyout with the account picker, the folder tree, the unread counts, the context menu and the Outbox); list 300, reading pane the rest |
| under 700   | One pane at a time: the list fills the area, opening a message shows the reading pane with a back button (Esc, Mod+[)                                                                                                  |

View > Show folders (remembered, `showFolders`) hides the folder pane at any width; shown by hand in the middle tier, the folders open as an overlay so the reading pane keeps its width. Dividers are draggable and remembered. The folder picker or flyout is as tall as its folders, at most 520. With the reading pane at the bottom the list takes half the height at first and the reading pane keeps at least 240. **Focus on message** (View menu, the expand button at the end of the reading pane's bar, Mod+Shift+Enter, a double click on a row; Esc leaves) gives the reading pane the whole content width, with "‹ Inbox, 3 of 12, ↑ ↓" in its bar to step through the messages. The message actions (read, flag, move, delete, save) sit in the reading pane's bar, so they stay in focus mode; New message and Import stay in the section's toolbar. Structure and Source are reached through the switcher (and the menu commands with their shortcuts), not separate buttons.

The app sidebar hides as each platform does: the Mac collapses it below a window of about 920 pt with a toggle in the toolbar (View > Hide Sidebar, Ctrl+Cmd+S), Windows turns it into the 48 px rail below a window of 1008 px, Linux collapses it below 920 sp with a toggle in the header bar. The window opens at 1280 x 800 where the screen allows it (at most 85% of the visible area), else 1040 x 700; its minimum is 720 x 500 on the Mac and Windows, and the adaptive 360 wide on Linux.

A switcher at the top of the reading pane shows the open message three ways: **Message** (the preview), **Structure** (the message the way IMAP sees it, with Parts: the tree with each part's section number, type, encoding, size and lines; Headers: the header fields in their order; BODYSTRUCTURE: the list a FETCH sends, with Copy BODYSTRUCTURE in the bar) and **Source** (the raw message, in the platform's monospace font: SF Mono, Cascadia Mono, the system monospace; with line numbers and a wrap marker, and a Wrap lines toggle, so the real line ends show; the sidecar builds this document, the shell only sets its font). The commands Show structure and Show source switch the pane: Ctrl+Shift+U and Ctrl+Shift+S on Windows (Ctrl+U is Mark as unread there), Cmd+Shift+B and Cmd+U on the Mac (Shift+Cmd+U is Mark as read), Ctrl+Shift+U and Ctrl+U on Linux. Below 560 px the Parts rows put the details on a second dim line, below 480 the encoding too; they never scroll sideways.

### Client

The plaintext client: the connection line (preset, host, port, SSL/TLS for TLS from the first byte, Connect or Disconnect), the session (typed lines in the accent color, server lines in the text color, the client's own notes quieter, an empty session saying what to do), the command line with Send. The TLS details (protocol, cipher, the certificate and its verification) are notes in the session when TLS starts, at connect or after STARTTLS, so they stay in the saved transcript. A note that wraps goes on under its value, past its label (the column the sidecar sends as `indent`).

## Appearance

View > Appearance (the Mac: Settings > Appearance): System, Light, Dark; Show Messages as Sent (message previews keep their own colors in dark mode). The selection, links and the switches use the system's accent color on every platform.

## Platform conventions

|                | Windows                                                               | Mac                                                     | Linux                                                                                                 |
| -------------- | --------------------------------------------------------------------- | ------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| Reference apps | File Explorer, Settings                                               | System Settings, Mail                                   | GNOME Settings, Files                                                                                 |
| Sidebar        | navigation pane, 240 px, Mica                                         | source list with vibrancy                               | `AdwNavigationSplitView` sidebar                                                                      |
| Rows           | Settings cards: 4 px corners, a one-pixel edge, 48 px high at least   | grouped form rows in rounded boxes                      | `AdwPreferencesGroup` with `AdwActionRow`, `AdwSwitchRow`, `AdwEntryRow`, `AdwSpinRow`, `AdwComboRow` |
| Type           | Segoe UI: titles 20 pt semibold, headings 10.5 pt semibold, text 9 pt | system font: titles 22 pt bold, text 13 pt              | Adwaita Sans with libadwaita's `title-1`, `heading`, `dim-label`                                      |
| Menus          | menu bar (File, View, Help)                                           | the app menu, File, View, Window, Help; Settings window | primary menu in the header bar                                                                        |
| Background     | notification area while the server listens                            | stays in the Dock until Quit                            | closing quits                                                                                         |
| Keys           | Ctrl                                                                  | Command                                                 | Ctrl                                                                                                  |

## The words

Sentence case for every label and button ("Copy all", "Restart the server"). Settings say what happens, not how ("Require a login to send mail", not "SMTP AUTH required"). Protocol names as the RFCs spell them (STARTTLS, IMAPS, OAuth 2.0). No exclamation marks. Numbers carry their unit after the field ("MB", "messages", "seconds").
