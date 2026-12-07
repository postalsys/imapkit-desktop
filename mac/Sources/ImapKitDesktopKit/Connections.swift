// Connections (docs/design.md): the IMAP counters, the sessions (open ones first, closed ones grayed) and the protocol
// log of the selected session or of all of them. The sessions and the log are kept by the app (ConnectionsStore) while
// another section shows, so nothing is lost.
import AppKit
import UniformTypeIdentifiers

/// A session as the sidecar describes it (the session event)
struct SessionInfo {
    var id: String
    var kind: String
    var number: Int
    var user: String?
    var state: String
    var mailbox: String?
    var secure: Bool
    var remoteAddress: String?
    var started: Date
    var closed = false

    init?(_ data: [String: Any], previous: SessionInfo?) {
        guard let id = data["id"] as? String else { return nil }
        self.id = id
        kind = data["kind"] as? String ?? previous?.kind ?? "imap"
        number = data["number"] as? Int ?? previous?.number ?? 0
        user = data["user"] as? String ?? previous?.user
        state = data["state"] as? String ?? previous?.state ?? ""
        mailbox = data["mailbox"] as? String
        secure = data["secure"] as? Bool ?? previous?.secure ?? false
        remoteAddress = data["remoteAddress"] as? String ?? previous?.remoteAddress
        started = (data["started"] as? String).flatMap(ConnectionsStore.iso.date(from:)) ?? previous?.started ?? Date()
        closed = data["type"] as? String == "close"
    }

    var title: String { "\(kind.uppercased()) \(number)" }
}

/// What the list and the log call a session: IMAP 3 for imap-3, as the list's Session column; the app's and the OAuth
/// provider's own lines keep their names
func sessionTitle(_ id: String) -> String {
    let parts = id.split(separator: "-")
    guard parts.count == 2, let number = Int(parts[1]) else { return id }
    return "\(parts[0].uppercased()) \(number)"
}

/// A line of the protocol log
struct LogLine {
    let session: String
    /// in (from the client), out (from the server) or ui (a change made in the app)
    let direction: String
    let text: String
    let time: Date
}

/// The sessions and the protocol log, fed by the sidecar's session and trace events
@MainActor
final class ConnectionsStore {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// at most this many lines, the oldest go first
    static let maxLines = 20_000

    private(set) var sessions: [SessionInfo] = []
    private(set) var lines: [LogLine] = []
    /// lines added since the observer last looked, for an appending view
    private(set) var generation = 0
    var onChange: (() -> Void)?
    private var scheduled = false

    func session(_ data: [String: Any]) {
        let id = data["id"] as? String
        let index = sessions.firstIndex { $0.id == id }
        guard let info = SessionInfo(data, previous: index.map { sessions[$0] }) else { return }
        if let index { sessions[index] = info } else { sessions.append(info) }
        changed()
    }

    func trace(_ data: [String: Any]) {
        guard let id = data["id"] as? String, let text = data["text"] as? String else { return }
        let time = (data["time"] as? String).flatMap(Self.iso.date(from:)) ?? Date()
        let direction = data["direction"] as? String ?? "out"
        // CRLF is one Character in Swift, isNewline takes it as well as a bare LF or CR
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            lines.append(LogLine(session: id, direction: direction, text: String(line), time: time))
        }
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.maxLines)
        }
        generation += 1
        changed()
    }

    func clearClosed() {
        sessions.removeAll { $0.closed }
        changed()
    }

    func clearLog(session: String?) {
        lines.removeAll { session == nil || $0.session == session }
        generation += 1
        changed()
    }

    /// The sessions as the list shows them: open ones first, then the closed ones, newest first in each
    var ordered: [SessionInfo] {
        sessions.filter { !$0.closed }.reversed() + sessions.filter(\.closed).reversed()
    }

    /// Tells the observer at most ten times a second, a busy client sends thousands of lines
    private func changed() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self else { return }
            self.scheduled = false
            self.onChange?()
        }
    }
}

/// Writes log lines as text: with the time and C: or S: before each line, or the protocol data only
func logText(_ lines: [LogLine], dataOnly: Bool) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return lines.map { line in
        if dataOnly { return line.text }
        let who = line.direction == "in" ? "C:" : line.direction == "out" ? "S:" : "  "
        return "\(formatter.string(from: line.time)) \(who) \(line.text)"
    }.joined(separator: "\n")
}

@MainActor
final class ConnectionsView: NSObject, FullSectionView, NSTableViewDataSource, NSTableViewDelegate {
    let view = NSView()
    private unowned let app: AppController
    private let store: ConnectionsStore
    private let counters = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let logView = NSTextView()
    private let filter = NSSearchField()
    private let scope = NSSegmentedControl(labels: ["Selected session", "All sessions"], trackingMode: .selectOne, target: nil, action: nil)
    private let disconnect = ConnectionsView.toolbarItem("disconnect", "Disconnect", "Close the selected session (IMAP with BYE, SMTP with 421)")
    private let inject = ConnectionsView.toolbarItem("inject", "Send raw data\u{2026}", "Write a line to the selected IMAP session as it is")
    private let clearClosed = ConnectionsView.toolbarItem("clearClosed", "Clear closed", "Take the closed sessions out of the list")
    /// The session's actions go into the window's toolbar while Connections shows
    var toolbarItems: [NSToolbarItem] { [clearClosed, inject, disconnect] }

    private static func toolbarItem(_ id: String, _ title: String, _ tip: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("connections.\(id)"))
        item.title = title
        item.label = title
        item.toolTip = tip
        item.isBordered = true
        item.autovalidates = false
        return item
    }
    private var rows: [SessionInfo] = []
    private var shownGeneration = -1
    /// the log follows its newest line until the user scrolls up, and again once they scroll back to its end
    private var followsEnd = true
    private var replacingLog = false
    private var statsTimer: Timer?

    private static let columns: [(String, String, CGFloat)] = [
        ("session", "Session", 70), ("user", "User", 130), ("state", "State", 90), ("mailbox", "Mailbox", 110),
        ("tls", "TLS", 40), ("address", "Address", 100), ("started", "Started", 80),
    ]

    init(app: AppController) {
        self.app = app
        store = app.connections
        super.init()
        build()
        store.onChange = { [weak self] in
            self?.refresh()
            self?.refreshStats()
        }
        refresh()
        refreshStats()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStats() }
        }
    }

    func stop() {
        statsTimer?.invalidate()
        store.onChange = nil
    }

    private func build() {
        counters.textColor = .secondaryLabelColor
        counters.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        counters.setAccessibilityLabel("IMAP counters")

        for (id, title, width) in Self.columns {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.style = .inset
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Sessions")
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true

        for (item, action) in [(disconnect, #selector(disconnectSelected)), (inject, #selector(injectRaw)), (clearClosed, #selector(clearClosedSessions))] {
            item.target = self
            item.action = action
        }
        // the counters have a line of their own, the session's actions are in the toolbar, so neither is cut off
        counters.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counters.lineBreakMode = .byTruncatingTail

        scope.selectedSegment = 1
        scope.target = self
        scope.action = #selector(scopeChanged)
        filter.placeholderString = "Filter"
        filter.sendsSearchStringImmediately = true
        filter.target = self
        filter.action = #selector(filterChanged)
        filter.widthAnchor.constraint(equalToConstant: 180).isActive = true
        let copy = NSButton(title: Words.copy, target: nil, action: nil)
        copy.onClick { [weak self] in self?.copyLog(dataOnly: false) }
        let copyData = NSButton(title: "Copy data only", target: nil, action: nil)
        copyData.onClick { [weak self] in self?.copyLog(dataOnly: true) }
        let save = NSButton(title: "Save\u{2026}", target: nil, action: nil)
        save.onClick { [weak self] in self?.saveLog() }
        let clear = NSButton(title: "Clear", target: nil, action: nil)
        clear.onClick { [weak self] in
            guard let self else { return }
            self.store.clearLog(session: self.scope.selectedSegment == 0 ? self.selected?.id : nil)
        }
        for button in [copy, copyData, save, clear] { button.bezelStyle = .push }
        let logButtons = NSStackView(views: [scope, filter, NSView(), copy, copyData, save, clear])
        filter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        logButtons.spacing = 8

        logView.isEditable = false
        logView.isRichText = true
        logView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        logView.textContainerInset = NSSize(width: 6, height: 6)
        logView.setAccessibilityLabel("Protocol log")
        let logScroll = NSTextView.scrollableTextView()
        logScroll.documentView = logView
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]
        logScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(logScrolled), name: NSView.boundsDidChangeNotification, object: logScroll.contentView)

        let top = NSStackView(views: [counters, tableScroll])
        top.orientation = .vertical
        top.spacing = 8
        top.alignment = .leading
        top.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        let bottom = NSStackView(views: [logButtons, logScroll])
        bottom.orientation = .vertical
        bottom.spacing = 8
        bottom.alignment = .leading
        bottom.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
        for (stack, views) in [(top, [counters, tableScroll]), (bottom, [logButtons, logScroll])] {
            for item in views { item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(top)
        split.addArrangedSubview(bottom)
        split.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            split.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            split.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            split.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            // the counters and five sessions at least; the log takes the rest and every change of the window's size
            top.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            bottom.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
        ])
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow - 1, forSubviewAt: 1)
    }

    private var selected: SessionInfo? {
        table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow] : nil
    }

    private var reloading = false

    func refresh() {
        let selectedId = selected?.id
        rows = store.ordered
        // the selection is put back without telling the delegate, which would refresh again
        reloading = true
        table.reloadData()
        if let selectedId, let index = rows.firstIndex(where: { $0.id == selectedId }) {
            table.selectRowIndexes([index], byExtendingSelection: false)
        }
        reloading = false
        updateButtons()
        if store.generation != shownGeneration { showLog() }
    }

    private func updateButtons() {
        let open = selected.map { !$0.closed } ?? false
        disconnect.isEnabled = open
        inject.isEnabled = open && selected?.kind == "imap"
        clearClosed.isEnabled = rows.contains(where: \.closed)
    }

    private func refreshStats() {
        app.sidecar.send("stats") { [weak self] reply in
            guard let self, case .success(let value) = reply, let stats = value as? [String: Any] else {
                self?.counters.stringValue = ""
                return
            }
            self.counters.stringValue = statsLine(stats)
        }
    }

    /// The lines the log shows: of the selected session or all, matching the filter
    private var shownLines: [LogLine] {
        let session = scope.selectedSegment == 0 ? selected?.id : nil
        let needle = filter.stringValue.lowercased()
        return store.lines.filter { line in
            (scope.selectedSegment == 1 || line.session == session) && (needle.isEmpty || line.text.lowercased().contains(needle))
        }
    }

    private func showLog() {
        shownGeneration = store.generation
        let lines = shownLines.suffix(5000)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let text = NSMutableAttributedString()
        let showSession = scope.selectedSegment == 1
        for line in lines {
            let who = line.direction == "in" ? "C:" : line.direction == "out" ? "S:" : "  "
            let color: NSColor = line.direction == "in" ? .systemBlue : line.direction == "out" ? .labelColor : .secondaryLabelColor
            let prefix = formatter.string(from: line.time) + (showSession ? " \(sessionTitle(line.session).padding(toLength: 8, withPad: " ", startingAt: 0))" : "") + " \(who) "
            let paragraph = hangingIndent(prefix, font: font)
            text.append(NSAttributedString(string: prefix, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            text.append(NSAttributedString(string: line.text + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
        }
        replacingLog = true
        logView.textStorage?.setAttributedString(text)
        if lines.isEmpty {
            logView.textStorage?.setAttributedString(NSAttributedString(string: "No traffic yet.", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        replacingLog = false
        if followsEnd { scrollLogToEnd() }
    }

    /// Scrolls to the newest line once the text and the view are laid out (the view may only now come on screen)
    private func scrollLogToEnd() {
        Task { @MainActor [weak self] in
            guard let self, let container = self.logView.textContainer else { return }
            self.logView.layoutManager?.ensureLayout(for: container)
            self.replacingLog = true
            self.logView.scrollToEndOfDocument(nil)
            self.replacingLog = false
        }
    }

    /// The user scrolled: the log follows its newest line again when they are back at its end
    @objc private func logScrolled() {
        guard !replacingLog, let clip = logView.enclosingScrollView?.contentView else { return }
        followsEnd = clip.bounds.maxY >= logView.frame.height - 24
    }

    @objc private func scopeChanged() { showLog() }
    @objc private func filterChanged() { showLog() }

    private func copyLog(dataOnly: Bool) {
        copyToClipboard(logText(shownLines, dataOnly: dataOnly))
    }

    private func saveLog() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "protocol-log.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? logText(shownLines, dataOnly: false).write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func clearClosedSessions() { store.clearClosed() }

    @objc private func disconnectSelected() {
        guard let session = selected, !session.closed else { return }
        app.sidecar.send("disconnect", ["id": session.id]) { [weak self] reply in self?.app.report(reply) }
    }

    @objc private func injectRaw() {
        guard let session = selected, !session.closed, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Send raw data to \(session.title)"
        alert.informativeText = "The line goes to the client as it is, the server adds CRLF."
        let field = NSTextField(string: "* OK [ALERT] Server maintenance in 5 minutes")
        field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.app.sidecar.send("inject", ["id": session.id, "data": field.stringValue]) { reply in self?.app.report(reply) }
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let session = rows[row]
        let time = DateFormatter()
        time.timeStyle = .medium
        let text: String = switch tableColumn?.identifier.rawValue {
        case "session": session.title
        case "user": session.user ?? ""
        case "state": session.closed ? "Closed" : session.state
        case "mailbox": session.mailbox ?? ""
        case "tls": session.secure ? "TLS" : ""
        case "address": session.remoteAddress ?? ""
        case "started": time.string(from: session.started)
        default: ""
        }
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        // closed sessions are quieter, still readable (secondary, not tertiary, for the contrast of WCAG AA)
        label.textColor = session.closed ? .secondaryLabelColor : .labelColor
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        updateButtons()
        showLog()
    }
}

/// The IMAP counters as one line, after "IMAP:": sessions, logins, commands with NO and BAD, the latency, the traffic
func statsLine(_ stats: [String: Any]) -> String {
    let commands = stats["commands"] as? [String: Any] ?? [:]
    let bytes = stats["bytes"] as? [String: Any] ?? [:]
    let latency = stats["latency"] as? [String: Any] ?? [:]
    let formatter = ByteCountFormatter()
    formatter.countStyle = .binary
    formatter.allowsNonnumericFormatting = false
    let size = { (value: Any?) -> String in formatter.string(fromByteCount: Int64(value as? Int ?? 0)) }
    func count(_ value: Any?, _ word: String) -> String {
        let number = value as? Int ?? 0
        return "\(number) \(word)\(number == 1 ? "" : "s")"
    }
    var parts = [
        "IMAP: " + count(stats["sessions"], "session"),
        count(stats["logins"], "login"),
        "\(count(commands["total"], "command")) (\(commands["NO"] as? Int ?? 0) NO, \(commands["BAD"] as? Int ?? 0) BAD)",
    ]
    if let p95 = latency["p95"] as? Double {
        parts.append(String(format: "p95 %.2f ms", p95))
    }
    parts.append("in \(size(bytes["in"])), out \(size(bytes["out"]))")
    return parts.joined(separator: "  \u{00B7}  ")
}
