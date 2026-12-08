// The application: starts the sidecar, builds the menus from the command table (Generated/UI.swift), opens the main
// window and handles every command in one exhaustive switch. Closing the window leaves the app (and the server)
// running in the Dock until Quit, as Mac apps do.
import AppKit
import UniformTypeIdentifiers

/// A preference's value as the command table writes it (true, false, or the string)
func preferenceText(_ value: Any?) -> String {
    switch value {
    case let flag as Bool: flag ? "true" : "false"
    case let text as String: text
    default: ""
    }
}

/// Where the app keeps its settings and mailboxes: --data-dir, or Application Support
func dataDirectory() -> URL {
    let arguments = CommandLine.arguments
    if let index = arguments.firstIndex(of: "--data-dir"), index + 1 < arguments.count {
        return URL(fileURLWithPath: arguments[index + 1])
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appendingPathComponent("ImapKit Desktop", isDirectory: true)
}

@MainActor
public final class AppController: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    public let state = AppState()
    /// The sessions and the protocol log, kept while other sections show
    let connections = ConnectionsStore()
    public private(set) var sidecar: Sidecar!
    public private(set) var mainWindow: MainWindowController!
    private var settingsWindow: SettingsWindowController?
    private var quitting = false
    private var appliedAppearance: Appearance?
    /// The overview of the server (the sidecar's overview method): the email client settings
    public private(set) var overview: [String: Any]?
    private let overviewRequest = SingleRequest()
    /// what the last overview was asked for: the draft, the saved settings and the status
    private var overviewAsked: String?
    /// The test accounts (accountList), kept up to date by the accounts and accountCounters events
    let accounts = AccountsStore()
    /// The client events of the plaintext client, to the Client section while it shows
    var onClientEvent: (([String: Any]) -> Void)?
    /// The store events of the sidecar (mailboxes and messages changed), to the Messages section while it shows
    var onStoreEvent: (([String: Any]) -> Void)?
    /// Where the Messages section was, so it comes back as it was left
    var messagesPlace = MessagesPlace()
    /// Runs once the sidecar has answered hello and the window is open (the UI test starts there)
    public var onReady: (() -> Void)?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
        mainWindow = MainWindowController(app: self)
        state.observe { [weak self] in
            self?.applyAppearance()
            self?.refreshOverview()
        }
        startSidecar()
        mainWindow.showWindow(nil)
    }

    private func startSidecar() {
        let resources = Bundle.main.resourceURL!
        let data = dataDirectory()
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        sidecar = Sidecar(
            node: resources.appendingPathComponent("node/node"),
            script: resources.appendingPathComponent("sidecar/src/index.js"),
            dataDir: data
        )
        sidecar.onEvent = { [weak self] event, data in self?.event(event, data) }
        sidecar.onExit = { [weak self] status in self?.sidecarEnded(status) }
        do {
            try sidecar.start()
        } catch {
            fatal("Could not start the sidecar: \(error)")
            return
        }
        state.starting()
        Task {
            do {
                let hello = try await sidecar.call("hello") as? [String: Any] ?? [:]
                state.hello(hello)
                MessagePreview.rules = state.previewRules
                accounts.attach(sidecar)
                onReady?()
            } catch {
                fatal("The sidecar did not answer: \(error)")
            }
        }
    }

    private func event(_ name: String, _ data: [String: Any]) {
        switch name {
        case "status": state.apply(status: data)
        case "counts": state.apply(counts: data)
        case "trace": connections.trace(data)
        case "session": connections.session(data)
        case "client": onClientEvent?(data)
        case "store": onStoreEvent?(data)
        case "accounts": accounts.changed(version: data["version"] as? Int)
        case "accountCounters": accounts.counters(data)
        default: break
        }
    }

    private func sidecarEnded(_ status: Int32) {
        if quitting {
            finishQuitting()
        } else {
            fatal("The sidecar ended with code \(status).")
        }
    }

    private func fatal(_ message: String) {
        let alert = NSAlert()
        alert.messageText = Words.appName
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.runModal()
        NSApp.terminate(nil)
    }

    // MARK: - Appearance

    /// Sets the app's appearance when the preference changed, not on every change of the state
    private func applyAppearance() {
        guard appliedAppearance != state.appearance else { return }
        appliedAppearance = state.appearance
        switch state.appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    public func setPreferences(_ changes: [String: Any]) {
        sidecar.send("setPreferences", changes) { [weak self] reply in
            if case .success(let value) = reply, let preferences = value as? [String: Any] {
                self?.state.apply(preferences: preferences)
            }
        }
    }

    // MARK: - Settings

    /// A setting changed in a form: the draft keeps it until Restart
    func edit(_ key: String, _ value: Any?) {
        state.set(key, value)
    }

    func discardChanges() {
        state.discard()
    }

    /// Asks the sidecar for the overview of the draft (or the running server) when the draft, the saved settings or
    /// the status changed (not for counts or preferences); one request at a time, asked again with what is current
    /// when something changed while one was out
    func refreshOverview() {
        guard sidecar != nil, state.version != "" else { return }
        let asked = fingerprint([state.draft, state.config, state.status])
        guard asked != overviewAsked else { return }
        overviewAsked = asked
        overviewRequest.run { [weak self] done in
            guard let self else { return done() }
            // without the accounts (AppState.liveKeys): the overview keeps the current ones
            let params: [String: Any] = self.state.changed ? ["config": self.state.draft] : [:]
            self.sidecar.send("overview", params) { [weak self] reply in
                if let self, case .success(let value) = reply, let overview = value as? [String: Any],
                    !NSDictionary(dictionary: overview).isEqual(to: self.overview ?? [:])
                {
                    self.overview = overview
                    self.mainWindow.refreshSection()
                }
                done()
            }
        }
    }

    // MARK: - Server

    /// Starts (or restarts) the server with the draft, which becomes the saved settings
    public func startServer() {
        state.starting()
        // the accounts are not in it (AppState.liveKeys): they apply at once, and a start keeps the current ones
        let config = state.draft
        sidecar.send("start", ["config": config]) { [weak self] reply in
            guard let self else { return }
            if case .success = reply { self.state.applied() }
            self.serverReply(reply)
        }
    }

    public func stopServer() {
        sidecar.send("stop") { [weak self] reply in self?.serverReply(reply) }
    }

    private func serverReply(_ reply: Sidecar.Reply) {
        switch reply {
        case .success(let value):
            if let status = value as? [String: Any] { state.apply(status: status) }
        case .failure(let error):
            state.apply(status: ["running": false, "error": error.message])
        }
    }

    // MARK: - Menus

    private func item(_ command: CommandInfo) -> NSMenuItem {
        let item = NSMenuItem(title: command.label, action: #selector(runCommand(_:)), keyEquivalent: "")
        item.representedObject = command.id
        if let key = command.key {
            item.keyEquivalent = keyEquivalent(key)
            var modifiers: NSEvent.ModifierFlags = key.primary ? [.command] : []
            if key.shift { modifiers.insert(.shift) }
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ menu: NSMenu) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        func add(_ menu: NSMenu, _ commands: [CommandInfo]) {
            for command in commands {
                if command.separatorBefore && !menu.items.isEmpty { menu.addItem(.separator()) }
                // a command of a submenu (View > Reading pane) goes into it, the submenu made at its first command
                guard let title = command.submenu else {
                    menu.addItem(item(command))
                    continue
                }
                let holder =
                    menu.items.first { $0.title == title && $0.submenu != nil }
                    ?? {
                        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                        holder.submenu = NSMenu(title: title)
                        menu.addItem(holder)
                        return holder
                    }()
                holder.submenu?.addItem(item(command))
            }
        }
        let byMenu = { (menu: Menu) in commands.filter { $0.menu == menu } }

        // the application menu in the Mac's order: About, Check for Updates, Settings, the system's items, Quit
        let app = NSMenu(title: Words.appName)
        let appCommands = byMenu(.app)
        func appItem(_ id: Command) -> NSMenuItem? { appCommands.first { $0.id == id }.map(item) }
        [appItem(.about), appItem(.checkUpdates)].compactMap { $0 }.forEach(app.addItem)
        app.addItem(.separator())
        appItem(.settings).map(app.addItem)
        app.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        app.addItem(services)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(Words.appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        appItem(.quit).map(app.addItem)
        submenu(Words.appName, app)

        let file = NSMenu(title: "File")
        add(file, byMenu(.file))
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        submenu("File", file)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        submenu("Edit", edit)

        // View: the sections with their keys, then the commands of the table
        let view = NSMenu(title: "View")
        // the sections that have keys, as on Windows; the sidebar shows them all
        for section in sections where section.key != nil {
            let item = NSMenuItem(title: section.title, action: #selector(showSection(_:)), keyEquivalent: "")
            item.representedObject = section.id
            if let key = section.key {
                item.keyEquivalent = keyEquivalent(key)
                item.keyEquivalentModifierMask = [.command]
            }
            view.addItem(item)
        }
        add(view, byMenu(.view))
        view.addItem(.separator())
        let sidebar = view.addItem(withTitle: "Show Sidebar", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [
            .command, .control,
        ]
        submenu("View", view)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: Words.appName, action: #selector(showMainWindow(_:)), keyEquivalent: "0")
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window
        submenu("Window", window)

        let help = NSMenu(title: "Help")
        add(help, byMenu(.help))
        NSApp.helpMenu = help
        submenu("Help", help)
        return main
    }

    private func keyEquivalent(_ key: Key) -> String {
        switch key.name {
        case "period": "."
        case "Enter": "\r"
        case "comma": ","
        case let name where name.count > 1 && name.hasPrefix("F"):
            Int(name.dropFirst()).flatMap { UnicodeScalar(NSF1FunctionKey + $0 - 1) }.map { String(Character($0)) } ?? ""
        default: key.name.lowercased()
        }
    }

    @objc private func showSection(_ sender: NSMenuItem) {
        guard let section = sender.representedObject as? Section else { return }
        showMainWindow(nil)
        mainWindow.select(section)
    }

    @objc public func showMainWindow(_ sender: Any?) {
        mainWindow.showWindow(sender)
        mainWindow.window?.makeKeyAndOrderFront(sender)
    }

    @objc private func runCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? Command else { return }
        run(command)
    }

    /// Every command of the Mac, in one switch: a command added to the table fails the build until it is handled here
    public func run(_ command: Command) {
        switch command {
        case .startServer, .restartServer: startServer()
        case .stopServer: stopServer()
        case .importMailboxes: importMailboxes()
        case .exportMailboxes: exportMailboxes()
        case .resetMailboxes: resetMailboxes()
        case .settings: showSettings()
        case .quit: NSApp.terminate(nil)
        case .messagesAsSent: setPreferences(["messagesAsSent": !state.messagesAsSent])
        case .readingPaneRight: setPreferences(["readingPane": "right"])
        case .readingPaneBottom: setPreferences(["readingPane": "bottom"])
        case .readingPaneOff: setPreferences(["readingPane": "off"])
        case .showFolders: setPreferences(["showFolders": !(state.preferences["showFolders"] as? Bool ?? true)])
        case .focusMessage: focusMessage()
        case .showStructure: messagesView()?.showStructure()
        case .showSource: messagesView()?.showSource()
        case .addAccounts: accountsView()?.addSeveral()
        case .importUsers: accountsView()?.importUsers()
        case .exportUsers: accountsView()?.exportUsers()
        case .copyCredentials: accountsView()?.copyCredentials()
        case .makeDefault: accountsView()?.makeDefault()
        case .removeAccounts: accountsView()?.removeSelected()
        case .checkUpdates: checkUpdates()
        case .thirdPartyNotices: openNotices()
        case .about: about()
        }
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let command = item.representedObject as? Command, let info = commands.first(where: { $0.id == command }) else { return true }
        if let preference = info.checkPreference, let value = info.checkValue {
            item.state = preferenceText(state.preferences[preference]) == value ? .on : .off
        }
        // Start, Restart and Stop show for the state they need; the menu shows only the one that applies
        switch info.needs {
        case "stopped":
            item.isHidden = state.server == .running
            return state.server != .starting
        case "running":
            item.isHidden = state.server != .running
            return state.server == .running
        default:
            return true
        }
    }

    /// Messages, shown first if another section shows
    private func messagesView() -> MessagesView? { fullSection(.messages) }

    /// A section that fills the area, shown first if another section shows
    private func fullSection<View>(_ section: Section) -> View? {
        showMainWindow(nil)
        if mainWindow.selectedSection != section { mainWindow.select(section) }
        return mainWindow.fullSection as? View
    }

    /// Accounts, shown first if another section shows
    private func accountsView() -> AccountsView? { fullSection(.accounts) }

    /// Focus on message: the open message over the whole Messages section
    private func focusMessage() {
        messagesView()?.toggleFocus()
    }

    // MARK: - File and Help

    private func importMailboxes() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = Words.importText.replacingOccurrences(of: "{account}", with: "the first test account")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sidecar.send("importStorage", ["file": url.path]) { [weak self] reply in self?.report(reply) }
    }

    private func exportMailboxes() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "mailboxes.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sidecar.send("exportStorage", ["file": url.path]) { [weak self] reply in self?.report(reply) }
    }

    private func resetMailboxes() {
        showMainWindow(nil)
        mainWindow.window?.confirm(title: Words.resetTitle, text: Words.resetText, action: Words.resetAction) { [weak self] in
            self?.sidecar.send("reset") { reply in self?.report(reply) }
        }
    }

    func report(_ reply: Sidecar.Reply) {
        guard case .failure(let error) = reply else { return }
        let alert = NSAlert()
        alert.messageText = Words.appName
        alert.informativeText = error.message
        alert.runModal()
    }

    private func checkUpdates() {
        sidecar.send("checkUpdate") { reply in
            let alert = NSAlert()
            alert.messageText = Words.appName
            switch reply {
            case .success(let value):
                let update = value as? [String: Any] ?? [:]
                if update["newer"] as? Bool == true, let latest = update["latest"] as? String {
                    alert.informativeText = Words.updateAvailable.replacingOccurrences(of: "{latest}", with: latest)
                        .replacingOccurrences(of: "{current}", with: update["current"] as? String ?? "")
                    alert.addButton(withTitle: Words.download)
                    alert.addButton(withTitle: Words.later)
                    if alert.runModal() == .alertFirstButtonReturn, let link = update["download"] as? String, let url = URL(string: link) {
                        NSWorkspace.shared.open(url)
                    }
                    return
                }
                alert.informativeText = Words.updateLatest.replacingOccurrences(of: "{current}", with: update["current"] as? String ?? "")
            case .failure(let error):
                alert.informativeText = Words.updateFailed.replacingOccurrences(of: "{error}", with: error.message)
            }
            alert.runModal()
        }
    }

    private func openNotices() {
        if let url = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt") {
            NSWorkspace.shared.open(url)
        }
    }

    private func about() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: Words.appName,
            .credits: NSAttributedString(string: Words.about),
        ])
    }

    private func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(app: self)
        }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Application

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMainWindow(nil) }
        return true
    }

    /// Quitting closes the sidecar's input, which stops the servers and saves the mailboxes, and waits for it
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let sidecar, !quitting else { return .terminateNow }
        quitting = true
        sidecar.close()
        Task {
            if await !sidecar.waitForExit(timeout: 10) {
                self.finishQuitting()
            }
        }
        return .terminateLater
    }

    /// Lets the waiting quit go on. A quit that came as an Apple event (a script, the Dock, logging out) is no longer
    /// waiting for the reply by then and was cancelled, so the app asks to quit again, which ends at once now
    private func finishQuitting() {
        NSApp.reply(toApplicationShouldTerminate: true)
        onMain { NSApp.terminate(nil) }
    }

    public func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

/// Runs the app, the entry point of the app's executable
@MainActor
public func runApp() {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.regular)
    withExtendedLifetime(controller) { app.run() }
}
