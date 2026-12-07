// Messages (docs/design.md): the mailboxes of the test accounts in three panes, as Apple Mail lays them out. The
// account pop-up over the folders (the account's mailboxes with their unread counts, then the Outbox of what clients
// sent over SMTP), the message list (unread dot, flag, attachment, sender, subject, date, size; a search field over
// it) and the reading pane (MessageReader). The actions run over the selection from the bar above the panes, the
// list's context menu and the keyboard; Structure and Source show the message the way a client and the server see it.
// The sidecar does the work (docs/protocol.md) and its store events refresh what changed.
import AppKit
import UniformTypeIdentifiers

/// Where the Messages section was: the account, the folder and the open message, kept while the app runs so the
/// section comes back as it was left
struct MessagesPlace {
    var account: String?
    var path = "INBOX"
    var uid: Int?
}

/// The .eml type for the open panel and dropped files
let emlType = UTType(filenameExtension: "eml") ?? .data

/// An item of the folder list that is not a mailbox: a group heading or the Outbox
private final class FolderListItem {
    let title: String
    init(_ title: String) { self.title = title }
}

/// The message list: Delete and the keys of Apple Mail act on the selection
final class MessageTable: NSTableView {
    var onKey: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

@MainActor
final class MessagesView: NSObject, FullSectionView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSMenuDelegate {
    let view = NSView()
    private unowned let app: AppController

    // the folder pane
    private let accountPopup = NSPopUpButton()
    let folders = NSOutlineView()
    private let mailboxesGroup = FolderListItem("Mailboxes")
    private let smtpGroup = FolderListItem("SMTP")
    private let outboxItem = FolderListItem("Outbox")
    private var roots: [MailboxNode] = []
    private(set) var mailboxes: [MailboxInfo] = []
    private var accounts: [String] = []
    private var outboxUnseen = 0
    private var outboxTotal = 0
    private var selectingFolder = false

    // the list
    let search = NSSearchField()
    let table = MessageTable()
    private let folderTitle = NSTextField(labelWithString: "")
    private let folderCount = NSTextField(labelWithString: "")
    private let sortButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private var allMessages: [MessageSummary] = []
    private(set) var rows: [MessageSummary] = []
    private var sortKey = MessageSort.date
    private var sortAscending = false
    private var reloading = false
    private var listLoaded = false

    // the reading pane
    let reader: MessageReader

    // the actions
    private var actionButtons: [String: NSButton] = [:]

    // refreshes asked for by store events, run together a moment later
    private var pendingMailboxes = false
    private var pendingList = false
    private var pendingOutbox = false
    private var refreshScheduled = false

    private var place: MessagesPlace {
        get { app.messagesPlace }
        set { app.messagesPlace = newValue }
    }

    var path: String { place.path }
    var account: String? { place.account }

    init(app: AppController) {
        self.app = app
        reader = MessageReader(app: app)
        super.init()
        reader.owner = self
        build()
        app.onStoreEvent = { [weak self] data in self?.storeEvent(data) }
        var users: [String]?
        app.state.observe { [weak self] in
            guard let self else { return }
            self.reader.preview.setAppearance(messagesAsSent: self.app.state.messagesAsSent)
            // the test accounts changed in the settings: the pop-up follows
            let names = (self.app.state.config["users"] as? [[String: Any]] ?? []).compactMap { $0["username"] as? String }
            if users != names {
                users = names
                self.loadAccounts()
            }
        }
    }

    func stop() {
        app.onStoreEvent = nil
    }

    // MARK: - Building

    private func build() {
        let actions = buildActions()
        let split = PanesSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        let folderPane = buildFolderPane()
        let listPane = buildListPane()
        split.addArrangedSubview(folderPane)
        split.addArrangedSubview(listPane)
        split.addArrangedSubview(reader.view)
        split.autosaveName = "MessagesSplit"
        let line = SeparatorLine()
        for item in [actions, line, split] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        func atLeast(_ anchor: NSLayoutDimension, _ value: CGFloat) -> NSLayoutConstraint {
            let constraint = anchor.constraint(greaterThanOrEqualToConstant: value)
            constraint.priority = .defaultHigh
            return constraint
        }
        NSLayoutConstraint.activate([
            actions.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            actions.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            actions.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            line.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 6),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.topAnchor.constraint(equalTo: line.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            atLeast(folderPane.widthAnchor, 140), atLeast(listPane.widthAnchor, 240), atLeast(reader.view.widthAnchor, 260),
        ])
        // the reading pane takes what the window gains or loses, the folders and the list keep their widths
        split.setHoldingPriority(.defaultLow + 2, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow + 1, forSubviewAt: 1)
        split.setHoldingPriority(.defaultLow - 1, forSubviewAt: 2)
        split.firstLayout = { split in
            // the panes start at the widths of Apple Mail, unless the user moved the dividers before
            guard UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MessagesSplit") == nil else { return }
            let folders: CGFloat = 175
            let list = min(320, max(240, (split.bounds.width - folders) * 0.45))
            split.setPosition(folders, ofDividerAt: 0)
            split.setPosition(folders + split.dividerThickness + list, ofDividerAt: 1)
        }
        updateActions()
    }

    /// An action of the bar: an icon of shell/icons that shows its border under the pointer, with its name as tip
    private func actionButton(_ id: String, icon: String, _ title: String, _ handler: @escaping () -> Void) -> NSButton {
        let button = NSButton(image: Icons.image(icon), target: nil, action: nil)
        button.bezelStyle = .texturedRounded
        button.isBordered = true
        button.showsBorderOnlyWhileMouseInside = true
        button.imagePosition = .imageOnly
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.onClick(handler)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        actionButtons[id] = button
        return button
    }

    private func buildActions() -> NSView {
        func gap() -> NSView {
            let spacer = NSView()
            spacer.widthAnchor.constraint(equalToConstant: 10).isActive = true
            return spacer
        }
        let views: [NSView] = [
            actionButton("compose", icon: "compose", "New message") { [weak self] in self?.compose() },
            actionButton("import", icon: "arrow_import", "Import .eml files") { [weak self] in self?.importFiles() },
            gap(),
            actionButton("delete", icon: "delete", "Delete") { [weak self] in self?.deleteSelected() },
            actionButton("read", icon: "mail_read", "Mark as read") { [weak self] in self?.toggleRead() },
            actionButton("flag", icon: "flag", "Flag") { [weak self] in self?.toggleFlag() },
            actionButton("move", icon: "folder_arrow_right", "Move to") { [weak self] in self?.showMoveMenu() },
            gap(),
            actionButton("structure", icon: "text_bullet_list_tree", "Show structure") { [weak self] in self?.showStructure() },
            actionButton("source", icon: "code", "Show source") { [weak self] in self?.showSource() },
            actionButton("save", icon: "save", "Save as .eml") { [weak self] in self?.saveSelected() },
            NSView(),
        ]
        let stack = NSStackView(views: views)
        stack.spacing = 2
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        return stack
    }

    private func buildFolderPane() -> NSView {
        accountPopup.target = self
        accountPopup.action = #selector(accountChanged)
        accountPopup.setAccessibilityLabel("Test account")
        accountPopup.toolTip = "Each test account has mailboxes of its own"
        let column = NSTableColumn(identifier: .init("folder"))
        folders.addTableColumn(column)
        folders.outlineTableColumn = column
        folders.headerView = nil
        folders.style = .sourceList
        folders.floatsGroupRows = false
        folders.rowSizeStyle = .default
        folders.indentationPerLevel = 12
        folders.dataSource = self
        folders.delegate = self
        folders.setAccessibilityLabel("Folders")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        folders.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = folders
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let pane = NSView()
        for item in [accountPopup, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(item)
        }
        NSLayoutConstraint.activate([
            accountPopup.topAnchor.constraint(equalTo: pane.topAnchor, constant: 8),
            accountPopup.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            accountPopup.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: accountPopup.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        return pane
    }

    private func buildListPane() -> NSView {
        folderTitle.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .bold)
        folderTitle.lineBreakMode = .byTruncatingTail
        folderTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderCount.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        folderCount.textColor = .secondaryLabelColor
        folderCount.lineBreakMode = .byTruncatingTail
        folderCount.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.placeholderString = Words.search
        search.toolTip = "Finds messages by sender, subject and recipients"
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged)
        search.setAccessibilityLabel("Search messages")
        sortButton.pullsDown = true
        sortButton.isBordered = false
        sortButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sortButton.contentTintColor = .secondaryLabelColor
        sortButton.setAccessibilityLabel("Sort messages")
        sortButton.menu?.delegate = self
        sortButton.menu?.autoenablesItems = false
        sortButton.setContentHuggingPriority(.required, for: .horizontal)
        updateSortTitle()

        let column = NSTableColumn(identifier: .init("message"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 46
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Messages")
        table.registerForDraggedTypes([.fileURL])
        table.onKey = { [weak self] event in self?.key(event) ?? false }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let counts = NSStackView(views: [folderCount, sortButton])
        counts.spacing = 6
        let titles = NSStackView(views: [folderTitle, counts])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        counts.widthAnchor.constraint(equalTo: titles.widthAnchor).isActive = true
        let pane = NSView()
        for item in [titles, search, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(item)
        }
        NSLayoutConstraint.activate([
            titles.topAnchor.constraint(equalTo: pane.topAnchor, constant: 8),
            titles.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            titles.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            search.topAnchor.constraint(equalTo: titles.bottomAnchor, constant: 8),
            search.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        return pane
    }

    // MARK: sort

    private static let sortNames: [(MessageSort, String)] = [
        (.date, "Date"), (.sender, "Sender"), (.subject, "Subject"), (.size, "Size"), (.flagged, "Flagged"), (.unread, "Unread"),
    ]

    private var sortTitle: String { "Sort by \((Self.sortNames.first { $0.0 == sortKey }?.1 ?? "Date").lowercased())" }

    private func updateSortTitle() {
        let name = Self.sortNames.first { $0.0 == sortKey }?.1 ?? "Date"
        sortButton.removeAllItems()
        sortButton.addItem(withTitle: sortTitle)
        sortButton.toolTip = "Sorted by \(name.lowercased()), \(sortAscending ? "ascending" : "descending")"
    }

    /// The sort menu: the keys, then the direction, each with a check mark on the one in use
    private func buildSortMenu(_ menu: NSMenu) {
        menu.addItem(withTitle: sortTitle, action: nil, keyEquivalent: "")
        for (key, name) in Self.sortNames {
            let item = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
            item.state = key == sortKey ? .on : .off
            item.onSelect { [weak self] in
                // a new key sorts the way people look first: newest, largest, flagged and unread on top
                self?.sort(by: key, ascending: [.sender, .subject].contains(key))
            }
        }
        menu.addItem(.separator())
        for (ascending, name) in [(true, "Ascending"), (false, "Descending")] {
            let item = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
            item.state = ascending == sortAscending ? .on : .off
            item.onSelect { [weak self] in
                guard let self else { return }
                self.sort(by: self.sortKey, ascending: ascending)
            }
        }
    }

    func sort(by key: MessageSort, ascending: Bool) {
        sortKey = key
        sortAscending = ascending
        updateSortTitle()
        applyRows(keeping: selectedUids)
    }

    // MARK: - Sidecar

    /// Calls a mailbox method on the account of the pop-up
    func call(_ method: String, _ params: [String: Any] = [:], _ done: ((Sidecar.Reply) -> Void)? = nil) {
        var params = params
        if let account = place.account { params["account"] = account }
        app.sidecar.send(method, params) { [weak self] reply in
            if let done { done(reply) } else { self?.app.report(reply) }
        }
    }

    // MARK: - Accounts

    private func loadAccounts() {
        app.sidecar.send("accounts") { [weak self] reply in
            guard let self, case .success(let value) = reply else { return }
            self.accounts = (value as? [[String: Any]] ?? []).compactMap { $0["user"] as? String }
            self.accountPopup.removeAllItems()
            self.accountPopup.addItems(withTitles: self.accounts)
            // the account chosen earlier stays while it exists, else the first one, which gets unaddressed mail
            let chosen = self.place.account.flatMap { self.accounts.firstIndex(of: $0) } ?? 0
            if !self.accounts.isEmpty {
                self.accountPopup.selectItem(at: chosen)
                if self.place.account != self.accounts[chosen] {
                    self.place = MessagesPlace(account: self.accounts[chosen])
                }
            }
            self.loadMailboxes()
            self.loadOutbox()
            self.loadMessages()
        }
    }

    @objc private func accountChanged() {
        let index = accountPopup.indexOfSelectedItem
        guard index >= 0, index < accounts.count, accounts[index] != place.account else { return }
        place = MessagesPlace(account: accounts[index])
        search.stringValue = ""
        reader.clear()
        allMessages = []
        applyRows(keeping: [])
        loadMailboxes()
        loadMessages()
    }

    // MARK: - Folders

    func loadMailboxes() {
        let account = place.account
        call("mailboxes") { [weak self] reply in
            guard let self, account == self.place.account, case .success(let value) = reply else { return }
            let list = (value as? [[String: Any]] ?? []).compactMap(MailboxInfo.init)
            self.mailboxes = list
            self.roots = mailboxTree(list)
            // the open folder went away (deleted, or renamed by a client): back to the Inbox
            if self.place.path != outboxPath, !list.contains(where: { $0.path == self.place.path }) {
                self.openFolder("INBOX")
            }
            self.reloadFolders()
        }
    }

    private func loadOutbox() {
        app.sidecar.send("outboxStatus") { [weak self] reply in
            guard let self, case .success(let value) = reply, let status = value as? [String: Any] else { return }
            self.outboxUnseen = status["unseen"] as? Int ?? 0
            self.outboxTotal = status["messages"] as? Int ?? 0
            self.reloadFolders()
        }
    }

    private func reloadFolders() {
        selectingFolder = true
        folders.reloadData()
        folders.expandItem(nil, expandChildren: true)
        let item: Any? = place.path == outboxPath ? outboxItem : node(for: place.path)
        let row = item.map { folders.row(forItem: $0) } ?? -1
        if row >= 0 { folders.selectRowIndexes([row], byExtendingSelection: false) }
        selectingFolder = false
        updateTitle()
    }

    private func node(for path: String, in nodes: [MailboxNode]? = nil) -> MailboxNode? {
        for node in nodes ?? roots {
            if node.info.path == path { return node }
            if let found = self.node(for: path, in: node.children) { return found }
        }
        return nil
    }

    var currentMailbox: MailboxInfo? { mailboxes.first { $0.path == place.path } }

    private var isOutbox: Bool { place.path == outboxPath }

    private func updateTitle() {
        folderTitle.stringValue = isOutbox ? "Outbox" : currentMailbox?.name ?? place.path
        let total = allMessages.count
        let unseen = allMessages.filter { !$0.seen }.count
        var text = listLoaded ? (total == 1 ? "1 message" : "\(total) messages") : ""
        if listLoaded && unseen > 0 { text += ", \(unseen) unread" }
        folderCount.stringValue = text
    }

    /// Opens a folder of the list (or the Outbox) in the message list
    func openFolder(_ path: String) {
        guard path != place.path else { return }
        place.path = path
        place.uid = nil
        search.stringValue = ""
        reader.clear()
        allMessages = []
        listLoaded = false
        applyRows(keeping: [])
        reloadFolders()
        loadMessages()
    }

    // MARK: outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return 2 }
        if let group = item as? FolderListItem { return group === mailboxesGroup ? roots.count : group === smtpGroup ? 1 : 0 }
        return (item as? MailboxNode)?.children.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return index == 0 ? mailboxesGroup : smtpGroup }
        if let group = item as? FolderListItem { return group === mailboxesGroup ? roots[index] : outboxItem }
        return (item as! MailboxNode).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if let group = item as? FolderListItem { return group !== outboxItem }
        return !((item as? MailboxNode)?.children.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? FolderListItem).map { $0 !== outboxItem } ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        if let node = item as? MailboxNode { return node.info.selectable }
        return (item as? FolderListItem) === outboxItem
    }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { item is MailboxNode }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? FolderListItem, group !== outboxItem {
            let cell = NSTableCellView()
            let label = NSTextField(labelWithString: group.title)
            cell.textField = label
            cell.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
        let title: String
        let icon: String
        let unseen: Int
        if let node = item as? MailboxNode {
            title = node.info.name
            icon = node.info.icon
            unseen = node.info.unseen
        } else {
            title = "Outbox"
            icon = "mail_arrow_up"
            unseen = outboxUnseen
        }
        return folderCell(title: title, icon: icon, count: unseen)
    }

    /// A folder row as the sidebar draws its sections: the icon in the accent color, the name and the unread count
    private func folderCell(title: String, icon: String, count: Int) -> NSView {
        let cell = NSTableCellView()
        let image = NSImageView(image: Icons.image(icon))
        image.contentTintColor = .controlAccentColor
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        let badge = NSTextField(labelWithString: count > 0 ? "\(count)" : "")
        badge.textColor = .secondaryLabelColor
        badge.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        cell.imageView = image
        cell.textField = label
        for view in [image, label, badge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 18),
            image.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
            badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.setAccessibilityLabel(count > 0 ? "\(title), \(count) unread" : title)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selectingFolder else { return }
        let item = folders.item(atRow: folders.selectedRow)
        if let node = item as? MailboxNode {
            openFolder(node.info.path)
        } else if (item as? FolderListItem) === outboxItem {
            openFolder(outboxPath)
        }
    }

    // MARK: folder menu

    /// The folder of the row the context menu is for: nil for the empty space, the Outbox is outboxPath
    private var clickedFolderPath: String? {
        let item = folders.clickedRow >= 0 ? folders.item(atRow: folders.clickedRow) : nil
        if let node = item as? MailboxNode { return node.info.path }
        return (item as? FolderListItem) === outboxItem ? outboxPath : nil
    }

    private func buildFolderMenu(_ menu: NSMenu) {
        let path = clickedFolderPath
        if path == outboxPath {
            let empty = menu.addItem(withTitle: "Empty Outbox\u{2026}", action: nil, keyEquivalent: "")
            empty.onSelect { [weak self] in self?.emptyOutbox() }
            empty.isEnabled = outboxTotal > 0
            return
        }
        let mailbox = mailboxes.first { $0.path == path }
        let parent = mailbox.flatMap { $0.path.uppercased() == "INBOX" ? nil : $0 }
        menu.addItem(withTitle: parent.map { "New folder in \u{201C}\($0.name)\u{201D}\u{2026}" } ?? "New folder\u{2026}", action: nil, keyEquivalent: "")
            .onSelect { [weak self] in self?.newFolder(parent: parent) }
        guard let mailbox else { return }
        menu.addItem(.separator())
        let rename = menu.addItem(withTitle: "Rename\u{2026}", action: nil, keyEquivalent: "")
        rename.onSelect { [weak self] in self?.renameFolder(mailbox) }
        rename.isEnabled = mailbox.canRename
        let delete = menu.addItem(withTitle: "Delete\u{2026}", action: nil, keyEquivalent: "")
        delete.onSelect { [weak self] in self?.deleteFolder(mailbox) }
        delete.isEnabled = mailbox.canDelete
    }

    func newFolder(parent: MailboxInfo?) {
        promptSheet(title: parent.map { "New folder in \u{201C}\($0.name)\u{201D}" } ?? "New folder", label: "Name", value: "", action: "Create") { [weak self] name in
            guard let self else { return }
            var params: [String: Any] = ["name": name]
            if let parent { params["parent"] = parent.path } else { params["parent"] = NSNull() }
            self.call("createMailbox", params)
        }
    }

    private func renameFolder(_ mailbox: MailboxInfo) {
        promptSheet(title: "Rename \u{201C}\(mailbox.name)\u{201D}", label: "Name", value: mailbox.name, action: "Rename") { [weak self] name in
            guard let self, name != mailbox.name else { return }
            self.call("renameMailbox", ["path": mailbox.path, "name": name]) { [weak self] reply in
                guard let self else { return }
                if case .success(let value) = reply, mailbox.path == self.place.path, let newPath = (value as? [String: Any])?["path"] as? String {
                    self.place.path = newPath
                }
                self.app.report(reply)
            }
        }
    }

    private func deleteFolder(_ mailbox: MailboxInfo) {
        confirm(title: "Delete the folder \u{201C}\(mailbox.name)\u{201D}?", text: "Every message in it is deleted too. Clients that have it open are told it went away.",
                action: "Delete") { [weak self] in
            self?.call("deleteMailbox", ["path": mailbox.path])
        }
    }

    private func emptyOutbox() {
        confirm(title: "Empty the Outbox?", text: "Every message mail clients sent is deleted.", action: "Empty Outbox") { [weak self] in
            self?.app.sidecar.send("emptyOutbox") { reply in self?.app.report(reply) }
        }
    }

    // MARK: - The list

    func loadMessages() {
        let path = place.path
        let account = place.account
        call("messages", ["path": path]) { [weak self] reply in
            guard let self, path == self.place.path, account == self.place.account else { return }
            let keep = self.listLoaded ? self.selectedUids : self.place.uid.map { [$0] } ?? []
            if case .success(let value) = reply {
                self.allMessages = (value as? [[String: Any]] ?? []).compactMap(MessageSummary.init)
            } else {
                self.allMessages = []
            }
            self.listLoaded = true
            self.applyRows(keeping: keep)
            self.updateTitle()
            // the open message went away (moved, expunged by a client)
            if let shown = self.reader.uid, !self.allMessages.contains(where: { $0.uid == shown }) {
                self.reader.clear()
                self.place.uid = nil
            }
            self.selectionChanged()
        }
    }

    var selectedUids: [Int] {
        table.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0].uid : nil }
    }

    var selectedMessages: [MessageSummary] {
        table.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0] : nil }
    }

    /// Fills the list from the messages, the search and the sort, with the messages of `uids` selected again
    private func applyRows(keeping uids: [Int]) {
        rows = sortMessages(filterMessages(allMessages, search.stringValue), by: sortKey, ascending: sortAscending)
        reloading = true
        table.reloadData()
        let indexes = IndexSet(uids.compactMap { uid in rows.firstIndex { $0.uid == uid } })
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        if let first = indexes.first { table.scrollRowToVisible(first) }
        reloading = false
        updateActions()
        table.enclosingScrollView?.documentView?.needsDisplay = true
        emptyNote()
    }

    private lazy var emptyLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        if let scroll = table.enclosingScrollView {
            scroll.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
                label.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 60),
                label.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),
            ])
        }
        return label
    }()

    /// Says why the list is empty: no messages, or none that match the search
    private func emptyNote() {
        let text: String
        if !listLoaded || !rows.isEmpty {
            text = ""
        } else if !allMessages.isEmpty {
            text = "No messages match \u{201C}\(search.stringValue)\u{201D}."
        } else {
            text = isOutbox ? "No mail sent yet. Mail that clients send after logging in shows here." : "No messages. Drop .eml files here to import them."
        }
        emptyLabel.stringValue = text
        emptyLabel.isHidden = text.isEmpty
    }

    @objc private func searchChanged() {
        applyRows(keeping: selectedUids)
        selectionChanged()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let cell = tableView.makeView(withIdentifier: MessageRowView.identifier, owner: nil) as? MessageRowView ?? MessageRowView()
        let message = rows[row]
        cell.show(message)
        cell.onToggleSeen = { [weak self] in self?.setFlags([message.uid], "\\Seen", add: !message.seen) }
        cell.onToggleFlag = { [weak self] in self?.setFlags([message.uid], "\\Flagged", add: !message.flagged) }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        selectionChanged()
    }

    /// One message selected opens it in the reading pane, marked as read
    private func selectionChanged() {
        updateActions()
        let selected = selectedUids
        if selected.count == 1 {
            place.uid = selected[0]
            if reader.uid != selected[0] { reader.open(path: place.path, uid: selected[0]) }
        } else {
            place.uid = nil
            reader.showSelectionCount(selected.count)
        }
    }

    // MARK: drop

    private func emlFiles(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { $0.pathExtension.lowercased() == "eml" }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard !emlFiles(info).isEmpty else { return [] }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let files = emlFiles(info)
        guard !files.isEmpty else { return false }
        importFiles(files)
        return true
    }

    // MARK: - Actions

    private func updateActions() {
        let selected = selectedMessages
        let one = selected.count == 1
        let any = !selected.isEmpty
        actionButtons["delete"]?.isEnabled = any
        actionButtons["read"]?.isEnabled = any
        actionButtons["flag"]?.isEnabled = any
        actionButtons["move"]?.isEnabled = any
        actionButtons["structure"]?.isEnabled = one
        actionButtons["source"]?.isEnabled = one
        actionButtons["save"]?.isEnabled = one
        // the toggles say what a click does
        let markRead = selected.isEmpty || selected.contains { !$0.seen }
        actionButtons["read"]?.image = Icons.image(markRead ? "mail_read" : "mail_unread")
        actionButtons["read"]?.toolTip = markRead ? "Mark as read" : "Mark as unread"
        actionButtons["read"]?.setAccessibilityLabel(actionButtons["read"]?.toolTip)
        let flag = selected.isEmpty || selected.contains { !$0.flagged }
        actionButtons["flag"]?.toolTip = flag ? "Flag" : "Unflag"
        actionButtons["flag"]?.setAccessibilityLabel(actionButtons["flag"]?.toolTip)
        actionButtons["move"]?.toolTip = isOutbox ? "Deliver to a mailbox" : "Move to"
        actionButtons["compose"]?.toolTip = "New message in \(composeTarget.name)"
        actionButtons["import"]?.toolTip = "Import .eml files into \(isOutbox ? "the Outbox" : currentMailbox?.name ?? "the folder") (or drop them on the list)"
    }

    func setFlags(_ uids: [Int], _ flag: String, add: Bool) {
        guard !uids.isEmpty else { return }
        call("setFlags", ["path": place.path, "uids": uids, "flags": [flag], "mode": add ? "add" : "remove"])
    }

    func toggleRead() {
        let selected = selectedMessages
        setFlags(selected.map(\.uid), "\\Seen", add: selected.contains { !$0.seen })
    }

    func toggleFlag() {
        let selected = selectedMessages
        setFlags(selected.map(\.uid), "\\Flagged", add: selected.contains { !$0.flagged })
    }

    /// Delete moves to the Trash, deletes for good in the Trash and in the Outbox. The row after goes selected
    func deleteSelected() {
        let uids = selectedUids
        guard !uids.isEmpty else { return }
        let next = (table.selectedRowIndexes.last.map { $0 + 1 }).flatMap { $0 < rows.count ? rows[$0].uid : nil }
            ?? table.selectedRowIndexes.first.flatMap { $0 > 0 ? rows[$0 - 1].uid : nil }
        call("deleteMessages", ["path": place.path, "uids": uids]) { [weak self] reply in
            guard let self else { return }
            self.app.report(reply)
            if case .success = reply, let next, let index = self.rows.firstIndex(where: { $0.uid == next }) {
                self.table.selectRowIndexes([index], byExtendingSelection: false)
            }
        }
    }

    func move(_ uids: [Int], to target: String) {
        guard !uids.isEmpty, target != place.path else { return }
        call("moveMessages", ["path": place.path, "uids": uids, "target": target])
    }

    /// The mailboxes as a menu, each moving the selection there
    private func moveMenu(for uids: [Int]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ nodes: [MailboxNode], level: Int) {
            for node in nodes {
                let item = menu.addItem(withTitle: node.info.name, action: nil, keyEquivalent: "")
                item.image = Icons.image(node.info.icon)
                item.indentationLevel = level
                item.isEnabled = node.info.selectable && node.info.path != place.path
                let path = node.info.path
                item.onSelect { [weak self] in self?.move(uids, to: path) }
                add(node.children, level: level + 1)
            }
        }
        add(roots, level: 0)
        return menu
    }

    private func showMoveMenu() {
        guard let button = actionButtons["move"] else { return }
        moveMenu(for: selectedUids).popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    /// Where New message puts the message: the open folder (the Outbox too), else Drafts
    var composeTarget: (path: String, name: String, drafts: Bool) {
        if isOutbox { return (outboxPath, "the Outbox", false) }
        if let mailbox = currentMailbox, mailbox.selectable {
            return (mailbox.path, mailbox.name, mailbox.specialUse == "\\Drafts")
        }
        let drafts = mailboxes.first { $0.specialUse == "\\Drafts" }
        return (drafts?.path ?? "INBOX", drafts?.name ?? "Inbox", drafts != nil)
    }

    func compose() {
        guard let window = view.window else { return }
        let target = composeTarget
        let sheet = ComposeSheet(target: target.name, from: accountAddress(place.account ?? "testuser"))
        sheet.onSend = { [weak self] values in
            guard let self else { return }
            var params = values
            params["path"] = target.path
            // a draft is a draft, and the writer has read it
            if target.drafts { params["flags"] = ["\\Draft", "\\Seen"] }
            self.call("composeMessage", params)
        }
        sheet.begin(on: window)
    }

    func importFiles(_ files: [URL]? = nil) {
        guard let files else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [emlType]
            panel.allowsMultipleSelection = true
            panel.message = "Choose .eml files to add to \(isOutbox ? "the Outbox" : currentMailbox?.name ?? "the folder")."
            guard let window = view.window else { return }
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK else { return }
                self?.importFiles(panel.urls)
            }
            return
        }
        call("importMessages", ["path": place.path, "files": files.map(\.path)])
    }

    func saveSelected() {
        guard let message = selectedMessages.first, selectedUids.count == 1, let window = view.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [emlType]
        panel.nameFieldStringValue = emlFileName(message.subject)
        let path = place.path
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.call("saveMessage", ["path": path, "uid": message.uid, "file": url.path])
        }
    }

    func showSource() {
        guard selectedUids.count == 1, let message = selectedMessages.first, let window = view.window else { return }
        call("messageSource", ["path": place.path, "uid": message.uid]) { [weak self] reply in
            guard let self else { return }
            guard case .success(let value) = reply, let html = (value as? [String: Any])?["sourceHtml"] as? String else {
                self.app.report(reply)
                return
            }
            SourceSheet(title: message.subject.isEmpty ? "(no subject)" : message.subject, html: html, messagesAsSent: self.app.state.messagesAsSent)
                .begin(on: window)
        }
    }

    /// The message the way IMAP describes it: its parts with their section numbers, its header fields, its BODYSTRUCTURE
    func showStructure() {
        guard selectedUids.count == 1, let message = selectedMessages.first, let window = view.window else { return }
        call("messageStructure", ["path": place.path, "uid": message.uid]) { [weak self] reply in
            guard let self else { return }
            guard case .success(let value) = reply, let structure = value as? [String: Any] else {
                self.app.report(reply)
                return
            }
            StructureSheet(title: message.subject.isEmpty ? "(no subject)" : message.subject, structure: structure).begin(on: window)
        }
    }

    /// The keys of the list: Delete and Backspace delete, Shift-Command-U marks read or unread, Shift-Command-L flags
    private func key(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        if modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            deleteSelected()
            return true
        }
        if modifiers == [.command, .shift] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "u": toggleRead(); return true
            case "l": toggleFlag(); return true
            default: break
            }
        }
        return false
    }

    // MARK: list menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === sortButton.menu {
            buildSortMenu(menu)
            return
        }
        if menu === folders.menu {
            buildFolderMenu(menu)
            return
        }
        // a right click on a row outside the selection selects that row first, as Finder does
        let clicked = table.clickedRow
        if clicked >= 0, !table.selectedRowIndexes.contains(clicked) {
            table.selectRowIndexes([clicked], byExtendingSelection: false)
        }
        let selected = selectedMessages
        guard !selected.isEmpty else { return }
        let uids = selected.map(\.uid)
        func add(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], enabled: Bool = true, _ handler: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.isEnabled = enabled
            item.onSelect(handler)
        }
        add("Mark as read", key: "u", modifiers: [.command, .shift], enabled: selected.contains { !$0.seen }) { [weak self] in self?.setFlags(uids, "\\Seen", add: true) }
        add("Mark as unread", enabled: selected.contains(where: \.seen)) { [weak self] in self?.setFlags(uids, "\\Seen", add: false) }
        add("Flag", key: "l", modifiers: [.command, .shift], enabled: selected.contains { !$0.flagged }) { [weak self] in self?.setFlags(uids, "\\Flagged", add: true) }
        add("Unflag", enabled: selected.contains(where: \.flagged)) { [weak self] in self?.setFlags(uids, "\\Flagged", add: false) }
        menu.addItem(.separator())
        let move = menu.addItem(withTitle: isOutbox ? "Deliver to" : "Move to", action: nil, keyEquivalent: "")
        move.submenu = moveMenu(for: uids)
        menu.addItem(.separator())
        add("Save as .eml\u{2026}", enabled: uids.count == 1) { [weak self] in self?.saveSelected() }
        add("Show structure", enabled: uids.count == 1) { [weak self] in self?.showStructure() }
        add("Show source", enabled: uids.count == 1) { [weak self] in self?.showSource() }
        menu.addItem(.separator())
        add(isOutbox || currentMailbox?.specialUse == "\\Trash" ? "Delete for good" : "Delete", key: "\u{8}") { [weak self] in self?.deleteSelected() }
    }

    // MARK: - Store events

    /// A change of the mailboxes: refreshes the counts, and the list when it is the open folder's
    private func storeEvent(_ data: [String: Any]) {
        let type = data["type"] as? String ?? ""
        let path = data["path"] as? String
        if path == outboxPath || type == "outbox" {
            pendingOutbox = true
            if isOutbox { pendingList = true }
        } else if let account = data["account"] as? String, account != place.account {
            return
        } else {
            pendingMailboxes = true
            if type == "mailbox", let oldPath = data["oldPath"] as? String, oldPath == place.path, let path {
                // the open folder was renamed: it stays open under its new name
                place.path = path
                pendingList = true
            }
            if type == "reset" || path == nil || path == place.path { pendingList = true }
        }
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            self.refreshScheduled = false
            if self.pendingMailboxes { self.loadMailboxes() }
            if self.pendingOutbox { self.loadOutbox() }
            if self.pendingList { self.loadMessages() }
            self.pendingMailboxes = false
            self.pendingOutbox = false
            self.pendingList = false
        }
    }

    // MARK: - Sheets

    /// Asks for one value in a sheet; `done` gets it trimmed, never empty
    func promptSheet(title: String, label: String, value: String, action: String, done: @escaping (String) -> Void) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: Words.cancel)
        let field = NSTextField(string: value)
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !text.isEmpty else { return }
            done(text)
        }
    }

    func confirm(title: String, text: String, action: String, done: @escaping () -> Void) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: Words.cancel)
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { done() }
        }
    }
}

/// A row of the message list, as Apple Mail draws it: the unread dot and the sender with the date on the first line,
/// the flag and the subject with the attachment clip and the size on the second. The dot and the flag are buttons that
/// change the message's flags
final class MessageRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("message")

    var onToggleSeen: (() -> Void)?
    var onToggleFlag: (() -> Void)?
    private let dot = NSButton(image: MessageRowView.dotImage, target: nil, action: nil)
    private let flag = NSButton(image: Icons.image("flag"), target: nil, action: nil)
    private let sender = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let subject = NSTextField(labelWithString: "")
    private let clip = NSImageView(image: Icons.image("attach"))
    private let size = NSTextField(labelWithString: "")
    private var seen = true
    private var flagged = false

    /// The unread dot, drawn in the color the button gives it
    private static let dotImage: NSImage = {
        let image = NSImage(size: NSSize(width: 9, height: 9), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        for button in [dot, flag] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.setButtonType(.momentaryChange)
            button.target = self
        }
        dot.action = #selector(toggleSeen)
        flag.action = #selector(toggleFlag)
        flag.imageScaling = .scaleProportionallyDown
        clip.imageScaling = .scaleProportionallyDown
        for label in [sender, date, subject, size] {
            label.lineBreakMode = .byTruncatingTail
        }
        let small = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        date.font = small
        size.font = small
        subject.font = .systemFont(ofSize: NSFont.systemFontSize)
        for label in [date, size] {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        sender.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subject.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = sender
        for view in [dot, flag, sender, date, subject, clip, size] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            dot.widthAnchor.constraint(equalToConstant: 16),
            dot.centerYAnchor.constraint(equalTo: sender.centerYAnchor),
            flag.centerXAnchor.constraint(equalTo: dot.centerXAnchor),
            flag.centerYAnchor.constraint(equalTo: subject.centerYAnchor),
            flag.widthAnchor.constraint(equalToConstant: 14),
            flag.heightAnchor.constraint(equalToConstant: 14),
            sender.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 4),
            sender.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            date.leadingAnchor.constraint(greaterThanOrEqualTo: sender.trailingAnchor, constant: 8),
            date.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            date.firstBaselineAnchor.constraint(equalTo: sender.firstBaselineAnchor),
            subject.leadingAnchor.constraint(equalTo: sender.leadingAnchor),
            subject.topAnchor.constraint(equalTo: sender.bottomAnchor, constant: 2),
            clip.leadingAnchor.constraint(greaterThanOrEqualTo: subject.trailingAnchor, constant: 6),
            clip.centerYAnchor.constraint(equalTo: subject.centerYAnchor),
            clip.widthAnchor.constraint(equalToConstant: 13),
            clip.heightAnchor.constraint(equalToConstant: 13),
            size.leadingAnchor.constraint(equalTo: clip.trailingAnchor, constant: 3),
            size.trailingAnchor.constraint(equalTo: date.trailingAnchor),
            size.firstBaselineAnchor.constraint(equalTo: subject.firstBaselineAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ message: MessageSummary) {
        seen = message.seen
        flagged = message.flagged
        sender.stringValue = message.sender.isEmpty ? "(no sender)" : message.sender
        sender.font = .systemFont(ofSize: NSFont.systemFontSize, weight: message.seen ? .medium : .bold)
        sender.toolTip = message.from
        date.stringValue = listDateText(message.received)
        date.toolTip = headerDateText(message.received)
        subject.stringValue = message.subject.isEmpty ? "(no subject)" : message.subject
        size.stringValue = sizeText(message.size)
        clip.isHidden = !message.hasAttachments
        clip.setAccessibilityLabel(message.hasAttachments ? "Has attachments" : nil)
        let read = message.seen ? "Mark as unread" : "Mark as read"
        dot.toolTip = read
        dot.setAccessibilityLabel(read)
        flag.toolTip = message.flagged ? "Unflag" : "Flag"
        flag.setAccessibilityLabel(flag.toolTip)
        setAccessibilityLabel([message.seen ? nil : "Unread", message.flagged ? "Flagged" : nil, message.sender, message.subject, date.stringValue]
            .compactMap { $0 }.joined(separator: ", "))
        updateColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    /// The dot and the flag in their colors, white on the selection; the flag shows only when it is set
    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        dot.contentTintColor = seen ? .clear : selected ? .white : .controlAccentColor
        flag.contentTintColor = flagged ? (selected ? .white : .systemOrange) : .clear
        date.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        size.textColor = date.textColor
        subject.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        sender.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        clip.contentTintColor = date.textColor
    }

    @objc private func toggleSeen() { onToggleSeen?() }
    @objc private func toggleFlag() { onToggleFlag?() }

    /// The buttons, for the UI test
    var flagButton: NSButton { flag }
}

/// A split view that runs a closure once it has its size, to place its dividers
final class PanesSplitView: NSSplitView {
    var firstLayout: ((NSSplitView) -> Void)?

    override func layout() {
        super.layout()
        guard bounds.width > 0, let first = firstLayout else { return }
        firstLayout = nil
        first(self)
    }
}

/// The target of a menu item's closure, kept alive by the item
private final class MenuHandler: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }
}

private var menuHandlerKey: UInt8 = 0

extension NSMenuItem {
    /// Runs a closure when the item is chosen; the closure lives as long as the item
    func onSelect(_ handler: @escaping () -> Void) {
        let target = MenuHandler(handler)
        objc_setAssociatedObject(self, &menuHandlerKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        self.target = target
        action = #selector(MenuHandler.run)
    }
}
