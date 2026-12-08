// Connections (docs/design.md): the IMAP counters, the sessions (open ones first, closed ones grayed) and the protocol
// log of the selected session or of all of them. The sessions and the log are kept by the app (ConnectionsStore) while
// another section shows, so nothing is lost.
import AppKit
import UniformTypeIdentifiers

/// A session as the sidecar describes it (the session event)
struct SessionInfo {
    var id: String
    /// what the shells call it, IMAP 3
    var title: String
    var kind: String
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
        title = data["title"] as? String ?? previous?.title ?? id
        kind = data["kind"] as? String ?? previous?.kind ?? "imap"
        user = data["user"] as? String ?? previous?.user
        state = data["state"] as? String ?? previous?.state ?? ""
        mailbox = data["mailbox"] as? String
        secure = data["secure"] as? Bool ?? previous?.secure ?? false
        remoteAddress = data["remoteAddress"] as? String ?? previous?.remoteAddress
        started = (data["started"] as? String).flatMap(parseISODate) ?? previous?.started ?? Date()
        closed = data["type"] as? String == "close"
    }
}

/// A line of the protocol log
struct LogLine {
    /// its place in the log, growing with every line, so a view appends the lines after the last one it showed
    let seq: Int
    let session: String
    /// the session as the list names it (IMAP 3), app and oauth for the lines of the app and the OAuth provider
    let title: String
    /// in (from the client), out (from the server) or ui (a change made in the app)
    let direction: String
    let text: String
    /// the text in lower case, for the filter
    let lower: String
    let time: Date

    var who: String { direction == "in" ? "C:" : direction == "out" ? "S:" : "  " }
}

/// The sessions and the protocol log, fed by the sidecar's session and trace events
@MainActor
final class ConnectionsStore {
    /// past this many lines the oldest go, down to `keptLines` at once
    static let maxLines = 20_000
    static let keptLines = 18_000

    private(set) var sessions: [SessionInfo] = []
    private(set) var lines: [LogLine] = []
    /// grows when the sessions change, so the list refills only then
    private(set) var sessionsGeneration = 0
    /// grows when lines go away (Clear, the trim), so a view shows the log again instead of appending to it
    private(set) var resetGeneration = 0
    private var nextSeq = 0
    var onChange: (() -> Void)?
    private var scheduled = false

    func session(_ data: [String: Any]) {
        let id = data["id"] as? String
        let index = sessions.firstIndex { $0.id == id }
        guard let info = SessionInfo(data, previous: index.map { sessions[$0] }) else { return }
        if let index { sessions[index] = info } else { sessions.append(info) }
        sessionsGeneration += 1
        changed()
    }

    func trace(_ data: [String: Any]) {
        guard let id = data["id"] as? String, let text = data["text"] as? String else { return }
        let time = (data["time"] as? String).flatMap(parseISODate) ?? Date()
        let direction = data["direction"] as? String ?? "out"
        let title = data["title"] as? String ?? id
        // CRLF is one Character in Swift, isNewline takes it as well as a bare LF or CR
        for part in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = String(part)
            lines.append(LogLine(seq: nextSeq, session: id, title: title, direction: direction, text: line, lower: line.lowercased(), time: time))
            nextSeq += 1
        }
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.keptLines)
            resetGeneration += 1
        }
        changed()
    }

    func clearClosed() {
        sessions.removeAll { $0.closed }
        sessionsGeneration += 1
        changed()
    }

    func clearLog(session: String?) {
        lines.removeAll { session == nil || $0.session == session }
        resetGeneration += 1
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

/// The time of a log line, 14:03:07.512
let logTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter
}()

/// What goes before a log line's text: its time, with all sessions its session, and C: or S:
func logPrefix(_ line: LogLine, showSession: Bool) -> String {
    logTimeFormatter.string(from: line.time) + (showSession ? " \(line.title.padding(toLength: 8, withPad: " ", startingAt: 0))" : "") + " \(line.who) "
}

/// Writes log lines as text: with the time and C: or S: before each line, or the protocol data only
func logText(_ lines: [LogLine], dataOnly: Bool) -> String {
    lines.map { dataOnly ? $0.text : logPrefix($0, showSession: false) + $0.text }.joined(separator: "\n")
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
    private var shownSessions = -1
    /// what the log shows: the reset it was built after and the last line in it
    private var shownReset = -1
    private var shownSeq = -1
    private var filterTask: Task<Void, Never>?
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
        // the counters come from the timer, not from every line of the log
        store.onChange = { [weak self] in self?.refresh() }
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
        counters.setAccessibilityName("IMAP counters")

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
        table.setAccessibilityName("Sessions")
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
        filter.setAccessibilityName("Filter the log")
        filter.sendsSearchStringImmediately = true
        filter.target = self
        filter.action = #selector(filterTyped)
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
        logView.setAccessibilityName("Protocol log")
        let logScroll = NSTextView.scrollableTextView()
        logScroll.documentView = logView
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]
        // only the user's scrolling decides whether the log follows, not the layout of a view coming on screen
        for name in [NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(logScrolled), name: name, object: logScroll)
        }
        // the text and the view get their sizes later than the text is set: the end is kept in sight as they change
        for view in [logView, logScroll.contentView] as [NSView] {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(logResized), name: NSView.frameDidChangeNotification, object: view)
        }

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
        if store.sessionsGeneration != shownSessions {
            shownSessions = store.sessionsGeneration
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
            // a session that opened or closed changes the counters: they are asked for now, not at the next tick
            refreshStats()
        }
        if store.resetGeneration != shownReset {
            showLog()
        } else {
            appendLog()
        }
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
            self.counters.stringValue = stats["line"] as? String ?? ""
        }
    }

    /// Whether a line belongs in the log: of the selected session or all, matching the filter
    private func shows(_ line: LogLine, session: String?, needle: String) -> Bool {
        (scope.selectedSegment == 1 || line.session == session) && (needle.isEmpty || line.lower.contains(needle))
    }

    /// The lines the log shows: of the selected session or all, matching the filter
    private var shownLines: [LogLine] {
        let session = selected?.id
        let needle = filter.stringValue.lowercased()
        return store.lines.filter { shows($0, session: session, needle: needle) }
    }

    private let logFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

    /// The lines as the log shows them: the prefix quieter, the client's lines in the accent color; one paragraph
    /// style for all, the prefix has the same width on every line
    private func logLines(_ lines: some Sequence<LogLine>) -> NSAttributedString {
        let showSession = scope.selectedSegment == 1
        let text = NSMutableAttributedString()
        var paragraph: NSParagraphStyle?
        for line in lines {
            let prefix = logPrefix(line, showSession: showSession)
            let style = paragraph ?? hangingIndent(prefix, font: logFont)
            paragraph = style
            let color: NSColor = line.direction == "in" ? .systemBlue : line.direction == "out" ? .labelColor : .secondaryLabelColor
            text.append(
                NSAttributedString(string: prefix, attributes: [.font: logFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
            text.append(NSAttributedString(string: line.text + "\n", attributes: [.font: logFont, .foregroundColor: color, .paragraphStyle: style]))
        }
        return text
    }

    /// Shows the log again from the store: after a clear or the trim, and when the filter, the scope or the selected
    /// session changed (the colors are the system's, they follow light and dark by themselves)
    private func showLog() {
        shownReset = store.resetGeneration
        shownSeq = store.lines.last?.seq ?? -1
        let lines = shownLines.suffix(5000)
        replacingLog = true
        if lines.isEmpty {
            logView.textStorage?.setAttributedString(
                NSAttributedString(string: "No traffic yet.", attributes: [.font: logFont, .foregroundColor: NSColor.secondaryLabelColor]))
        } else {
            logView.textStorage?.setAttributedString(logLines(lines))
        }
        replacingLog = false
        if followsEnd { scrollLogToEnd() }
    }

    /// Adds the lines that came since the log was shown, nothing else is laid out again
    private func appendLog() {
        let last = shownSeq
        guard let newest = store.lines.last?.seq, newest > last else { return }
        shownSeq = newest
        let start = store.lines.firstIndex { $0.seq > last } ?? store.lines.count
        let session = selected?.id
        let needle = filter.stringValue.lowercased()
        let added = store.lines[start...].filter { shows($0, session: session, needle: needle) }
        guard !added.isEmpty else { return }
        replacingLog = true
        // the "No traffic yet." note goes with the first line
        if logView.string == "No traffic yet." { logView.string = "" }
        logView.textStorage?.append(logLines(added))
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

    @objc private func logResized() {
        guard followsEnd, !replacingLog else { return }
        replacingLog = true
        logView.scrollToEndOfDocument(nil)
        replacingLog = false
    }

    /// The user scrolled: the log follows its newest line again when they are back at its end
    @objc private func logScrolled() {
        guard !replacingLog, let clip = logView.enclosingScrollView?.contentView else { return }
        followsEnd = clip.bounds.maxY >= logView.frame.height - 24
    }

    @objc private func scopeChanged() { showLog() }

    /// The filter applies once the typing pauses for 150 ms, a long log is not filtered on every key
    @objc private func filterTyped() {
        filterTask?.cancel()
        filterTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.showLog()
        }
    }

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
        window.prompt(
            title: "Send raw data to \(session.title)", text: "The line goes to the client as it is, the server adds CRLF.",
            label: "Data", value: "* OK [ALERT] Server maintenance in 5 minutes", action: "Send", width: 360
        ) { [weak self] data in
            self?.app.sidecar.send("inject", ["id": session.id, "data": data]) { reply in self?.app.report(reply) }
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let session = rows[row]
        let text: String =
            switch tableColumn?.identifier.rawValue {
            case "session": session.title
            case "user": session.user ?? ""
            case "state": session.closed ? "Closed" : session.state
            case "mailbox": session.mailbox ?? ""
            case "tls": session.secure ? "TLS" : ""
            case "address": session.remoteAddress ?? ""
            case "started": Self.startedFormatter.string(from: session.started)
            default: ""
            }
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        // closed sessions are quieter, still readable (secondary, not tertiary, for the contrast of WCAG AA)
        label.textColor = session.closed ? .secondaryLabelColor : .labelColor
        return label
    }

    private static let startedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        return formatter
    }()

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        updateButtons()
        showLog()
    }
}
