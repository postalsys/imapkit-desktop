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
        window.orderFrontRegardless()
        window.displayIfNeeded()
        await pause(0.6)
        let file = out.appendingPathComponent("\(name).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file.path]
        do {
            try capture.run()
            while capture.isRunning { await pause(0.05) }
        } catch {}
        check(capture.terminationStatus == 0 && FileManager.default.fileExists(atPath: file.path), "a picture of \(name)")
        // the picture can take in a child window of a control (a search field's) beyond the window: cut to the window
        let scale = window.backingScaleFactor
        if let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           image.width > Int(window.frame.width * scale) || image.height > Int(window.frame.height * scale),
           let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: window.frame.width * scale, height: window.frame.height * scale)) {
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
        let roles: Set<NSAccessibility.Role> = [.button, .checkBox, .popUpButton, .menuButton, .textField, .textArea, .comboBox, .slider, .radioButton, .incrementor]
        var found: [String] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ element: Any, _ depth: Int) {
            guard depth < 60, let item = element as? NSAccessibilityProtocol & NSObject, seen.insert(ObjectIdentifier(item)).inserted else { return }
            if let view = item as? NSView, view.isHiddenOrHasHiddenAncestor { return }
            // the parts of a scroll bar are the system's, VoiceOver names them itself
            if item.accessibilityRole() == .scrollBar { return }
            if item.isAccessibilityElement(), let role = item.accessibilityRole(), roles.contains(role) {
                let named = [item.accessibilityLabel(), item.accessibilityTitle(), (item.accessibilityTitleUIElement() as? NSAccessibilityProtocol)?.accessibilityValue() as? String]
                    .contains { !($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
                // a text view of text to read (a log, a message) is named by its scroll area's label too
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

    /// Overview: where it listens, the client settings, a changed port with the restart bar, Restart
    func overview(_ window: NSWindow) async {
        app.mainWindow.select(.overview)
        await wait("Overview lists the client settings") { text(in: window.contentView!).contains("testuser") }
        let port = app.state.status["imapPort"] as? Int ?? 0
        check(text(in: window.contentView!).contains("127.0.0.1:\(port)"), "Overview shows where IMAP listens")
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
        await wait("SEARCHRES loads ESEARCH") { text(in: window.contentView!).contains { $0.contains("Loaded by SEARCHRES.") } }
        check(app.state.changed, "a changed extension shows the restart bar")
        await shot(window, "mac-light-extensions-changed")
        app.discardChanges()
        await wait("Discard drops the change") { !app.state.changed && !text(in: window.contentView!).contains { $0.contains("Loaded by SEARCHRES.") } }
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
        let ok = views(NSButton.self, in: sheet.contentView!).first { $0.title == "OK" }
        fields.first?.stringValue = "testuser"
        fields.last?.stringValue = "secret"
        ok?.performClick(nil)
        await wait("a name that is taken is refused in the sheet") { text(in: sheet.contentView!).contains("There is already an account testuser.") }
        await shot(sheet, "mac-light-accounts-sheet")
        fields.first?.stringValue = "alice@example.com"
        ok?.performClick(nil)
        await wait("OK adds the account to the draft") { (app.state.value("users") as? [[String: Any]])?.count == 2 && window.attachedSheet == nil }
        await wait("the list shows it") { text(in: window.contentView!).contains("alice@example.com") }
        await shot(window, "mac-light-accounts-changed")
        app.discardChanges()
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
        input.fileHandleForWriting.write(Data("a LOGIN testuser testpass\r\nb SELECT INBOX\r\n".utf8))
        await wait("the session shows with its user") { text(in: window.contentView!).contains("testuser") }
        await wait("the log shows the client's LOGIN") {
            views(NSTextView.self, in: window.contentView!).contains { $0.string.contains("C: a LOGIN testuser testpass") }
        }
        if let table = views(NSTableView.self, in: window.contentView!).first {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        await shot(window, "mac-light-connections-session")
        input.fileHandleForWriting.write(Data("c LOGOUT\r\n".utf8))
        await wait("the session closes") { text(in: window.contentView!).contains("Closed") }
        client.terminate()
    }

    /// Client: connect to the app's own IMAP preset, a command and its answer, STARTTLS, disconnect
    func client(_ window: NSWindow) async {
        app.mainWindow.select(.client)
        let session = { self.views(NSTextView.self, in: window.contentView!).first?.string ?? "" }
        await wait("the IMAP preset fills host and port") { text(in: window.contentView!).contains(String(app.state.status["imapPort"] as? Int ?? -1)) || views(NSTextField.self, in: window.contentView!).contains { $0.stringValue == String(app.state.status["imapPort"] as? Int ?? -1) } }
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

    /// Sends a message to the app's SMTP server one command at a time: without a login it is incoming mail for the
    /// INBOX, with one (after STARTTLS, through openssl) it goes to the Outbox like mail a client sent
    func deliver(subject: String, html: String, login: Bool = false, recipients: [String] = ["testuser@example.com"]) async {
        let port = app.state.status["smtpPort"] as? Int ?? 0
        let client = Process()
        if login {
            client.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            client.arguments = ["s_client", "-starttls", "smtp", "-connect", "127.0.0.1:\(port)", "-quiet"]
            // openssl gives up when its output goes to the null device; a pipe holds the few lines it writes
            let output = Pipe()
            client.standardError = output
        } else {
            client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            client.arguments = ["127.0.0.1", String(port)]
        }
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = login ? client.standardError : FileHandle.nullDevice
        do {
            try client.run()
        } catch {
            check(false, "nc runs")
            return
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let message = [
            "From: Picture Sender <sender@example.com>", "To: Test User <testuser@example.com>", "Subject: \(subject)",
            "Date: \(date.string(from: Date()))", "MIME-Version: 1.0", "Content-Type: text/html; charset=utf-8", "", html, ".",
        ].joined(separator: "\r\n")
        let auth = Data("\0testuser\0testpass".utf8).base64EncodedString()
        // lowercase, so openssl never reads a line as one of its own commands
        let commands = ["ehlo test.example.com"] + (login ? ["auth plain \(auth)"] : []) + ["mail from:<sender@example.com>"]
            + recipients.map { "rcpt to:<\($0)>" } + ["data", message, "quit"]
        for line in commands {
            await pause(0.3)
            // a client that went away fails the steps after, not the test process
            try? input.fileHandleForWriting.write(contentsOf: Data((line + "\r\n").utf8))
        }
        await pause(login ? 1 : 0.5)
        client.terminate()
    }

    /// Messages: the welcome message in the INBOX and its preview, mail from SMTP with its pictures blocked until Show
    /// pictures, a flag set from the list, Delete to the Trash, a new folder, New message
    func messages(_ window: NSWindow) async {
        app.setPreferences(["appearance": "light"])
        await wait("the appearance is light") { app.state.appearance == .light }
        // the panes at their first widths, whatever an earlier run left
        UserDefaults.standard.removeObject(forKey: "NSSplitView Subview Frames MessagesSplit")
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
            check(view.reader.preview.webView.alphaValue == 1, "the preview shows \(subject) once it loaded")
        }
        await wait("the INBOX shows the welcome message") { row(welcome) != nil }
        check(view.folders.numberOfRows >= 7, "the folder list has the mailboxes and the Outbox")
        await open(welcome)
        await wait("opening the message marks it read") { row(welcome).map { view.rows[$0].seen } == true }
        check(view.reader.remoteBar.isHidden, "a message without remote pictures has no bar")
        await shot(window, "mac-light-messages-reading")

        let remote = "Remote pictures"
        await deliver(subject: remote, html: "<p>A picture from the internet:</p><p><img src=\"https://example.com/x.png\" alt=\"x\" width=\"64\" height=\"64\"></p>")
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
        view.showSource()
        await wait("Source opens a sheet") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet {
            let source = { self.views(WKWebView.self, in: sheet.contentView!).first }
            await wait("the source loads") { source().map { !$0.isLoading && $0.url != nil } == true }
            await shot(sheet, "mac-light-messages-source")
            views(NSButton.self, in: sheet.contentView!).first { $0.title == "Close" }?.performClick(nil)
            await wait("Close closes the source") { window.attachedSheet == nil }
        }
        view.openFolder("INBOX")
        await wait("back in the INBOX") { row(welcome) != nil }

        view.newFolder(parent: nil)
        await wait("New folder asks for a name") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet {
            views(NSTextField.self, in: sheet.contentView!).first(where: \.isEditable)?.stringValue = "Test results"
            views(NSButton.self, in: sheet.contentView!).first { $0.title == "Create" }?.performClick(nil)
            await wait("the new folder shows in the folder list") {
                view.mailboxes.contains { $0.path == "Test results" } && text(in: view.folders).contains("Test results")
            }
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
        await shot(window, "mac-dark-messages-reading")
        app.setPreferences(["appearance": "light"])
        await wait("the window is light again") { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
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
        check(app.mainWindow.sidebar.status.accessibilityLabel() == "Server, \(Words.stateRunning), \(app.state.detail)" && app.state.detail.hasPrefix("IMAP "),
              "VoiceOver reads the status as Server, Running, IMAP address")

        await overview(window)
        await extensions(window)
        await accounts(window)
        await connections(window)
        await client(window)
        await messages(window)

        // a client logged in through the pictures, so Connections shows its count
        let port = app.state.status["imapPort"] as? Int ?? 0
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["127.0.0.1", String(port)]
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = FileHandle.nullDevice
        try? client.run()
        input.fileHandleForWriting.write(Data("a LOGIN testuser testpass\r\n".utf8))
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

        app.run(.messagesAsSent)
        await wait("Show messages as sent is saved") { app.state.messagesAsSent }
        app.run(.settings)
        await pause(0.3)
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
    var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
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
