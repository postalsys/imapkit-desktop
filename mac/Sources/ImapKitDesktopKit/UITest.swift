// The UI end-to-end test (scripts/mac-ui-e2e.sh): runs the app in this process with a throwaway data directory,
// drives its windows from inside and takes screenshots of them, light and dark, into the folder of --out. It needs no
// accessibility or screen recording permission. Each step checks what the user sees; a failure prints the step and
// exits non-zero.
import AppKit
import WebKit

@MainActor
final class UITest {
    let app: AppController
    let out: URL
    private var failures = 0

    init(app: AppController, out: URL) {
        self.app = app
        self.out = out
    }

    func say(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    func check(_ ok: Bool, _ what: String) {
        say((ok ? "ok   " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    /// Waits until `condition` holds, at most `timeout` seconds (generous: a busy runner is slow)
    func wait(_ what: String, timeout: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end {
            await pause(0.1)
        }
        check(condition(), what)
    }

    /// A picture of a window as it is drawn, into `<out>/<name>.png`: the window server's picture of the window
    /// (screencapture -l), since the sidebar's glass and the controls AppKit draws in layers are composed there and a
    /// cached drawing of the views leaves them out
    func shot(_ window: NSWindow?, _ name: String) async {
        // a sheet is drawn with the window it belongs to
        guard let window = window?.sheetParent ?? window else {
            check(false, "a window for \(name)")
            return
        }
        // the window is active (key and main) in every picture, so the accent colors and the default buttons show; a
        // picture taken while another app took the focus is taken again
        let active = {
            NSApp.isActive && window.isMainWindow && (window.isKeyWindow || window.attachedSheet?.isKeyWindow == true)
        }
        let file = out.appendingPathComponent("\(name).png")
        var taken = false
        for _ in 0..<5 {
            if !active() {
                // the test is started from a terminal, which stays the active app for a cooperative activate(): the
                // test takes the focus as a user's click would
                NSApp.activate(ignoringOtherApps: true)
                (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
                let end = Date().addingTimeInterval(5)
                while !active() && Date() < end { await pause(0.1) }
            }
            window.orderFrontRegardless()
            window.displayIfNeeded()
            await pause(0.6)
            guard active() else { continue }
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file.path]
            do {
                try capture.run()
                while capture.isRunning { await pause(0.05) }
            } catch {}
            taken = capture.terminationStatus == 0 && active()
            if taken { break }
        }
        check(taken, "the window is active for \(name)")
        check(FileManager.default.fileExists(atPath: file.path), "a picture of \(name)")
        // the picture can take in a child window of a control (a search field's) beyond the window: cut to the window
        let scale = window.backingScaleFactor
        if let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
            image.width > Int(window.frame.width * scale) || image.height > Int(window.frame.height * scale),
            let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: window.frame.width * scale, height: window.frame.height * scale))
        {
            try? NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])?.write(to: file)
        }
    }

    func text(in view: NSView) -> [String] {
        var texts: [String] = []
        if let field = view as? NSTextField { texts.append(field.stringValue) }
        if let button = view as? NSButton { texts.append(button.title) }
        for sub in view.subviews { texts += text(in: sub) }
        return texts
    }

    /// The views under `view` of a type, in order
    func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { views(type, in: $0) }
    }

    /// The controls under `root` in the accessibility tree that VoiceOver could only call by their kind: buttons,
    /// fields, switches, check boxes and pop-ups without a label, a title or a title element
    func unnamedControls(_ root: Any) -> [String] {
        let roles: Set<NSAccessibility.Role> = [
            .button, .checkBox, .popUpButton, .menuButton, .textField, .textArea, .comboBox, .slider, .radioButton, .incrementor,
        ]
        var found: [String] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ element: Any, _ depth: Int) {
            guard depth < 60, let item = element as? NSAccessibilityProtocol & NSObject, seen.insert(ObjectIdentifier(item)).inserted else { return }
            if let view = item as? NSView, view.isHiddenOrHasHiddenAncestor { return }
            // the parts of a scroll bar are the system's, VoiceOver names them itself
            if item.accessibilityRole() == .scrollBar { return }
            if item.isAccessibilityElement(), let role = item.accessibilityRole(), roles.contains(role) {
                let named = [
                    item.accessibilityLabel(), item.accessibilityTitle(),
                    (item.accessibilityTitleUIElement() as? NSAccessibilityProtocol)?.accessibilityValue() as? String,
                ]
                .contains { !($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
                if !named {
                    found.append("\(role.rawValue) \(Swift.type(of: item)) \((item as? NSView).map { "\($0.frame)" } ?? "")")
                }
            }
            for child in item.accessibilityChildren() ?? [] { walk(child, depth + 1) }
        }
        walk(root, 0)
        return found
    }

    /// Checks that every control of a window has a name
    func checkNames(_ window: NSWindow?, _ what: String) {
        guard let content = window?.contentView else { return }
        let unnamed = unnamedControls(content)
        check(unnamed.isEmpty, "every control of \(what) has a name" + (unnamed.isEmpty ? "" : ": " + unnamed.joined(separator: "; ")))
    }

    /// Tab or Shift-Tab as a user presses it: in a text field the field editor handles it, elsewhere the window
    func tab(_ window: NSWindow, backwards: Bool = false) {
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            backwards ? editor.insertBacktab(nil) : editor.insertTab(nil)
        } else {
            backwards ? window.selectPreviousKeyView(nil) : window.selectNextKeyView(nil)
        }
    }

    /// The keyboard alone: F6 moves between the sidebar and the section, Tab goes from the sidebar into the section
    func keyboard(_ window: NSWindow) async {
        app.mainWindow.select(.overview)
        await pause(0.3)
        let sidebar = app.mainWindow.sidebar.view
        func inSidebar() -> Bool { (window.firstResponder as? NSView)?.isDescendant(of: sidebar) == true }
        window.makeFirstResponder(app.mainWindow.sidebar.list)
        check(inSidebar(), "the sidebar's list takes the keyboard")
        // Tab, as the window handles it: the loop is worked out then
        tab(window)
        check(!inSidebar() && window.firstResponder is NSView, "Tab goes from the sidebar into the section")
        tab(window, backwards: true)
        check(inSidebar(), "Shift-Tab goes back to the sidebar")
        app.mainWindow.toggleFocus()
        check(!inSidebar() && window.firstResponder is NSView, "F6 moves to the section")
        app.mainWindow.toggleFocus()
        check(inSidebar(), "F6 moves back to the sidebar")
        for section in [Section.connections, .messages, .client] {
            app.mainWindow.select(section)
            await pause(0.5)
            window.makeFirstResponder(app.mainWindow.sidebar.list)
            app.mainWindow.toggleFocus()
            check(!inSidebar(), "F6 reaches the \(section) section")
        }
        app.mainWindow.select(.overview)
    }

    /// The field of a settings row, by the row's title
    func field(_ title: String, in window: NSWindow) -> NSTextField? {
        views(NSTextField.self, in: window.contentView!).first { $0.isEditable && $0.accessibilityLabel() == title }
    }

    /// Types into a field as a user does: the text, then the field's action
    func type(_ text: String, into field: NSTextField) {
        field.window?.makeFirstResponder(field)
        field.stringValue = text
        if let action = field.action { NSApp.sendAction(action, to: field.target, from: field) }
        field.window?.makeFirstResponder(nil)
    }

    /// Overview: the client settings first, no Status group (the sidebar has the state), a changed port with the
    /// restart bar, Restart
    func overview(_ window: NSWindow) async {
        app.mainWindow.select(.overview)
        await wait("Overview lists the client settings") { text(in: window.contentView!).contains("testuser") }
        let port = app.state.status["imapPort"] as? Int ?? 0
        check(text(in: window.contentView!).contains(String(port)), "the client settings show the IMAP port")
        let headings = text(in: window.contentView!)
        check(
            headings.firstIndex(of: "Email client settings") ?? .max < headings.firstIndex(of: "Listening") ?? -1, "the client settings come before Listening")
        check(!headings.contains("Status"), "Overview has no Status group")
        let copies = views(NSButton.self, in: window.contentView!).compactMap { $0.accessibilityLabel() }
        check(copies.contains("\(Words.copy) User name") && !copies.contains("\(Words.copy) Login"), "the Login note has no Copy")
        guard let imap = field("IMAP port", in: window) else {
            check(false, "Overview has the IMAP port field")
            return
        }
        let changed = freePort()
        type(String(changed), into: imap)
        await wait("a changed port shows the restart bar") { app.state.changed && text(in: window.contentView!).contains(Words.restartBar) }
        await wait("the client settings show the new port") { text(in: window.contentView!).contains(String(changed)) }
        await shot(window, "mac-light-overview-changed")
        app.run(.restartServer)
        await wait("Restart applies the change") { !app.state.changed && app.state.status["imapPort"] as? Int == changed }
        check(app.state.config["imapPort"] as? Int == changed, "the new port is saved")
    }

    /// Extensions: the catalog in groups, a switch that loads another extension, the restart bar, Discard
    func extensions(_ window: NSWindow) async {
        app.mainWindow.select(.extensions)
        await wait("Extensions lists the catalog") { text(in: window.contentView!).contains { $0.hasPrefix("QRESYNC") } }
        guard let searchres = views(NSSwitch.self, in: window.contentView!).first(where: { $0.accessibilityLabel() == "SEARCHRES" }) else {
            check(false, "SEARCHRES has a switch")
            return
        }
        searchres.state = .on
        if let action = searchres.action { NSApp.sendAction(action, to: searchres.target, from: searchres) }
        await wait("SEARCHRES loads ESEARCH") { text(in: window.contentView!).contains { $0.contains("Needed by SEARCHRES.") } }
        check(app.state.changed, "a changed extension shows the restart bar")
        await shot(window, "mac-light-extensions-changed")
        app.discardChanges()
        await wait("Discard drops the change") { !app.state.changed && !text(in: window.contentView!).contains { $0.contains("Needed by SEARCHRES.") } }
    }

    /// Accounts: the list, Add through its sheet with a refused name first, Discard
    func accounts(_ window: NSWindow) async {
        app.mainWindow.select(.accounts)
        await wait("Accounts lists testuser with its messages") { text(in: window.contentView!).contains { $0.contains("message") } }
        guard let add = views(NSButton.self, in: window.contentView!).first(where: { $0.title == Words.add }) else {
            check(false, "Accounts has Add")
            return
        }
        add.performClick(nil)
        await wait("Add opens a sheet") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet else { return }
        let fields = views(NSTextField.self, in: sheet.contentView!).filter(\.isEditable)
        let ok = views(NSButton.self, in: sheet.contentView!).first { $0.title == "Add" }
        check(ok?.isEnabled == false, "Add is disabled until the name is valid")
        func typed(_ field: NSTextField?, _ text: String) {
            field?.stringValue = text
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        }
        typed(fields.first, "testuser")
        typed(fields.last, "secret")
        check(ok?.isEnabled == true, "a valid name enables Add")
        ok?.performClick(nil)
        let taken = Words.accountExists.replacingOccurrences(of: "{name}", with: "testuser")
        await wait("a name that is taken is refused in the sheet") { text(in: sheet.contentView!).contains(taken) }
        check(ok?.isEnabled == false, "Add stays disabled while the sheet shows why")
        await shot(sheet, "mac-light-accounts-sheet")
        typed(fields.first, "alice@example.com")
        ok?.performClick(nil)
        await wait("OK adds the account to the draft") { (app.state.value("users") as? [[String: Any]])?.count == 2 && window.attachedSheet == nil }
        await wait("the list shows it") { text(in: window.contentView!).contains("alice@example.com") }
        check(
            text(in: window.contentView!).contains { $0.hasPrefix("Password secret") && $0.hasSuffix("after the restart") },
            "the new account comes with the restart")
        check(
            !text(in: window.contentView!).contains { $0.hasPrefix("Password testpass") && $0.hasSuffix("after the restart") },
            "a saved account says nothing of the restart")
        await shot(window, "mac-light-accounts-changed")
        // with two accounts the Overview's Account group picks whose user name and password show
        app.mainWindow.select(.overview)
        await wait("the Overview has the account picker") { accountPicker(window) != nil }
        if let picker = accountPicker(window) {
            picker.selectItem(withTitle: "alice@example.com")
            if let action = picker.action { NSApp.sendAction(action, to: picker.target, from: picker) }
            await wait("the picker shows alice's user name") {
                text(in: window.contentView!).contains("alice@example.com") && app.overviewAccount == "alice@example.com"
            }
            await shot(window, "mac-light-overview-accounts")
        }
        app.discardChanges()
        await wait("one account has no picker") { accountPicker(window) == nil }
        check(app.overviewAccount == nil, "the removed account falls back to the first one")
    }

    /// The Overview's Account picker, nil while there is one account
    func accountPicker(_ window: NSWindow) -> NSPopUpButton? {
        views(NSPopUpButton.self, in: window.contentView!).first { $0.accessibilityLabel() == "Account" }
    }

    /// Connections: a real IMAP client logs in and out, its session and its lines show
    func connections(_ window: NSWindow) async {
        app.mainWindow.select(.connections)
        let port = app.state.status["imapPort"] as? Int ?? 0
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["127.0.0.1", String(port)]
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = FileHandle.nullDevice
        try? client.run()
        try? input.fileHandleForWriting.write(contentsOf: Data("a LOGIN testuser testpass\r\nb SELECT INBOX\r\n".utf8))
        await wait("the session shows with its user") { text(in: window.contentView!).contains("testuser") }
        await wait("the log shows the client's LOGIN") {
            views(NSTextView.self, in: window.contentView!).contains { $0.string.contains("C: a LOGIN testuser testpass") }
        }
        if let table = views(NSTableView.self, in: window.contentView!).first {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        let toolbar = { window.toolbar?.items.map(\.label) ?? [] }
        check(toolbar().contains("Disconnect") && toolbar().contains("Clear closed"), "the session's actions are in the toolbar")
        await wait("Disconnect is enabled for the open session") { window.toolbar?.items.first { $0.label == "Disconnect" }?.isEnabled == true }
        await shot(window, "mac-light-connections-session")
        try? input.fileHandleForWriting.write(contentsOf: Data("c LOGOUT\r\n".utf8))
        await wait("the session closes") { text(in: window.contentView!).contains("Closed") }
        app.mainWindow.select(.client)
        check(!toolbar().contains("Disconnect"), "the toolbar leaves the actions to Connections")
        app.mainWindow.select(.connections)
        client.terminate()
    }

    /// Client: connect to the app's own IMAP preset, a command and its answer, STARTTLS, disconnect
    func client(_ window: NSWindow) async {
        app.mainWindow.select(.client)
        // the session's text view, not the field editor of a focused field
        let session = { self.views(NSTextView.self, in: window.contentView!).first { !$0.isFieldEditor }?.string ?? "" }
        let port = String(app.state.status["imapPort"] as? Int ?? -1)
        // the port field itself, the sidebar shows the port too
        await wait("the IMAP preset fills host and port") {
            views(NSTextField.self, in: window.contentView!).contains { $0.accessibilityLabel() == "Port" && $0.stringValue == port }
        }
        check(views(NSButton.self, in: window.contentView!).first { $0.title == "Connect" }?.keyEquivalent == "\r", "Connect is the default button")
        check(session() == Words.clientEmpty, "an empty session says what to do")
        views(NSButton.self, in: window.contentView!).first { $0.title == "Connect" }?.performClick(nil)
        await wait("the server greets the client") { session().contains("S: * OK") }
        guard let command = views(NSTextField.self, in: window.contentView!).first(where: { $0.accessibilityLabel() == "Command" }) else {
            check(false, "Client has a command line")
            return
        }
        command.stringValue = "a CAPABILITY"
        views(NSButton.self, in: window.contentView!).first { $0.title == "Send" }?.performClick(nil)
        await wait("the command and its answer show") { session().contains("C: a CAPABILITY") && session().contains("S: a OK") }
        command.stringValue = "b STARTTLS"
        views(NSButton.self, in: window.contentView!).first { $0.title == "Send" }?.performClick(nil)
        await wait("STARTTLS upgrades the connection") { text(in: window.contentView!).contains { $0.hasSuffix("with TLS") } }
        await shot(window, "mac-light-client-session")
        views(NSButton.self, in: window.contentView!).first { $0.title == "Disconnect" }?.performClick(nil)
        await wait("Disconnect closes it") { text(in: window.contentView!).contains("Not connected") }
    }

    /// Sends a message to the app's SMTP server one command at a time, each after the server answered the one before:
    /// without a login it is incoming mail for the INBOX, with one (after STARTTLS, through openssl) it goes to the
    /// Outbox like mail a client sent
    func deliver(subject: String, html: String, login: Bool = false, recipients: [String] = ["testuser@example.com"]) async {
        let port = app.state.status["smtpPort"] as? Int ?? 0
        let client = Process()
        if login {
            client.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            client.arguments = ["s_client", "-starttls", "smtp", "-connect", "127.0.0.1:\(port)", "-quiet"]
        } else {
            client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            client.arguments = ["127.0.0.1", String(port)]
        }
        let input = Pipe()
        let output = Pipe()
        let replies = SMTPReplies()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // the end of the output: no more calls
            if data.isEmpty { handle.readabilityHandler = nil } else { replies.add(data) }
        }
        client.standardInput = input
        client.standardOutput = output
        client.standardError = output
        do {
            try client.run()
        } catch {
            check(false, "the SMTP client runs")
            return
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let message = [
            "From: Picture Sender <sender@example.com>", "To: Test User <testuser@example.com>", "Subject: \(subject)",
            // a long header, so Source shows how a wrapped line goes on
            "X-Test-Note: " + String(repeating: "a line longer than the pane wraps under itself after the marker, ", count: 3),
            "Date: \(date.string(from: Date()))", "MIME-Version: 1.0", "Content-Type: text/html; charset=utf-8", "", html, ".",
        ].joined(separator: "\r\n")
        let auth = Data("\0testuser\0testpass".utf8).base64EncodedString()
        // lowercase, so openssl never reads a line as one of its own commands
        let commands =
            ["ehlo test.example.com"] + (login ? ["auth plain \(auth)"] : []) + ["mail from:<sender@example.com>"]
            + recipients.map { "rcpt to:<\($0)>" } + ["data", message, "quit"]
        // openssl answers the greeting and the STARTTLS itself and shows neither; nc shows the greeting
        var expected = login ? 0 : 1
        for line in commands {
            await wait("the SMTP server answered (\(expected))", timeout: 10) { replies.count >= expected }
            // a client that went away fails the steps after, not the test process
            try? input.fileHandleForWriting.write(contentsOf: Data((line + "\r\n").utf8))
            expected += 1
        }
        await wait("the SMTP server said goodbye", timeout: 10) { replies.count >= expected }
        output.fileHandleForReading.readabilityHandler = nil
        client.terminate()
    }

    /// Messages: the welcome message in the INBOX and its preview, mail from SMTP with its pictures blocked until Show
    /// pictures, a flag set from the list, Delete to the Trash, a new folder, New message
    func messages(_ window: NSWindow) async {
        app.setPreferences(["appearance": "light"])
        await wait("the appearance is light") { app.state.appearance == .light }
        // the panes at their first widths, whatever an earlier run left
        for key in ["MessagesFoldersWidth", "MessagesListWidth", "MessagesListHeight"] { UserDefaults.standard.removeObject(forKey: key) }
        app.mainWindow.select(.messages)
        guard let view = app.mainWindow.fullSection as? MessagesView else {
            check(false, "Messages fills the section")
            return
        }
        let welcome = "Welcome to ImapKit Desktop"
        func row(_ subject: String) -> Int? { view.rows.firstIndex { $0.subject == subject } }
        func open(_ subject: String) async {
            guard let index = row(subject) else {
                check(false, "the list has \(subject)")
                return
            }
            if view.selectedUids == [view.rows[index].uid], view.reader.subjectLabel.stringValue == subject {
                check(true, "\(subject) is open")
                return
            }
            let loads = view.reader.preview.finishedLoads
            view.table.selectRowIndexes([index], byExtendingSelection: false)
            await wait("the preview loads \(subject)") { view.reader.preview.finishedLoads > loads && view.reader.subjectLabel.stringValue == subject }
            // the web view is faded in after its load finishes, so the check waits for it rather than reading it at once
            await wait("the preview shows \(subject) once it loaded", timeout: 5) { view.reader.preview.webView.alphaValue == 1 }
        }
        await wait("the INBOX shows the welcome message") { row(welcome) != nil }
        check(view.folders.numberOfRows >= 7, "the folder list has the mailboxes and the Outbox")
        // the default window leaves the middle tier: the folders fold into the picker over the list
        await wait("the folders fold into the picker at 1040 points") { view.layout.tier == .middle && !view.picker.isHidden }
        check(view.picker.title.hasPrefix("testuser \u{00B7} Inbox"), "the picker says testuser \u{00B7} Inbox")
        let listWidth = { view.table.enclosingScrollView?.superview?.frame.width ?? 0 }
        await wait("the list is 300 points in the middle tier") { abs(listWidth() - 300) < 2 }
        let toolbar = window.toolbar?.items.map(\.label) ?? []
        check(toolbar.contains("New message") && toolbar.contains("Import .eml files"), "New message and Import are in the window's toolbar")
        await open(welcome)
        await wait("opening the message marks it read") { row(welcome).map { view.rows[$0].seen } == true }
        check(view.reader.remoteBar.isHidden, "a message without remote pictures has no bar")
        check(abs(view.reader.headerGap - 16) < 1, "the header keeps 16 points under its last line beside the list")
        check(window.firstResponder === view.table, "the list has the keys with a message open (mac-light-messages-reading)")
        await shot(window, "mac-light-messages-reading")

        let remote = "Remote pictures"
        await deliver(
            subject: remote, html: "<p>A picture from the internet:</p><p><img src=\"https://example.com/x.png\" alt=\"x\" width=\"64\" height=\"64\"></p>")
        await wait("mail from SMTP shows in the list") { row(remote) != nil }
        await open(remote)
        check(!view.reader.remoteBar.isHidden, "the bar says pictures from the internet are blocked")
        await shot(window, "mac-light-messages-remote")
        let loads = view.reader.preview.finishedLoads
        view.reader.remoteBar.button.performClick(nil)
        await wait("Show pictures loads the message again without the bar") { view.reader.remoteBar.isHidden && view.reader.preview.finishedLoads > loads }

        // the flag of a row, clicked in the list
        if let index = row(welcome), let cell = view.table.view(atColumn: 0, row: index, makeIfNecessary: true) as? MessageRowView {
            cell.flagButton.performClick(nil)
            await wait("the flag of the list flags the message") { row(welcome).map { view.rows[$0].flagged } == true }
        } else {
            check(false, "the list has a flag button")
        }

        // several selected messages keep the actions that apply to them all, and the pane says how many
        view.table.selectRowIndexes(IndexSet(integersIn: 0..<view.rows.count), byExtendingSelection: false)
        await wait("the reading pane says how many messages are selected") {
            view.reader.emptyLabel.stringValue == "\(view.rows.count) messages selected" && !view.reader.emptyLabel.isHidden
        }
        let multi = ["read", "flag", "move", "delete"].compactMap { view.actionButtons[$0] }
        check(
            multi.count == 4 && multi.allSatisfy { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor },
            "read, flag, move and delete stay available for several messages")
        check(view.reader.modeSwitcher.isHiddenOrHasHiddenAncestor, "the switcher is for one open message")
        await shot(window, "mac-light-messages-multi")

        // the sidecar sorts the list: by subject from Z (the newest message is not the last name), then back to the
        // newest first
        view.sort(by: .subject, ascending: false)
        await wait("the list sorts by subject") {
            let subjects = view.rows.map(\.subject)
            return subjects.count > 1 && subjects == subjects.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedDescending }
        }
        view.sort(by: .date, ascending: false)
        await wait("the list sorts newest first") {
            let dates = view.rows.compactMap(\.received)
            return dates.count > 1 && dates == dates.sorted(by: >)
        }

        if let index = row(remote) {
            view.table.selectRowIndexes([index], byExtendingSelection: false)
            view.deleteSelected()
            await wait("Delete takes the message out of the INBOX") { row(remote) == nil }
            let trash = (try? await app.sidecar.call("messages", ["path": "Trash"])) as? [[String: Any]] ?? []
            check(trash.contains { $0["subject"] as? String == remote }, "the deleted message is in the Trash")
        }

        // a client logs in and sends: the Outbox keeps it with its SMTP envelope, the Bcc recipient only there
        let sent = "Sent by a client"
        await deliver(subject: sent, html: "<p>Hello from the client under test.</p>", login: true, recipients: ["testuser@example.com", "hidden@example.com"])
        view.openFolder(outboxPath)
        await wait("the Outbox shows the sent message") { row(sent) != nil }
        await open(sent)
        check(text(in: view.reader.view).contains("RCPT TO: testuser@example.com, hidden@example.com"), "the header shows the SMTP envelope with the Bcc")
        check(text(in: view.reader.view).contains("Logged in as: testuser"), "the header shows who logged in")
        await shot(window, "mac-light-messages-outbox")
        // Source and Structure switch the reading pane, no sheet
        let sourceLoads = view.reader.sourcePreview.finishedLoads
        view.showSource()
        await wait("Source shows in the reading pane") {
            view.reader.mode == .source && !view.reader.sourcePreview.view.isHidden && view.reader.sourcePreview.finishedLoads > sourceLoads
        }
        check(window.attachedSheet == nil, "Source opens no sheet")
        check(view.reader.modeSwitcher.selectedSegment == ReaderMode.source.rawValue, "the switcher says Source")
        await shot(window, "mac-light-messages-source")
        view.showStructure()
        let structure = view.reader.structure
        await wait("Structure shows in the reading pane") {
            view.reader.mode == .structure && !structure.view.isHidden && structure.outline.table.numberOfRows > 0
        }
        check(structure.document?.nodes.contains { $0.type == "text/html" } == true, "the parts list the HTML part")
        check(
            views(NSButton.self, in: structure.view).contains { $0.accessibilityLabel() == Words.copyBodystructure && !$0.isHidden },
            "Copy BODYSTRUCTURE is in the editor's bar")
        await shot(window, "mac-light-messages-structure")
        structure.setMode(.headers)
        await wait("Headers lists the header fields") { text(in: structure.view).contains("Subject") }
        structure.setMode(.outline)
        view.reader.setMode(.message)
        await wait("Message shows the message again") { view.reader.mode == .message && !view.reader.preview.view.isHidden }
        view.openFolder("INBOX")
        await wait("back in the INBOX") { row(welcome) != nil }

        view.newFolder(parent: nil)
        await wait("New folder asks for a name") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet {
            views(NSTextField.self, in: sheet.contentView!).first(where: \.isEditable)?.stringValue = "Test results"
            views(NSButton.self, in: sheet.contentView!).first { $0.title == "Create" }?.performClick(nil)
            await wait("the new folder shows in the folder list") { view.mailboxes.contains { $0.path == "Test results" } }
            // the picker opens the folders with the new one
            view.picker.performClick(nil)
            await wait("the picker shows the folders") { text(in: view.folders).contains("Test results") && view.folders.window != nil }
            await shot(window, "mac-light-messages-picker")
            if let clip = view.folders.enclosingScrollView?.contentView {
                // the last folder shows whole, with no more than about 8 points under it
                let last = view.folders.rect(ofRow: view.folders.numberOfRows - 1)
                let below = clip.documentVisibleRect.maxY - last.maxY
                check(below >= 0 && below <= 12, "the picker ends under its last folder (\(Int(below)) points under it)")
            }
            NSApp.keyWindow?.close()
            window.makeKeyAndOrderFront(nil)
        }

        view.compose()
        await wait("New message opens a sheet") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet {
            let fields = views(NSTextField.self, in: sheet.contentView!).filter(\.isEditable)
            check(fields.first?.stringValue == "testuser@imapkit.local", "From is the account's address")
            fields.first { $0.accessibilityLabel() == "To" }?.stringValue = "Alice Example <alice@example.com>"
            fields.first { $0.accessibilityLabel() == "Subject" }?.stringValue = "Notes from the test"
            sheet.makeFirstResponder(nil)
            views(NSTextView.self, in: sheet.contentView!).first { !$0.isFieldEditor }?.string = "The client showed every folder.\n\nThanks"
            await shot(sheet, "mac-light-messages-compose")
            views(NSButton.self, in: sheet.contentView!).first { $0.title == "Add message" }?.performClick(nil)
            await wait("the new message shows in the list") { row("Notes from the test") != nil }
        }

        await open(welcome)
        app.setPreferences(["appearance": "dark"])
        await wait("the window is dark") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
        check(window.firstResponder === view.table, "the list has the keys with a message open (mac-dark-messages-reading)")
        await shot(window, "mac-dark-messages-reading")
        app.setPreferences(["appearance": "light"])
        await wait("the window is light again") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
        await layouts(window, view)
    }

    /// Messages at three widths, in focus mode and with the reading pane under the list
    func layouts(_ window: NSWindow, _ view: MessagesView) async {
        // focus on message: the reading pane over the section, the way back and the place in the list
        view.toggleFocus()
        await wait("focus mode gives the message the section") { view.layout.focus && view.reader.view.frame.width >= view.view.frame.width - 2 }
        check(text(in: view.reader.view).contains { $0.contains(" of \(view.rows.count)") }, "the bar says which message of how many")
        check(text(in: view.reader.view).contains { $0.contains("mock@imapkit.local") }, "the header shows the sender's address")
        check(abs(app.mainWindow.sidebar.view.frame.width - 220) < 2, "focus mode leaves the sidebar at 220 points")
        check(abs(view.reader.headerGap - 16) < 1, "the header keeps 16 points under its last line in focus mode")
        // the keys are the message's, not the sidebar's: Up and Down step through the list
        let responder = window.firstResponder as? NSView
        check(
            responder?.isDescendant(of: app.mainWindow.sidebar.view) != true && responder?.isDescendant(of: view.reader.view) == true,
            "focus mode gives the keys to the reading pane")
        func press(_ keyCode: UInt16) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: keyCode)!
            NSApp.sendEvent(event)
        }
        let focused = view.selectedUids.first
        let focusedIndex = focused.flatMap { uid in view.rows.firstIndex { $0.uid == uid } } ?? 0
        let stepKey: UInt16 = focusedIndex > 0 ? 126 : 125
        press(stepKey)
        await wait("an arrow key steps to another message in focus mode") { view.selectedUids.first != focused && view.layout.focus }
        press(stepKey == 126 ? 125 : 126)
        await wait("the other arrow key steps back") { view.selectedUids.first == focused }
        check(app.mainWindow.selectedSection == .messages, "the arrow keys leave the section as it is")
        let step = { (label: String) in self.views(NSButton.self, in: view.reader.view).first { $0.accessibilityLabel() == label }?.isEnabled }
        let index = view.selectedUids.first.flatMap { uid in view.rows.firstIndex { $0.uid == uid } } ?? -1
        check(
            step("Previous message") == (index > 0) && step("Next message") == (index < view.rows.count - 1),
            "focus mode steps only within the list (\(index + 1) of \(view.rows.count))")
        await shot(window, "mac-light-messages-focus")
        press(53)
        await wait("Esc leaves focus mode") { !view.layout.focus }
        check(window.firstResponder === view.table, "Esc gives the keys back to the list")

        // the reading pane under the list
        app.setPreferences(["readingPane": "bottom"])
        await wait("Reading pane Bottom puts it under the list") {
            view.layout.readingPane == .bottom && view.reader.view.frame.minY != view.table.enclosingScrollView!.frame.minY
        }
        await shot(window, "mac-light-messages-bottom")
        app.setPreferences(["readingPane": "right"])
        await wait("Reading pane Right puts it back") { view.layout.readingPane == .right }

        // wide: three panes
        window.setContentSize(NSSize(width: 1440, height: 900))
        await wait("a wide window shows three panes") { view.layout.tier == .wide && view.layout.foldersInPane && view.picker.isHidden }
        let foldersWidth = view.folders.enclosingScrollView?.superview?.frame.width ?? 0
        check(
            abs(foldersWidth - MessagesLayoutMetrics.foldersWidth) < 12,
            "the folders are \(Int(MessagesLayoutMetrics.foldersWidth)) points wide the first time (\(Int(foldersWidth)))")
        await shot(window, "mac-light-messages-wide")
        // narrow: the sidebar folds away, the folders are in the picker
        window.setContentSize(NSSize(width: 760, height: 600))
        await wait("a narrow window folds the sidebar") { !app.mainWindow.sidebarShown }
        await wait("760 points keep the picker over the list") { view.layout.tier == .middle && !view.picker.isHidden }
        await wait("the list stays 300 points at 760") { abs((view.table.enclosingScrollView?.superview?.frame.width ?? 0) - 300) < 2 }
        await shot(window, "mac-light-narrow-messages")
        // focus mode in the narrow window keeps the folded sidebar folded
        view.toggleFocus()
        await wait("focus mode at 760 points") { view.layout.focus }
        check(!app.mainWindow.sidebarShown, "the sidebar stays folded in focus mode at 760 points")
        await shot(window, "mac-light-narrow-messages-focus")
        view.goBack()
        await wait("back from focus mode at 760 points") { !view.layout.focus }
        // with the sidebar shown by hand the section is narrower still: one pane at a time
        if let toggle = window.toolbar?.items.first(where: { $0.itemIdentifier == .toggleSidebar }) {
            _ = window.contentViewController?.tryToPerform(toggle.action ?? #selector(NSSplitViewController.toggleSidebar(_:)), with: toggle)
        }
        await wait("a narrow section shows the list alone") { view.layout.tier == .narrow && !view.reader.view.isDescendant(of: view.view) }
        view.table.selectRowIndexes([0], byExtendingSelection: false)
        if let index = view.rows.firstIndex(where: { $0.subject == "Welcome to ImapKit Desktop" }) {
            view.table.selectRowIndexes([index], byExtendingSelection: false)
        }
        view.table.window?.makeFirstResponder(view.table)
        view.table.keyDown(
            with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        await wait("Return opens the message with a way back") {
            view.layout.narrowReader && view.reader.view.isDescendant(of: view.view) && view.reader.backButton.title.hasPrefix("\u{2039}")
        }
        await shot(window, "mac-light-narrow-messages-reader")
        view.goBack()
        await wait("the way back shows the list") { !view.layout.narrowReader }
        window.setContentSize(NSSize(width: 1040, height: 700))
        await wait("the window is back at 1040 points") { abs(window.frame.width - 1040) < 2 }
        if !app.mainWindow.sidebarShown, let toggle = window.toolbar?.items.first(where: { $0.itemIdentifier == .toggleSidebar }) {
            _ = window.contentViewController?.tryToPerform(toggle.action ?? #selector(NSSplitViewController.toggleSidebar(_:)), with: toggle)
        }
        await wait("the sidebar shows at 1040 points") { app.mainWindow.sidebarShown }
    }

    /// The window grows to 1600 points and its content with it, narrows until the sidebar collapses, and the toolbar's
    /// sidebar button and View > Show Sidebar bring the sidebar back
    func resizing(_ window: NSWindow) async {
        app.mainWindow.select(.overview)
        window.setContentSize(NSSize(width: 1600, height: 700))
        await wait("the window grows to 1600 points") { abs(window.frame.width - 1600) < 2 }
        await wait("the window shows the section at its width") { window.contentView!.frame.width >= 1598 }
        await wait("the section follows the window's width") {
            let section = window.contentViewController?.children.last?.view.frame.width ?? 0
            let sidebar = app.mainWindow.sidebarShown ? app.mainWindow.sidebar.view.frame.width : 0
            // the divider between them takes a few points
            return section + sidebar >= 1588
        }
        await shot(window, "mac-light-wide")
        app.mainWindow.select(.connections)
        await wait("Connections fills the wide window") {
            (app.mainWindow.fullSection?.view.frame.width ?? 0) >= 1600 - app.mainWindow.sidebar.view.frame.width - 40
        }
        app.mainWindow.select(.overview)

        let toggle = window.toolbar?.items.first { $0.itemIdentifier == .toggleSidebar }
        check(toggle != nil, "the toolbar has the sidebar button")
        let menuItem = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.action == #selector(NSSplitViewController.toggleSidebar(_:)) }
        // the View menu checks its item as it does when it opens
        let validate = { (item: NSMenuItem?) in
            _ = item.map { (window.contentViewController as? NSSplitViewController)?.validateUserInterfaceItem($0) }
        }
        // the button's action goes up the responder chain to the split view controller, as a click sends it
        let click = { (toggle: NSToolbarItem) in
            _ = window.contentViewController?.tryToPerform(toggle.action ?? #selector(NSSplitViewController.toggleSidebar(_:)), with: toggle)
        }
        if let toggle {
            click(toggle)
            // until the animation is over, its end would undo a quick second click
            await wait("the sidebar button hides the sidebar") { !app.mainWindow.sidebarShown && app.mainWindow.sidebar.view.isHiddenOrHasHiddenAncestor }
            validate(menuItem)
            check(menuItem?.title == "Show Sidebar", "View says Show Sidebar while it is hidden")
            click(toggle)
            await wait("the sidebar button shows it again") { app.mainWindow.sidebarShown && !app.mainWindow.sidebar.view.isHiddenOrHasHiddenAncestor }
            validate(menuItem)
            check(menuItem?.title == "Hide Sidebar", "View says Hide Sidebar while it shows")
        }
        window.setContentSize(NSSize(width: 1040, height: 700))
        await wait("the window is back at its usual size") { abs(window.frame.width - 1040) < 2 }
        await shot(window, "mac-light-sidebar-back")
        check(app.mainWindow.sidebarShown, "the sidebar stays shown")
        // with the sidebar hidden the line under the title starts at the title
        if let toggle {
            click(toggle)
            await wait("the sidebar hides for the title picture") { !app.mainWindow.sidebarShown && app.mainWindow.sidebar.view.isHiddenOrHasHiddenAncestor }
            await shot(window, "mac-light-sidebar-hidden")
            // F6 skips the hidden sidebar
            app.mainWindow.toggleFocus()
            app.mainWindow.toggleFocus()
            check(
                (window.firstResponder as? NSView)?.isDescendant(of: app.mainWindow.sidebar.view) != true && window.firstResponder is NSView,
                "F6 skips the hidden sidebar")
            click(toggle)
            await wait("the sidebar shows again") { app.mainWindow.sidebarShown && !app.mainWindow.sidebar.view.isHiddenOrHasHiddenAncestor }
        }
    }

    /// A key as the user presses it, to a responder
    func press(_ keyCode: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], to responder: NSResponder, in window: NSWindow) {
        // the arrows carry their function key characters, as AppKit's own keys do
        let arrows: [UInt16: Int] = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey, 125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey]
        let characters = arrows[keyCode].flatMap(UnicodeScalar.init).map { String(Character($0)) } ?? characters
        let flags = arrows[keyCode] == nil ? modifiers : modifiers.union([.function, .numericPad])
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
        else { return }
        if modifiers.contains(.command) {
            _ = (responder as? NSView)?.window?.contentView?.performKeyEquivalent(with: event)
        } else {
            responder.keyDown(with: event)
        }
    }

    /// The Structure editor with the sample messages (shell/fixtures/structure): Outline and Wire, the hints, folding,
    /// the inspector's Raw and Decoded content, the filter, a problem, the links with Message and the keys
    func structureEditor(_ window: NSWindow) async {
        app.setPreferences(["appearance": "light"])
        await wait("the appearance is light") { app.state.appearance == .light }
        window.setContentSize(NSSize(width: 1440, height: 900))
        app.mainWindow.select(.messages)
        guard let view = app.mainWindow.fullSection as? MessagesView else { return check(false, "Messages fills the section") }
        await wait("a wide window shows three panes") { view.layout.tier == .wide }
        let structure = view.reader.structure
        let inspector = structure.inspector
        func row(_ subject: String) -> Int? { view.rows.firstIndex { $0.subject == subject } }
        func open(_ subject: String) async {
            guard let index = row(subject) else { return check(false, "the list has \(subject)") }
            view.table.selectRowIndexes([index], byExtendingSelection: false)
            await wait("\(subject) opens") { view.reader.subjectLabel.stringValue == subject }
        }
        func node(_ part: String) -> Int? { structure.document?.nodes.first { $0.part == part }?.index }
        func structureOf(_ subject: String, parts: Int) async {
            await open(subject)
            view.showStructure()
            await wait("Structure shows the \(parts) parts of \(subject)") {
                structure.document?.nodes.count == parts && structure.outline.rows.count >= parts && view.reader.subjectLabel.stringValue == subject
            }
        }
        func send(_ control: NSControl) { NSApp.sendAction(control.action!, to: control.target, from: control) }
        func pasteboard() -> String { NSPasteboard.general.string(forType: .string) ?? "" }

        // the samples into a folder of their own, as Import sample messages on its menu does
        _ = try? await app.sidecar.call("createMailbox", ["name": "Samples", "parent": NSNull()])
        await wait("the Samples folder shows") { view.mailboxes.contains { $0.path == "Samples" } }
        view.importSamples(into: "Samples")
        view.openFolder("Samples")
        await wait("Import sample messages adds the samples") { view.rows.count >= 13 }

        // mixed > alternative > related: the inline image, the inspector, Raw and Decoded
        await structureOf("Invoice with a logo", parts: 7)
        check(structure.mode == .outline && structure.selected == 0, "Outline opens with the message selected")
        guard let logo = node("1.2.2"), let html = node("1.2.1"), let related = node("1.2") else { return check(false, "the parts of the invoice") }
        structure.select(logo)
        let logoRow = structure.outline.rows.firstIndex(of: .part(logo)) ?? -1
        check(
            structure.outline.table.view(atColumn: 0, row: logoRow, makeIfNecessary: true)?.accessibilityLabel()
                == "1.2.2, image/png, inline, logo.png, 96 bytes, base64", "VoiceOver reads the row as number, type, disposition, name, size, encoding")
        check(view.reader.markedAttachment == "logo.png", "the inline image's button is marked in Message")
        structure.closeInspector()
        await wait("a closed inspector gives its place to the parts") {
            !structure.inspectorShowing && structure.view.bounds.height - structure.outline.scroll.frame.height < 60
        }
        await shot(window, "mac-light-structure-outline")
        window.makeFirstResponder(structure.outline.table)
        press(36, "\r", to: structure.outline.table, in: window)
        await wait("Return opens the inspector with the decoded picture") {
            !inspector.view.isHidden && inspector.kind == "image" && inspector.imageView.image != nil
        }
        check(inspector.info.stringValue.contains("1 \u{00D7} 1 px"), "the inspector says the picture's size")
        await shot(window, "mac-light-structure-inspector")
        inspector.rawDecoded.selectedSegment = 0
        send(inspector.rawDecoded)
        await wait("Raw shows the part as BODY gives it") { inspector.kind == "text" && inspector.text.string.hasPrefix("iVBOR") }
        structure.select(html)
        inspector.rawDecoded.selectedSegment = 1
        send(inspector.rawDecoded)
        await wait("Decoded shows the HTML part as text, not rendered") { inspector.kind == "text" && inspector.text.string.contains("cid:logo@example.com") }
        check(inspector.shown?.section == "1.2.1", "the content shown is the selected part's")
        check(inspector.fetchRow.arrangedSubviews.count == 2 && !inspector.command.stringValue.isEmpty, "the inspector has the FETCH names and the command")

        // the keys: Up and Down, Left and Right fold, Mod+C copies the part's slice
        window.makeFirstResponder(structure.outline.table)
        press(126, "", to: structure.outline.table, in: window)
        check(structure.selected == related, "Up goes to the part before")
        press(123, "", to: structure.outline.table, in: window)
        check(structure.folded.contains(related) && !structure.outline.rows.contains(.part(logo)), "Left folds the multipart")
        press(124, "", to: structure.outline.table, in: window)
        check(!structure.folded.contains(related) && structure.outline.rows.contains(.part(logo)), "Right unfolds it")
        structure.outline.table.copy(nil)
        check(pasteboard() == structure.document?.nodes[related].wire, "Copy takes the part's slice of the BODYSTRUCTURE")
        structure.setAllFolded(true)
        check(structure.outline.rows.count == 3, "Collapse all leaves the top parts")
        structure.setAllFolded(false)
        check(structure.outline.rows.count == 7, "Expand all shows every part")

        // the filter, Mod+F
        press(3, "f", .command, to: structure.outline.table, in: window)
        await wait("Mod+F shows the filter") { window.firstResponder is NSText && structure.filterActive }
        structure.filterField.stringValue = "logo"
        send(structure.filterField)
        check(structure.outline.rows.contains(.part(logo)) && !structure.outline.rows.contains(.part(html)), "the filter finds the part by its file name")
        structure.showFilter(false)
        check(structure.outline.rows.count == 7, "closing the filter shows every part")

        // Wire: Mod+2, the hints, Copy without them
        press(19, "2", .command, to: structure.outline.table, in: window)
        await wait("Mod+2 shows Wire") { structure.mode == .wire && structure.wire.textView.string.contains("size: 96") }
        structure.select(logo)
        await pause(0.3)
        // the selected part's span is an accent bar in the gutter, over both of its wrapped lines
        let ruler = structure.wire.ruler
        if let span = ruler.span(of: logo), let rep = ruler.bitmapImageRepForCachingDisplay(in: ruler.bounds) {
            ruler.cacheDisplay(in: ruler.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / ruler.bounds.width
            let pixel = rep.colorAt(x: Int(span.midX * scale), y: Int(span.midY * scale))?.usingColorSpace(.sRGB)
            var accent: NSColor?
            ruler.effectiveAppearance.performAsCurrentDrawingAppearance { accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) }
            // the accent's hue, strongly colored: not the separator's gray nor the background (the picture's color space and
            // the display's own adjustments shift the exact components)
            var near = false
            if let pixel, let accent {
                near = pixel.saturationComponent > 0.4 && abs(pixel.hueComponent - accent.hueComponent) < 0.06
            }
            check(
                span.height > 20 && near,
                "the selected part's lines have the accent bar in the gutter"
                    + (span.height > 20 && near ? "" : ": span \(span), pixel \(String(describing: pixel)), accent \(String(describing: accent))"))
        } else {
            check(false, "the selected part has a span in the gutter")
        }
        await shot(window, "mac-light-structure-wire")
        // a folded multipart keeps its opening and closing lines, an ellipsis between; folding away the selected part
        // selects the folded part, and the inspector follows it
        structure.select(logo)
        structure.setFolded(related, true)
        check(
            structure.selected == related && structure.inspector.title.stringValue.hasPrefix("1.2 "),
            "a fold that hides the selected part selects the folded part, the inspector follows")
        check(
            structure.wire.textView.string.contains("\"RELATED\"") && !structure.wire.textView.string.contains("\"HTML\""),
            "Wire shows a folded part's opening and closing lines only")
        await pause(0.3)
        await shot(window, "mac-light-structure-wire-folded")
        structure.setFolded(related, false)
        check(structure.wire.textView.string.contains("\"HTML\""), "unfolding shows the part's lines again")
        check(structure.selected == related, "unfolding leaves the selection on the folded part")
        structure.select(logo)
        structure.wire.textView.setSelectedRange(NSRange(location: 0, length: (structure.wire.textView.string as NSString).length))
        structure.wire.textView.copy(nil)
        check(!pasteboard().contains("size:") && pasteboard().contains("\"IMAGE\" \"PNG\""), "Copy in Wire leaves the hints out")
        structure.hintsToggle.performClick(nil)
        check(!structure.wire.textView.string.contains("size:"), "Hints off shows the plain list")
        structure.hintsToggle.performClick(nil)
        check(structure.wire.textView.string.contains("size: 96"), "Hints on again")
        window.makeFirstResponder(structure.wire.textView)
        press(18, "1", .command, to: structure.wire.textView, in: window)
        check(structure.mode == .outline, "Mod+1 shows Outline")

        // from Message to Structure: an attachment's part
        view.reader.setMode(.message)
        let chip = views(NSButton.self, in: view.reader.view).first { $0.title.hasPrefix("invoice.pdf") }
        let item = chip?.menu?.items.first { $0.title == Words.showInStructure }
        check(item != nil, "an attachment's menu has Show in Structure")
        if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        await wait("Show in Structure selects the attachment's part") { view.reader.mode == .structure && structure.selectedNode?.part == "2" }

        // another message never shows the content of the last one's part
        structure.select(0)
        structure.openInspector()
        await wait("the message's TEXT shows") { inspector.shown?.section == "TEXT" && inspector.text.string.contains("invoice.pdf") }

        // a problem: the count in the bar, the problems list, its words in the inspector
        await structureOf("A cid reference nothing matches", parts: 5)
        await wait("the inspector shows the new message's part, not the last one's") {
            inspector.shown?.section == structure.selectedNode?.section && !inspector.text.string.isEmpty && !inspector.text.string.contains("invoice.pdf")
        }
        check(structure.problemsButton.title == "2 warnings, 1 info", "the bar counts the problems")
        structure.problemsButton.performClick(nil)
        await wait("the count opens the problems list") { structure.problemsShown && structure.problemsList.arrangedSubviews.count == 3 }
        await pause(0.3)
        await shot(window, "mac-light-structure-problems")
        (structure.problemsList.arrangedSubviews.first as? NSButton)?.performClick(nil)
        check(structure.selectedNode?.problems.isEmpty == false, "a problem's row selects its part")
        structure.openInspector()
        await wait("the inspector lists the problem") { text(in: inspector.view).contains { $0.contains("cid: reference that no part matches") } }

        // the forward chain: the envelopes, folded until opened
        await structureOf("Fwd: Fwd: Fwd: The original", parts: 10)
        guard let forwarded = node("2") else { return check(false, "the forwarded message") }
        check(structure.outline.rows.contains(.envelope(forwarded)) && !structure.outline.rows.contains(.field(forwarded, 0)), "an envelope starts folded")
        structure.toggleEnvelope(forwarded)
        check(structure.outline.rows.contains(.field(forwarded, 2)), "the envelope opens to its fields")
        structure.select(forwarded)
        await shot(window, "mac-light-structure-forward")

        // a signed message: the signature's content
        await structureOf("An S/MIME signed message", parts: 3)
        if let signature = node("2") {
            structure.select(signature)
            await wait("the signature's content shows") { inspector.kind != nil }
        }

        // dark
        app.setPreferences(["appearance": "dark"])
        await wait("the window is dark") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
        await structureOf("Invoice with a logo", parts: 7)
        structure.setMode(.outline)
        if let logo = node("1.2.2") { structure.select(logo) }
        await pause(0.3)
        await shot(window, "mac-dark-structure-outline")
        structure.setMode(.wire)
        await pause(0.3)
        await shot(window, "mac-dark-structure-wire")

        // a narrow pane: the details on a second line
        app.setPreferences(["appearance": "light"])
        await wait("the window is light") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
        structure.setMode(.outline)
        window.setContentSize(NSSize(width: 1040, height: 700))
        await wait("a narrow pane folds the details under the type") { structure.outline.metrics.foldDetails }
        await pause(0.3)
        // every row is as tall as its wrapped details need, at the width it has
        let table = structure.outline.table
        // the rows as laid out: the table's own row rectangles and the cells after a layout pass
        window.layoutIfNeeded()
        let clipped = (0..<table.numberOfRows).compactMap { row -> String? in
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? StructureRowCell,
                cell.neededHeight > min(cell.bounds.height, table.rect(ofRow: row).height) + 0.5
            else { return nil }
            return
                "row \(row): \(cell.bounds.width) x \(cell.bounds.height) (row \(table.rect(ofRow: row).height)), needs \(cell.neededHeight), metrics width \(structure.outline.metrics.width), column \(table.tableColumns[0].width), table \(table.frame.width), clip \(table.enclosingScrollView?.contentView.bounds.width ?? 0)"
        }
        check(clipped.isEmpty, "every row's details fit inside the row in the narrow layout" + (clipped.isEmpty ? "" : ": " + clipped.joined(separator: "; ")))
        await pause(0.3)
        await shot(window, "mac-light-narrow-structure")

        view.reader.setMode(.message)
        view.openFolder("INBOX")
        await wait("back in the INBOX") { view.rows.contains { $0.subject == "Welcome to ImapKit Desktop" } }
    }

    func run() async {
        let window = app.mainWindow.window!
        NSApp.activate()
        // the same size on every run, whatever an earlier run saved
        window.setContentSize(NSSize(width: 1040, height: 700))
        window.makeKeyAndOrderFront(nil)
        await wait("the sidecar answers") { app.state.version != "" }
        check(sections.count == 11, "the sidebar lists 11 sections")
        await wait("the server runs with the saved settings") { app.state.server == .running }
        check(text(in: app.mainWindow.sidebar.status).contains(Words.stateRunning), "the sidebar says Running")
        check(
            app.mainWindow.sidebar.status.accessibilityLabel() == "Server, \(Words.stateRunning), \(app.state.detail)" && app.state.detail.hasPrefix("IMAP "),
            "VoiceOver reads the status as Server, Running, IMAP address")

        await overview(window)
        await extensions(window)
        await accounts(window)
        await connections(window)
        await client(window)
        await messages(window)
        await structureEditor(window)

        // a client logged in through the pictures, so Connections shows its count
        let port = app.state.status["imapPort"] as? Int ?? 0
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["127.0.0.1", String(port)]
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = FileHandle.nullDevice
        try? client.run()
        try? input.fileHandleForWriting.write(contentsOf: Data("a LOGIN testuser testpass\r\n".utf8))
        await wait("Connections counts the open session") { app.state.openSessions == 1 }
        if let outline = app.mainWindow.sidebar.list as? NSOutlineView {
            await wait("VoiceOver reads the sidebar row with its count") {
                let row = outline.row(forItem: Section.connections as AnyObject)
                return row >= 0 && outline.view(atColumn: 0, row: row, makeIfNecessary: true)?.accessibilityLabel() == "Connections, 1"
            }
        }
        await keyboard(window)

        for appearance in [Appearance.light, .dark] {
            app.setPreferences(["appearance": appearance.rawValue])
            await wait("the appearance is \(appearance.rawValue)") { app.state.appearance == appearance }
            await wait("the window is \(appearance.rawValue)") {
                (window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == (appearance == .dark)
            }
            for section in Section.allCases {
                app.mainWindow.select(section)
                check(window.title == sections.first { $0.id == section }!.title, "\(section) is shown")
                if section == .connections, let table = views(NSTableView.self, in: window.contentView!).first {
                    let closed = app.connections.ordered.filter { $0.closed && $0.kind == "imap" }.count
                    check(closed >= 2, "the closed IMAP sessions stay in the list")
                    await wait("the list shows every session, the closed IMAP ones too") {
                        table.numberOfRows == app.connections.ordered.count && table.rows(in: table.visibleRect).length >= table.numberOfRows
                    }
                    if let log = views(NSTextView.self, in: window.contentView!).first, let clip = log.enclosingScrollView?.contentView {
                        await wait("the log shows its newest line") { clip.bounds.maxY >= log.frame.height - 30 }
                    }
                }
                if appearance == .light {
                    await pause(0.3)
                    checkNames(window, "\(section)")
                }
                await shot(window, "mac-\(appearance.rawValue)-\(section)")
            }
            app.mainWindow.select(.overview)
        }
        app.setPreferences(["appearance": "system"])
        client.terminate()
        await wait("the count goes when the client leaves") { app.state.openSessions == 0 }

        app.run(.stopServer)
        await wait("Stop stops the server") { app.state.server == .stopped }
        check(text(in: app.mainWindow.sidebar.status).contains(Words.stateStopped), "the sidebar says Stopped")
        await shot(window, "mac-light-stopped")
        app.run(.startServer)
        await wait("Start starts it again") { app.state.server == .running }

        await resizing(window)

        app.run(.messagesAsSent)
        await wait("Show messages as sent is saved") { app.state.messagesAsSent }
        app.run(.settings)
        await wait("Settings opens") { NSApp.windows.contains { $0.title == "Settings" && $0.isVisible } }
        await shot(NSApp.windows.first { $0.title == "Settings" }, "mac-light-settings")
        checkNames(NSApp.windows.first { $0.title == "Settings" }, "Settings")

        say(failures == 0 ? "PASS" : "\(failures) checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}

/// A TCP port nothing listens on, from the system
func freePort() -> Int {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    defer { close(socket) }
    var address = sockaddr_in(
        sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
        sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) } }
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) } }
    return Int(UInt16(bigEndian: address.sin_port))
}

/// Runs the app with the UI end-to-end test, the entry point of the test's executable
@MainActor
public func runUITest() {
    let arguments = CommandLine.arguments
    let outIndex = arguments.firstIndex(of: "--out")
    let out = URL(fileURLWithPath: outIndex.map { arguments[$0 + 1] } ?? "build/ui-e2e-mac")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    // a test client that closed its input is a failed check, not a signal that ends the test
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.regular)
    let test = UITest(app: controller, out: out)
    controller.onReady = { Task { await test.run() } }
    withExtendedLifetime((controller, test)) { app.run() }
}

/// The final reply lines an SMTP client has read (`250 OK`, not `250-SIZE`), collected from its output on another
/// thread
final class SMTPReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    private var finals = 0

    func add(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer += String(decoding: data, as: UTF8.self)
        // CRLF is one Character in Swift, isNewline finds it
        while let end = buffer.firstIndex(where: \.isNewline) {
            let line = buffer[..<end]
            if line.count >= 4, line.prefix(3).allSatisfy(\.isNumber), line.dropFirst(3).first == " " { finals += 1 }
            buffer.removeSubrange(...end)
        }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return finals
    }
}
