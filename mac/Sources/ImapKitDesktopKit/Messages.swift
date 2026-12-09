// Messages (docs/design.md): the mailboxes of the test accounts in three panes, as Apple Mail lays them out. The
// account pop-up over the folders (the account's mailboxes with their unread counts, then the Outbox of what clients
// sent over SMTP), the message list (unread dot, flag, attachment, sender, subject, date, size; a search field over
// it) and the reading pane (MessageReader). The actions run over the selection from the bar above the panes, the
// list's context menu and the keyboard; Structure and Source switch the reading pane to the message the way a client
// and the server see it.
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
    NSMenuDelegate
{
    let view = NSView()
    private unowned let app: AppController

    // the folder pane
    let accountPopup = AccountPickerButton()
    let accountPicker = AccountPicker()
    let folders = NSOutlineView()
    private let mailboxesGroup = FolderListItem("Mailboxes")
    private let smtpGroup = FolderListItem("SMTP")
    private let outboxItem = FolderListItem("Outbox")
    private var roots: [MailboxNode] = []
    private(set) var mailboxes: [MailboxInfo] = []
    /// the observer of the app's state, released when the section goes
    private var observation: AppState.Observation?
    private var outboxUnseen = 0
    private var outboxTotal = 0
    private var selectingFolder = false

    // the list
    let search = NSSearchField()
    let table = MessageTable()
    private let folderTitle = NSTextField(labelWithString: "")
    private let folderCount = NSTextField(labelWithString: "")
    private let sortButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private(set) var allMessages: [MessageSummary] = []
    private(set) var rows: [MessageSummary] = []
    private var sortKey = SortKey.date
    private var sortAscending = false
    private var reloading = false
    private var listLoaded = false

    // the reading pane
    let reader: MessageReader

    // the layout for the section's width (MessagesLayout), and the picker that holds the folders when they fold
    private(set) var layout: MessagesLayout!
    private var folderPane: NSView!
    let picker = NSButton(title: "", target: nil, action: nil)
    private let pickerPopover = NSPopover()
    private var keyMonitor: Any?

    // the actions
    private(set) var actionButtons: [String: NSButton] = [:]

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
        // the accounts changed (added, renamed, removed): the picker follows, the open account stays while it exists
        app.accounts.observe(self, list: { [weak self] in self?.accountsChanged() })
        observation = app.state.observe { [weak self] in
            guard let self else { return }
            self.reader.setAppearance(messagesAsSent: self.app.state.messagesAsSent)
            self.layout.set(
                readingPane: ReadingPane(rawValue: self.app.state.preferences["readingPane"] as? String ?? "") ?? .right,
                showFolders: self.app.state.preferences["showFolders"] as? Bool ?? true)
        }
        accountsChanged()
    }

    func stop() {
        app.onStoreEvent = nil
        app.accounts.unobserve(self)
        accountPicker.popover.close()
        observation.map(app.state.unobserve)
        observation = nil
        keyMonitor.map(NSEvent.removeMonitor)
        keyMonitor = nil
        pickerPopover.close()
    }

    // MARK: - Building

    private func build() {
        buildActions()
        composeItem.target = self
        composeItem.action = #selector(composeClicked)
        importItem.target = self
        importItem.action = #selector(importClicked)
        folderPane = buildFolderPane()
        let listPane = buildListPane()
        layout = MessagesLayout(folders: folderPane, list: listPane, reader: reader.view)
        layout.onChange = { [weak self] in self?.layoutChanged() }
        layout.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(layout.view)
        NSLayoutConstraint.activate([
            layout.view.topAnchor.constraint(equalTo: view.topAnchor),
            layout.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            layout.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            layout.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        reader.onBack = { [weak self] in self?.goBack() }
        reader.onStep = { [weak self] step in self?.step(step) }
        reader.onFocus = { [weak self] in self?.toggleFocus() }
        pickerPopover.behavior = .transient
        pickerPopover.contentViewController = NSViewController()
        pickerPopover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 420))
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.view.window, self.layoutKey(event) else { return event }
            return nil
        }
        updateActions()
    }

    // MARK: - Layout

    /// whether the list got the keys since the section showed
    private var listFocused = false

    /// The bars follow the layout: the picker over the list while the folders are not beside it, the way back and the
    /// place in the list over the reading pane in focus mode and in the narrow tier
    private func layoutChanged() {
        // the list has the keys when Messages shows (its selection in the accent color, not the sidebar's row); it is
        // in the window only once the layout placed it
        if !listFocused, layout.listShown, table.window != nil {
            listFocused = true
            table.window?.makeFirstResponder(table)
        }
        picker.isHidden = layout.foldersInPane || !layout.listShown
        // with the picker the list's heading is the picker and the counts, the folder's name is in the picker
        folderTitle.isHidden = !picker.isHidden
        if layout.foldersInPane, folderPane.superview === pickerPopover.contentViewController?.view { pickerPopover.close() }
        updatePicker()
        updateNavigation()
    }

    private func updatePicker() {
        let folder = currentFolderName
        picker.title = "\(place.account ?? "") \u{00B7} \(folder)"
        picker.setAccessibilityName("Folder: \(place.account ?? ""), \(folder)")
    }

    /// The open folder's name: the mailbox's, or Outbox
    private var currentFolderName: String { isOutbox ? "Outbox" : currentMailbox?.name ?? place.path }

    private func updateNavigation() {
        let folder = currentFolderName
        let index = selectedUids.first.flatMap { uid in rows.firstIndex { $0.uid == uid } }
        let back = layout.focus || (layout.tier == .narrow && layout.narrowReader) ? "\u{2039} \(folder)" : nil
        let place = layout.focus ? index.map { "\($0 + 1) of \(rows.count)" } : nil
        reader.setNavigation(
            back: back, position: place, focus: layout.focus,
            canStep: (up: (index ?? 0) > 0, down: index.map { $0 < rows.count - 1 } ?? false))
    }

    /// The folders in a popover under the picker, the account pop-up, the tree and the Outbox as in the pane
    @objc private func showPicker() {
        // a popover needs a view in a window to point at (AppKit throws otherwise)
        guard let holder = pickerPopover.contentViewController?.view, picker.window != nil else { return }
        // the folders, not the accounts left from the last time
        accountPicker.closeInline()
        if folderPane.superview !== holder {
            folderPane.removeFromSuperview()
            folderPane.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(folderPane)
            NSLayoutConstraint.activate([
                folderPane.topAnchor.constraint(equalTo: holder.topAnchor),
                folderPane.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                folderPane.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                folderPane.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            ])
        }
        pickerPopover.animates = false
        pickerPopover.show(relativeTo: picker.bounds, of: picker, preferredEdge: .maxY)
        fitPicker()
    }

    @objc private func composeClicked() { compose() }
    @objc private func importClicked() { importFiles() }

    /// The picker as high as the account pop-up and the folders, 8 points under the last row; many folders scroll.
    /// Measured once the folders are in the popover's window, where the source list gives its rows their height
    private func fitPicker() {
        guard let holder = pickerPopover.contentViewController?.view else { return }
        holder.window?.layoutIfNeeded()
        folders.tile()
        let rows = folders.numberOfRows > 0 ? folders.rect(ofRow: folders.numberOfRows - 1).maxY : 0
        let top = 8 + accountPopup.intrinsicContentSize.height + 6
        let height = min(MessagesLayoutMetrics.pickerMaxHeight, (top + rows + 8).rounded(.up))
        if abs(holder.bounds.height - height) > 0.5 {
            pickerPopover.contentSize = NSSize(width: 260, height: height)
        }
    }

    /// Focus on message: the reading pane over the whole section, or back to the panes
    func toggleFocus() {
        guard layout.focus || selectedUids.count == 1 else { return }
        setFocus(!layout.focus)
    }

    func setFocus(_ focus: Bool) {
        layout.set(focus: focus)
        updateNavigation()
        // the keys go to the message in focus mode (Up and Down step through the list), back to the list after it;
        // never to the app's sidebar, whose arrows would change the section
        view.window?.makeFirstResponder(focus ? reader.preview.webView : table)
    }

    /// The way back: out of focus mode, or from the reading pane to the list in the narrow tier
    func goBack() {
        if layout.focus {
            setFocus(false)
        } else if layout.tier == .narrow, layout.narrowReader {
            layout.set(narrowReader: false)
            view.window?.makeFirstResponder(table)
        }
    }

    /// The previous (-1) or next (1) message of the list, in focus mode
    func step(_ by: Int) {
        guard let uid = selectedUids.first, let index = rows.firstIndex(where: { $0.uid == uid }) else { return }
        let next = index + by
        guard next >= 0, next < rows.count else { return }
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
        updateNavigation()
    }

    /// Opens the selected message where the layout shows it: in focus mode when the reading pane is off, in the
    /// reading pane of the narrow tier
    @objc private func openSelected() {
        guard selectedUids.count == 1 else { return }
        if layout.tier == .narrow, !layout.focus {
            layout.set(narrowReader: true)
        } else if !layout.focus {
            setFocus(true)
        }
    }

    /// The keys of the layout: Escape and Command-[ go back, Up and Down step in focus (Shift-Command-Return is the
    /// View menu's Focus on message)
    private func layoutKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        let back = layout.focus || (layout.tier == .narrow && layout.narrowReader)
        // Escape in the Structure filter closes the filter first
        if back,
            (modifiers.isEmpty && event.keyCode == 53 && !reader.structure.filterActive)
                || (modifiers == [.command] && event.charactersIgnoringModifiers == "[")
        {
            goBack()
            return true
        }
        if layout.focus, modifiers.isEmpty || modifiers == [.function] || modifiers == [.numericPad],
            !(view.window?.firstResponder is NSTextView), !reader.structure.hasKeys
        {
            switch event.keyCode {
            case 126:
                step(-1)
                return true
            case 125:
                step(1)
                return true
            default: break
            }
        }
        return false
    }

    /// An action of the bar: an icon of shell/icons that shows its border under the pointer, with its name as tip
    private func actionButton(_ id: String, icon: String, _ title: String, _ handler: @escaping () -> Void) -> NSButton {
        let button = NSButton(image: Icons.image(icon), target: nil, action: nil)
        button.bezelStyle = .texturedRounded
        button.isBordered = true
        button.showsBorderOnlyWhileMouseInside = true
        button.imagePosition = .imageOnly
        button.toolTip = title
        button.setAccessibilityName(title)
        button.onClick(handler)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        actionButtons[id] = button
        return button
    }

    private func buildActions() {
        // the message's actions go in the reading pane's bar, so they stay in focus mode; Structure and Source are
        // the switcher's (and the menu's)
        reader.setActions([
            actionButton("read", icon: "mail_read", "Mark as read") { [weak self] in self?.toggleRead() },
            actionButton("flag", icon: "flag", "Flag") { [weak self] in self?.toggleFlag() },
            actionButton("move", icon: "folder_arrow_right", "Move to") { [weak self] in self?.showMoveMenu() },
            actionButton("delete", icon: "delete", Words.deleteAction) { [weak self] in self?.deleteSelected() },
            actionButton("save", icon: "save", Words.saveEml) { [weak self] in self?.saveSelected() },
        ])
    }

    /// New message and Import, at the trailing end of the window's toolbar while Messages shows
    let composeItem = MessagesView.toolbarItem("compose", "New message", icon: "compose")
    let importItem = MessagesView.toolbarItem("import", "Import .eml files", symbol: "square.and.arrow.down")
    var toolbarItems: [NSToolbarItem] { [composeItem, importItem] }

    /// A toolbar item with an icon of shell/icons, or an SF Symbol where the Mac has its own (Import)
    private static func toolbarItem(_ id: String, _ label: String, icon: String? = nil, symbol: String? = nil) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("messages.\(id)"))
        item.label = label
        item.toolTip = label
        item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) } ?? icon.map(Icons.image)
        item.isBordered = true
        return item
    }

    private func buildFolderPane() -> NSView {
        accountPopup.onOpen = { [weak self] in self?.openAccountPicker() }
        accountPicker.onChoose = { [weak self] account in self?.choose(account: account) }
        accountPopup.setAccessibilityName("Test account")
        accountPopup.toolTip = "Each test account has mailboxes of its own"
        let column = NSTableColumn(identifier: .init("folder"))
        folders.addTableColumn(column)
        folders.outlineTableColumn = column
        folders.headerView = nil
        folders.style = .sourceList
        // the folders on the window's background, as the list beside them, not on a slab of the source list's gray
        folders.backgroundColor = .clear
        folders.floatsGroupRows = false
        folders.rowSizeStyle = .default
        folders.indentationPerLevel = 12
        folders.dataSource = self
        folders.delegate = self
        folders.setAccessibilityName("Folders")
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
        search.setAccessibilityName("Search messages")
        sortButton.pullsDown = true
        sortButton.isBordered = false
        sortButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sortButton.contentTintColor = .secondaryLabelColor
        sortButton.setAccessibilityName("Sort messages")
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
        table.setAccessibilityName("Messages")
        table.registerForDraggedTypes([.fileURL])
        table.onKey = { [weak self] event in self?.key(event) ?? false }
        // a double click opens the message in focus mode
        table.target = self
        table.doubleAction = #selector(openDoubleClicked)
        table.action = #selector(openClicked)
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
        // the folders' picker over the list, "testuser · Inbox", while the folders are not beside it
        picker.bezelStyle = .push
        picker.controlSize = .small
        picker.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        picker.imagePosition = .imageTrailing
        picker.imageScaling = .scaleProportionallyDown
        picker.lineBreakMode = .byTruncatingMiddle
        picker.toolTip = "The account and its folders"
        picker.target = self
        picker.action = #selector(showPicker)
        picker.isHidden = true
        let pane = NSView()
        let heading = NSStackView(views: [picker, titles])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 8
        titles.widthAnchor.constraint(equalTo: heading.widthAnchor).isActive = true
        picker.widthAnchor.constraint(lessThanOrEqualTo: heading.widthAnchor).isActive = true
        for item in [heading, search, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(item)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: pane.topAnchor, constant: 8),
            heading.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            heading.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            search.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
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

    /// The key in use, as the table describes it (sortKeys)
    private var sortInfo: SortInfo { sortKeys.first { $0.id == sortKey } ?? sortKeys[0] }

    private var sortTitle: String { Words.sortBy.replacingOccurrences(of: "{key}", with: sortInfo.label.lowercased()) }

    private func updateSortTitle() {
        sortButton.removeAllItems()
        sortButton.addItem(withTitle: sortTitle)
        sortButton.toolTip = "Sorted by \(sortInfo.label.lowercased()), \(sortAscending ? "ascending" : "descending")"
    }

    /// The sort menu: the keys, then the direction, each with a check mark on the one in use
    private func buildSortMenu(_ menu: NSMenu) {
        menu.addItem(withTitle: sortTitle, action: nil, keyEquivalent: "")
        for info in sortKeys {
            let item = menu.addItem(withTitle: info.label, action: nil, keyEquivalent: "")
            item.state = info.id == sortKey ? .on : .off
            // a new key sorts the way people look first (the table's direction): newest, largest, flagged and unread
            // on top, names from A
            item.onSelect { [weak self] in self?.sort(by: info.id, ascending: info.ascending) }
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

    /// The sidecar sorts the list (messages with sort and ascending): a new order asks for it again
    func sort(by key: SortKey, ascending: Bool) {
        sortKey = key
        sortAscending = ascending
        updateSortTitle()
        loadMessages()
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

    /// The accounts of the store: the one shown stays while it exists, else the default account (it gets the mail
    /// that names none); the first time the folders and messages load
    private func accountsChanged() {
        let names = app.accounts.names
        guard !names.isEmpty else { return }
        let account = place.account.flatMap { names.contains($0) ? $0 : nil } ?? app.accounts.defaultAccount ?? names[0]
        accountPopup.show(account)
        guard account != place.account || !accountsLoaded else { return }
        accountsLoaded = true
        if account != place.account { place = MessagesPlace(account: account) }
        loadMailboxes()
        loadOutbox()
        loadMessages()
    }

    private var accountsLoaded = false

    /// The height of the folder picker's popover (the UI test)
    var folderPickerHeight: CGFloat { pickerPopover.contentSize.height }

    /// The picker: a search over the accounts, for one or a thousand
    func openAccountPicker() {
        let names = app.accounts.names
        let defaultAccount = app.accounts.defaultAccount
        // in a narrow window the folders are in the folder picker's popover: the accounts take their place there
        if let holder = pickerPopover.contentViewController?.view, folderPane.superview === holder, pickerPopover.isShown {
            folderPane.isHidden = true
            accountPicker.onResize = { [weak self] height in
                guard let self else { return }
                self.pickerPopover.contentSize = NSSize(width: 260, height: min(MessagesLayoutMetrics.pickerMaxHeight, height))
            }
            accountPicker.showInline(names, chosen: place.account, defaultAccount: defaultAccount, in: holder) { [weak self] in
                guard let self else { return }
                self.folderPane.isHidden = false
                self.fitPicker()
            }
            return
        }
        accountPicker.show(names, chosen: place.account, defaultAccount: defaultAccount, under: accountPopup)
    }

    /// Another account: its folders and messages, from its Inbox
    func choose(account: String) {
        guard account != place.account else { return }
        place = MessagesPlace(account: account)
        accountPopup.show(account)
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
        updatePicker()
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
        // the name stays in the text color on the selection, the accent is the icon's: the source list would tint a
        // textField with the accent, too faint on the gray of an unfocused selection in dark
        label.textColor = .labelColor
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
        cell.setAccessibilityName(count > 0 ? "\(title), \(count) unread" : title)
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
        // a folder chosen in the picker closes it
        if pickerPopover.isShown { pickerPopover.close() }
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
            let empty = menu.addItem(withTitle: Words.emptyOutboxAction + "\u{2026}", action: nil, keyEquivalent: "")
            empty.onSelect { [weak self] in self?.emptyOutbox() }
            empty.isEnabled = outboxTotal > 0
            menu.addItem(withTitle: Words.importSamples, action: nil, keyEquivalent: "").onSelect { [weak self] in self?.importSamples(into: outboxPath) }
            return
        }
        let mailbox = mailboxes.first { $0.path == path }
        let parent = mailbox.flatMap { $0.path.uppercased() == "INBOX" ? nil : $0 }
        menu.addItem(withTitle: parent.map { "New folder in \u{201C}\($0.name)\u{201D}\u{2026}" } ?? "New folder\u{2026}", action: nil, keyEquivalent: "")
            .onSelect { [weak self] in self?.newFolder(parent: parent) }
        guard let mailbox else { return }
        // the sample messages of Structure (shell/fixtures/structure), for a look at many kinds of messages
        menu.addItem(withTitle: Words.importSamples, action: nil, keyEquivalent: "").onSelect { [weak self] in self?.importSamples(into: mailbox.path) }
        menu.addItem(.separator())
        let rename = menu.addItem(withTitle: "Rename\u{2026}", action: nil, keyEquivalent: "")
        rename.onSelect { [weak self] in self?.renameFolder(mailbox) }
        rename.isEnabled = mailbox.canRename
        let delete = menu.addItem(withTitle: "Delete\u{2026}", action: nil, keyEquivalent: "")
        delete.onSelect { [weak self] in self?.deleteFolder(mailbox) }
        delete.isEnabled = mailbox.canDelete
    }

    /// Messages > Import sample messages: the sidecar adds the samples of the Structure view to the folder
    func importSamples(into path: String) {
        call("importSamples", ["path": path])
    }

    func newFolder(parent: MailboxInfo?) {
        view.window?.prompt(title: parent.map { "New folder in \u{201C}\($0.name)\u{201D}" } ?? "New folder", label: "Name", value: "", action: "Create") {
            [weak self] name in
            guard let self else { return }
            var params: [String: Any] = ["name": name]
            if let parent { params["parent"] = parent.path } else { params["parent"] = NSNull() }
            self.call("createMailbox", params)
        }
    }

    private func renameFolder(_ mailbox: MailboxInfo) {
        view.window?.prompt(title: "Rename \u{201C}\(mailbox.name)\u{201D}", label: "Name", value: mailbox.name, action: "Rename") { [weak self] name in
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
        view.window?.confirm(
            title: Words.deleteFolderTitle.replacingOccurrences(of: "{name}", with: mailbox.name), text: Words.deleteFolderText,
            action: Words.deleteAction
        ) { [weak self] in
            self?.call("deleteMailbox", ["path": mailbox.path])
        }
    }

    private func emptyOutbox() {
        view.window?.confirm(title: Words.emptyOutboxTitle, text: Words.emptyOutboxText, action: Words.emptyOutboxAction) { [weak self] in
            self?.app.sidecar.send("emptyOutbox") { reply in self?.app.report(reply) }
        }
    }

    // MARK: - The list

    func loadMessages() {
        let path = place.path
        let account = place.account
        call("messages", ["path": path, "sort": sortInfo.name, "ascending": sortAscending]) { [weak self] reply in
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
        // in the sidecar's order, which sorted them
        rows = filterMessages(allMessages, search.stringValue)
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
            text = isOutbox ? Words.outboxEmpty : Words.messagesEmpty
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
        updateNavigation()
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

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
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
        actionButtons["save"]?.isEnabled = one
        // the toggles say what a click does
        let markRead = selected.isEmpty || selected.contains { !$0.seen }
        actionButtons["read"]?.image = Icons.image(markRead ? "mail_read" : "mail_unread")
        actionButtons["read"]?.toolTip = markRead ? "Mark as read" : "Mark as unread"
        actionButtons["read"]?.setAccessibilityName(actionButtons["read"]?.toolTip)
        let flag = selected.isEmpty || selected.contains { !$0.flagged }
        actionButtons["flag"]?.toolTip = flag ? "Flag" : "Unflag"
        actionButtons["flag"]?.setAccessibilityName(actionButtons["flag"]?.toolTip)
        actionButtons["move"]?.toolTip = isOutbox ? "Deliver to a mailbox" : "Move to"
        composeItem.toolTip = "New message in \(composeTarget.name)"
        importItem.toolTip = "Import .eml files into \(isOutbox ? "the Outbox" : currentMailbox?.name ?? "the folder") (or drop them on the list)"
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
        let next =
            (table.selectedRowIndexes.last.map { $0 + 1 }).flatMap { $0 < rows.count ? rows[$0].uid : nil }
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

    /// The account of the picker: the address it writes from (its user name when that is an address, else
    /// user@imapkit.local, as the sidecar says), its Drafts and its Trash
    private var accountData: [String: Any] {
        let user = place.account ?? ""
        return [
            "address": user.contains("@") ? user : "\(user)@imapkit.local",
            "draftsPath": mailboxes.first { $0.specialUse == "\\Drafts" }?.path as Any,
            "trashPath": mailboxes.first { $0.specialUse == "\\Trash" }?.path as Any,
        ]
    }

    /// Where New message puts the message: the open folder (the Outbox too), else Drafts
    var composeTarget: (path: String, name: String, drafts: Bool) {
        let draftsPath = accountData["draftsPath"] as? String
        if isOutbox { return (outboxPath, "the Outbox", false) }
        if let mailbox = currentMailbox, mailbox.selectable {
            return (mailbox.path, mailbox.name, mailbox.path == draftsPath)
        }
        let drafts = mailboxes.first { $0.path == draftsPath }
        return (drafts?.path ?? "INBOX", drafts?.name ?? "Inbox", drafts != nil)
    }

    func compose() {
        guard let window = view.window else { return }
        let target = composeTarget
        let sheet = ComposeSheet(target: target.name, from: accountData["address"] as? String ?? place.account ?? "")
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
        panel.nameFieldStringValue = message.emlName
        let path = place.path
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.call("saveMessage", ["path": path, "uid": message.uid, "file": url.path])
        }
    }

    /// The raw message in the reading pane
    func showSource() {
        guard selectedUids.count == 1 else { return }
        reader.setMode(.source)
    }

    /// The message the way IMAP describes it in the reading pane: its parts with their section numbers, its header
    /// fields, its BODYSTRUCTURE
    func showStructure() {
        guard selectedUids.count == 1 else { return }
        reader.setMode(.structure)
    }

    /// A click on a row in the narrow tier opens the message, there is no reading pane beside the list
    @objc private func openClicked() {
        guard table.clickedRow >= 0, layout.tier == .narrow, selectedUids.count == 1 else { return }
        layout.set(narrowReader: true)
    }

    @objc private func openDoubleClicked() {
        guard table.clickedRow >= 0 else { return }
        if layout.tier == .narrow { layout.set(narrowReader: true) } else { setFocus(true) }
    }

    /// The keys of the list: Delete and Backspace delete, Shift-Command-U marks read or unread, Shift-Command-L flags
    private func key(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        // Return opens the message where the reading pane is off or the section is narrow
        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76, layout.readingPane == .off || layout.tier == .narrow {
            openSelected()
            return true
        }
        if modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            deleteSelected()
            return true
        }
        if modifiers == [.command, .shift] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "u":
                toggleRead()
                return true
            case "l":
                toggleFlag()
                return true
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
        add("Mark as read", key: "u", modifiers: [.command, .shift], enabled: selected.contains { !$0.seen }) { [weak self] in
            self?.setFlags(uids, "\\Seen", add: true)
        }
        add("Mark as unread", enabled: selected.contains(where: \.seen)) { [weak self] in self?.setFlags(uids, "\\Seen", add: false) }
        add("Flag", key: "l", modifiers: [.command, .shift], enabled: selected.contains { !$0.flagged }) { [weak self] in
            self?.setFlags(uids, "\\Flagged", add: true)
        }
        add("Unflag", enabled: selected.contains(where: \.flagged)) { [weak self] in self?.setFlags(uids, "\\Flagged", add: false) }
        menu.addItem(.separator())
        let move = menu.addItem(withTitle: isOutbox ? "Deliver to" : "Move to", action: nil, keyEquivalent: "")
        move.submenu = moveMenu(for: uids)
        menu.addItem(.separator())
        add(Words.saveEml + "\u{2026}", enabled: uids.count == 1) { [weak self] in self?.saveSelected() }
        add(Words.showStructure, enabled: uids.count == 1) { [weak self] in self?.showStructure() }
        add(Words.showSource, enabled: uids.count == 1) { [weak self] in self?.showSource() }
        menu.addItem(.separator())
        add(isOutbox || place.path == accountData["trashPath"] as? String ? "Delete for good" : Words.deleteAction, key: "\u{8}") { [weak self] in
            self?.deleteSelected()
        }
    }

    // MARK: - Store events

    /// A change of the mailboxes: refreshes the counts, and the list when it is the open folder's. New flags of the
    /// open folder change those rows in place, only the counts are asked for again
    private func storeEvent(_ data: [String: Any]) {
        let type = data["type"] as? String ?? ""
        let path = data["path"] as? String
        if type == "flags", path == place.path, data["account"] as? String ?? place.account == place.account,
            let changed = data["messages"] as? [[String: Any]], updateFlags(changed)
        {
            if isOutbox { pendingOutbox = true } else { pendingMailboxes = true }
            scheduleRefresh()
            return
        }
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
        scheduleRefresh()
    }

    /// Puts new flags into the rows of the list; false when a message is not in it (the list is asked for again)
    private func updateFlags(_ changed: [[String: Any]]) -> Bool {
        var messages = allMessages
        for change in changed {
            guard let uid = change["uid"] as? Int, let flags = change["flags"] as? [String],
                let index = messages.firstIndex(where: { $0.uid == uid })
            else { return false }
            messages[index].flags = flags
        }
        allMessages = messages
        applyRows(keeping: selectedUids)
        updateTitle()
        return true
    }

    /// The refreshes the store events asked for, together, a moment later
    private func scheduleRefresh() {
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
}

/// A row of the message list, as Apple Mail draws it: the unread dot and the sender with the date on the first line,
/// the flag and the subject with the attachment clip and the size on the second. The dot and the flag are buttons that
/// change the message's flags
final class MessageRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("message")

    var onToggleSeen: (() -> Void)?
    var onToggleFlag: (() -> Void)?
    private let dot = NSButton(image: MessageRowView.dotImage, target: nil, action: nil)
    private static let flagImage = Icons.image("flag")
    private let flag = NSButton(image: MessageRowView.flagImage, target: nil, action: nil)
    private let sender = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let subject = NSTextField(labelWithString: "")
    private let clip = NSImageView(image: Icons.image("attach"))
    private let size = NSTextField(labelWithString: "")
    private var seen = true
    private var flagged = false
    private var deleted = false

    /// one line, cut at its end
    private static let oneLine: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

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
        deleted = message.deleted
        sender.stringValue = message.sender.isEmpty ? "(no sender)" : message.sender
        sender.font = .systemFont(ofSize: NSFont.systemFontSize, weight: message.seen ? .medium : .bold)
        sender.toolTip = message.from
        date.stringValue = listDateText(message.received)
        date.toolTip = headerDateText(message.received)
        // a message marked \\Deleted (expunged at the next EXPUNGE or CLOSE) shows its subject struck through
        let subjectText = message.subject.isEmpty ? Words.noSubject : message.subject
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .paragraphStyle: Self.oneLine]
        if message.deleted { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        subject.attributedStringValue = NSAttributedString(string: subjectText, attributes: attributes)
        toolTip = message.states.isEmpty ? nil : message.states
        size.stringValue = sizeText(message.size)
        clip.isHidden = !message.hasAttachments
        clip.setAccessibilityName(message.hasAttachments ? "Has attachments" : nil)
        let read = message.seen ? "Mark as unread" : "Mark as read"
        dot.toolTip = read
        dot.setAccessibilityName(read)
        flag.toolTip = message.flagged ? "Unflag" : "Flag"
        flag.setAccessibilityName(flag.toolTip)
        setAccessibilityName(
            [message.states.isEmpty ? nil : message.states, message.sender, message.subject, date.stringValue]
                .compactMap { $0 }.joined(separator: ", "))
        updateColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    /// The dot and the flag in their colors, white on the selection; the flag shows only when it is set
    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        // a read message has no dot and an unflagged one no flag, in every selection style (a template image would
        // still draw white in the blue selection, whatever its tint): the buttons keep their place to be clicked
        dot.image = seen ? nil : Self.dotImage
        flag.image = flagged ? Self.flagImage : nil
        dot.contentTintColor = selected ? .white : .controlAccentColor
        flag.contentTintColor = selected ? .white : .systemOrange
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

extension NSMenuItem {
    /// Runs a closure when the item is chosen; the closure lives as long as the item
    func onSelect(_ handler: @escaping () -> Void) {
        target = ClosureTarget.attached(to: self, handler)
        action = #selector(ClosureTarget.run)
    }
}
