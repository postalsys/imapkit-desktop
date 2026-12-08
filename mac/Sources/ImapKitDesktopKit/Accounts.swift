// Accounts (docs/design.md, spec accounts at scale): the test accounts as a table that makes only the rows that show,
// for one account or a thousand. The sidecar keeps the accounts and applies every change at once (no restart):
// accountList gives the rows, the accounts event says when they changed and accountCounters brings the message and
// session counts of the accounts whose counts changed. The window's toolbar has Add, Remove, More and the search; the
// count of accounts is over the table.
import AppKit
import UniformTypeIdentifiers

/// A row of the accounts table: the sidecar's `{ user, password, messages, sessions, default }`
struct AccountRow: Equatable {
    var user: String
    var password: String
    /// the messages of an account whose mailboxes are open, nil for one not opened yet
    var messages: Int?
    var sessions: Int
    var isDefault: Bool

    init?(_ data: [String: Any]) {
        guard let user = data["user"] as? String else { return nil }
        self.user = user
        password = data["password"] as? String ?? ""
        messages = data["messages"] as? Int
        sessions = data["sessions"] as? Int ?? 0
        isDefault = data["default"] as? Bool ?? false
    }
}

/// The test accounts of the sidecar for every view that shows them (Accounts, the Messages account picker): the list
/// is asked for again only when its version changed, the counts come in place
@MainActor
final class AccountsStore {
    /// the accounts in the order of the settings
    private(set) var rows: [AccountRow] = []
    /// where each account is in `rows`, for the counters
    private var index: [String: Int] = [:]
    private(set) var version: Int?
    private weak var sidecar: Sidecar?
    private let request = SingleRequest()
    private var listObservers: [ObjectIdentifier: () -> Void] = [:]
    private var counterObservers: [ObjectIdentifier: (Set<String>) -> Void] = [:]

    var names: [String] { rows.map(\.user) }
    var defaultAccount: String? { rows.first(where: \.isDefault)?.user }

    func attach(_ sidecar: Sidecar) {
        self.sidecar = sidecar
        refresh()
    }

    /// `list` runs when the accounts changed, `counters` with the user names whose counts changed; both until
    /// `unobserve` with the same owner
    func observe(_ owner: AnyObject, list: @escaping () -> Void, counters: ((Set<String>) -> Void)? = nil) {
        listObservers[ObjectIdentifier(owner)] = list
        if let counters { counterObservers[ObjectIdentifier(owner)] = counters }
    }

    func unobserve(_ owner: AnyObject) {
        listObservers[ObjectIdentifier(owner)] = nil
        counterObservers[ObjectIdentifier(owner)] = nil
    }

    /// The accounts event: the list is asked for when its version is not the one shown (a change's own reply does not
    /// ask, the event that comes with every change does)
    func changed(version: Int?) {
        guard version == nil || version != self.version else { return }
        refresh()
    }

    /// Asks for the list, one request at a time
    func refresh() {
        request.run { [weak self] done in
            guard let self, let sidecar = self.sidecar else { return done() }
            sidecar.send("accountList") { [weak self] reply in
                defer { done() }
                guard let self, case .success(let value) = reply, let list = value as? [String: Any] else { return }
                self.version = list["version"] as? Int
                self.rows = (list["accounts"] as? [[String: Any]] ?? []).compactMap(AccountRow.init)
                self.index = Dictionary(self.rows.enumerated().map { ($0.element.user, $0.offset) }, uniquingKeysWith: { first, _ in first })
                self.listObservers.values.forEach { $0() }
            }
        }
    }

    /// The accountCounters event: the counts of some accounts, for the list of the same version
    func counters(_ data: [String: Any]) {
        guard data["version"] as? Int == version else { return }
        let changes = data["accounts"] as? [[String: Any]] ?? []
        guard !changes.isEmpty else { return }
        var users = Set<String>()
        for change in changes {
            guard let user = change["user"] as? String, let at = index[user] else { continue }
            rows[at].messages = change["messages"] as? Int
            rows[at].sessions = change["sessions"] as? Int ?? rows[at].sessions
            users.insert(user)
        }
        counterObservers.values.forEach { $0(users) }
    }

    /// An account by its user name
    func row(_ user: String) -> AccountRow? { index[user].map { rows[$0] } }
}

/// The user names that hold the search, any case; all of them for an empty search (the table and the picker)
func accountsMatching<Row>(_ rows: [Row], _ query: String, name: (Row) -> String) -> [Row] {
    let query = query.trimmingCharacters(in: .whitespaces)
    return query.isEmpty ? rows : rows.filter { name($0).range(of: query, options: .caseInsensitive) != nil }
}

/// How the table sorts: a column and its direction; the user name by default, in natural order (user2 before user10)
struct AccountSort: Equatable {
    var key = "user"
    var ascending = true

    /// The rows in the order of the column; ties by user name from A in either direction, so the rows of a count
    /// that most accounts share stay in a familiar order
    func sorted(_ rows: [AccountRow]) -> [AccountRow] {
        func order(_ a: AccountRow, _ b: AccountRow) -> ComparisonResult {
            switch key {
            case "password": return a.password.localizedStandardCompare(b.password)
            // an account not opened yet comes before one with no messages
            case "messages": return compare(a.messages ?? -1, b.messages ?? -1)
            case "sessions": return compare(a.sessions, b.sessions)
            default: return a.user.localizedStandardCompare(b.user)
            }
        }
        return rows.sorted { a, b in
            let result = order(a, b)
            if result == .orderedSame { return a.user.localizedStandardCompare(b.user) == .orderedAscending }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private func compare(_ a: Int, _ b: Int) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }
}

/// The words of the count over the table: "1,000 accounts", "12 of 1,000 accounts" while a search keeps some
func accountsCountText(shown: Int, total: Int, filtering: Bool, locale: Locale = .current) -> String {
    let format = { (number: Int) in groupedNumber(number, locale: locale) }
    if filtering { return Words.accountsFiltered.replacingOccurrences(of: "{shown}", with: format(shown)).replacingOccurrences(of: "{n}", with: format(total)) }
    return total == 1 ? Words.accountsCountOne : Words.accountsCount.replacingOccurrences(of: "{n}", with: format(total))
}

/// A number with the digit groups of the locale: "1,000" in English
func groupedNumber(_ number: Int, locale: Locale) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = true
    formatter.locale = locale
    return formatter.string(from: NSNumber(value: number)) ?? String(number)
}

/// The table: Return edits the selected account, Delete and Backspace remove the selection (keys of the table, so
/// text fields keep them)
final class AccountsTable: NSTableView {
    var onEdit: (() -> Void)?
    var onRemove: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard modifiers.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76: onEdit?()
        case 51, 117: onRemove?()
        default: super.keyDown(with: event)
        }
    }
}

@MainActor
final class AccountsView: NSObject, FullSectionView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate {
    let view = NSView()
    let table = AccountsTable()
    let countLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: Words.accountsNoMatch)
    private unowned let app: AppController
    private var store: AccountsStore { app.accounts }
    /// the rows that show: the store's, kept by the search, in the order of the sort
    private(set) var shown: [AccountRow] = []
    private(set) var sort = AccountSort()
    /// the locale of the count's numbers: the user's (the UI test pins one, so its pictures do not change)
    static var locale = Locale.current
    /// the store's rows in the order of the sort, made again when the list or the sort changes (not per keystroke)
    private var sorted: [AccountRow] = []
    /// the search, trimmed
    private var filter = ""
    /// where each shown account is, for the counters
    private var shownIndex: [String: Int] = [:]
    private var statusTask: Task<Void, Never>?

    let addItem = AccountsView.toolbarItem("add", "Add", symbol: "plus", tip: "Add a test account")
    let removeItem = AccountsView.toolbarItem("remove", Words.removeAction, symbol: "minus", tip: AccountsView.removeTip)
    let moreItem = NSMenuToolbarItem(itemIdentifier: NSToolbarItem.Identifier("accounts.more"))
    let searchItem = NSSearchToolbarItem(itemIdentifier: NSToolbarItem.Identifier("accounts.search"))
    var toolbarItems: [NSToolbarItem] { [addItem, removeItem, moreItem, searchItem] }

    static let columns: [(id: String, title: String, width: CGFloat, right: Bool)] = [
        ("user", Words.columnUser, 280, false), ("password", Words.columnPassword, 180, false),
        ("messages", Words.columnMessages, 90, true), ("sessions", Words.columnSessions, 80, true),
    ]

    init(app: AppController) {
        self.app = app
        super.init()
        build()
        store.observe(self, list: { [weak self] in self?.resort() }, counters: { [weak self] users in self?.updateCounters(users) })
        resort()
    }

    func stop() {
        store.unobserve(self)
        statusTask?.cancel()
    }

    private static func toolbarItem(_ id: String, _ label: String, symbol: String, tip: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("accounts.\(id)"))
        item.label = label
        item.toolTip = tip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.isBordered = true
        item.autovalidates = false
        return item
    }

    // MARK: - Building

    private func build() {
        addItem.target = self
        addItem.action = #selector(addClicked)
        removeItem.target = self
        removeItem.action = #selector(removeClicked)
        moreItem.label = Words.more
        moreItem.toolTip = Words.more
        moreItem.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: Words.more)
        moreItem.showsIndicator = false
        let menu = NSMenu()
        // the items say themselves whether they apply (Make default with one account), AppKit does not decide
        menu.autoenablesItems = false
        menu.delegate = self
        moreItem.menu = menu
        searchItem.searchField.placeholderString = Words.accountsSearch
        searchItem.searchField.setAccessibilityName(Words.accountsSearch)
        searchItem.searchField.sendsSearchStringImmediately = true
        searchItem.searchField.delegate = self
        searchItem.searchField.target = self
        searchItem.searchField.action = #selector(searchChanged)
        searchItem.preferredWidthForSearchField = 220

        for column in Self.columns {
            let tableColumn = NSTableColumn(identifier: .init(column.id))
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableColumn.minWidth = column.right ? 70 : 120
            if column.right { tableColumn.headerCell.alignment = .right }
            // the first click sorts up for names, down for counts (the busiest first)
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: !column.right)
            table.addTableColumn(tableColumn)
        }
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.sortDescriptors = [NSSortDescriptor(key: "user", ascending: true)]
        table.setAccessibilityName("Test accounts")
        table.onEdit = { [weak self] in self?.editSelected() }
        table.onRemove = { [weak self] in self?.removeSelected() }
        let rowMenu = NSMenu()
        rowMenu.autoenablesItems = false
        rowMenu.delegate = self
        table.menu = rowMenu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        countLabel.textColor = .secondaryLabelColor
        countLabel.setAccessibilityName("Accounts count")
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true

        // the section's description, then the count, on the line over the table
        let description = NSTextField(labelWithString: sections.first { $0.id == .accounts }?.subtitle ?? "")
        description.textColor = .secondaryLabelColor
        description.lineBreakMode = .byTruncatingTail
        description.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let header = NSStackView(views: [description, countLabel])
        header.spacing = 12
        header.alignment = .firstBaseline
        for item in [header, scroll, emptyLabel] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 60),
        ])
    }

    // MARK: - Rows

    /// The rows again from the store: after a change of the list, the search or the sort; the selection stays on the
    /// same accounts
    func reload() {
        let selected = Set(selectedUsers)
        shown = accountsMatching(sorted, filter) { $0.user }
        shownIndex = Dictionary(shown.enumerated().map { ($0.element.user, $0.offset) }, uniquingKeysWith: { first, _ in first })
        table.reloadData()
        table.selectRowIndexes(IndexSet(selected.compactMap { shownIndex[$0] }), byExtendingSelection: false)
        emptyLabel.isHidden = !(shown.isEmpty && !filter.isEmpty)
        showCount()
        updateActions()
        revealPending()
    }

    /// The list or the sort changed: sorted again, then the rows
    private func resort() {
        sorted = sort.sorted(store.rows)
        reload()
    }

    /// The counts of some accounts changed: only their two cells
    private func updateCounters(_ users: Set<String>) {
        var rows = IndexSet()
        for user in users {
            guard let offset = shownIndex[user], let fresh = store.row(user) else { continue }
            shown[offset] = fresh
            rows.insert(offset)
        }
        guard !rows.isEmpty else { return }
        // a table sorted by a count keeps its order until the list changes, so the rows do not jump under the pointer
        let columns = IndexSet(["messages", "sessions"].map { table.column(withIdentifier: .init($0)) }.filter { $0 >= 0 })
        table.reloadData(forRowIndexes: rows, columnIndexes: columns)
    }

    private func showCount() {
        guard statusTask == nil else { return }
        countLabel.stringValue = accountsCountText(shown: shown.count, total: store.rows.count, filtering: !filter.isEmpty, locale: Self.locale)
    }

    /// What a change did ("Added 98 accounts, …"), over the table for a moment, then the count again
    private func showStatus(_ text: String) {
        guard !text.isEmpty else { return }
        statusTask?.cancel()
        countLabel.stringValue = text
        statusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.statusTask = nil
            self.showCount()
        }
    }

    var selectedUsers: [String] {
        table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].user : nil }
    }

    private static let removeTip = "Remove the selected accounts (\u{232B})"

    /// Remove needs a selection that leaves an account
    private func updateActions() {
        let selected = selectedUsers
        removeItem.isEnabled = !selected.isEmpty && selected.count < store.rows.count
        removeItem.toolTip = store.rows.count > 1 ? Self.removeTip : Words.lastAccount
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, row < shown.count else { return nil }
        let account = shown[row]
        if id == "user" {
            let cell = tableView.makeView(withIdentifier: AccountUserCell.identifier, owner: nil) as? AccountUserCell ?? AccountUserCell()
            cell.show(account)
            return cell
        }
        let identifier = NSUserInterfaceItemIdentifier("account.\(id)")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView ?? textCell(identifier, right: id != "password")
        switch id {
        case "password":
            cell.textField?.stringValue = account.password
        case "messages":
            // an account not opened yet has no count: opening its mailboxes only to count them would cost too much
            cell.textField?.stringValue = account.messages.map { $0.formatted() } ?? "-"
            cell.textField?.toolTip = account.messages == nil ? Words.notOpened : nil
            cell.textField?.textColor = account.messages == nil ? .secondaryLabelColor : .labelColor
            cell.textField?.setAccessibilityName(account.messages == nil ? Words.notOpened : nil)
        default:
            cell.textField?.stringValue = account.sessions.formatted()
            cell.textField?.textColor = account.sessions == 0 ? .secondaryLabelColor : .labelColor
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let key = first.key else { return }
        sort = AccountSort(key: key, ascending: first.ascending)
        resort()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    @objc private func searchChanged() {
        filter = searchItem.searchField.stringValue.trimmingCharacters(in: .whitespaces)
        reload()
    }

    /// Sets the search as typed (the UI test)
    func search(_ text: String) {
        searchItem.searchField.stringValue = text
        searchChanged()
    }

    /// Sorts by a column as a click on its header does (the UI test)
    func sort(by key: String, ascending: Bool) {
        table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
    }

    // MARK: - Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let clicked = menu === table.menu ? table.clickedRow : -1
        // a right click on a row out of the selection acts on that row
        if clicked >= 0, !table.selectedRowIndexes.contains(clicked) {
            table.selectRowIndexes([clicked], byExtendingSelection: false)
        }
        if menu === table.menu {
            guard clicked >= 0 else { return }
            add(menu, "Edit\u{2026}", enabled: selectedUsers.count == 1) { [weak self] in self?.editSelected() }
            addCommand(menu, .makeDefault)
            addCommand(menu, .copyCredentials)
            menu.addItem(.separator())
            addCommand(menu, .removeAccounts)
            return
        }
        for command in [Command.addAccounts, .importUsers, .exportUsers] { addCommand(menu, command) }
        menu.addItem(.separator())
        addCommand(menu, .copyCredentials)
        addCommand(menu, .makeDefault)
    }

    private func addCommand(_ menu: NSMenu, _ command: Command) {
        guard let info = commands.first(where: { $0.id == command }) else { return }
        let enabled: Bool =
            switch command {
            case .makeDefault: selectedUsers.count == 1 && store.defaultAccount != selectedUsers.first
            case .removeAccounts: removeItem.isEnabled
            default: true
            }
        add(menu, command == .copyCredentials ? copyCredentialsTitle : info.label, enabled: enabled) { [weak self] in self?.app.run(command) }
    }

    /// Copy credentials says whose: the selected accounts', or all of them ("Copy all credentials") without a selection
    private var copyCredentialsTitle: String {
        let count = selectedUsers.count
        if count == 0 { return commands.first { $0.id == .copyCredentials }?.label ?? "" }
        if count == 1 { return Words.copyCredentialsOne }
        return Words.copyCredentialsSome.replacingOccurrences(of: "{n}", with: groupedNumber(count, locale: Self.locale))
    }

    private func add(_ menu: NSMenu, _ title: String, enabled: Bool, _ handler: @escaping () -> Void) {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.onSelect(handler)
        item.isEnabled = enabled
    }

    // MARK: - Changes

    /// Calls a change method; a failure shows its sentence, a result's text shows over the table
    private func change(_ method: String, _ params: [String: Any], done: (([String: Any]) -> Void)? = nil) {
        app.sidecar.send(method, params) { [weak self] reply in
            guard let self else { return }
            switch reply {
            case .success(let value):
                let result = value as? [String: Any] ?? [:]
                if let text = result["text"] as? String { self.showStatus(text) }
                done?(result)
            case .failure:
                self.app.report(reply)
            }
        }
    }

    @objc private func addClicked() { editAccount(nil) }
    @objc private func removeClicked() { removeSelected() }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        editSelected()
    }

    func editSelected() {
        guard selectedUsers.count == 1, let user = selectedUsers.first else { return }
        editAccount(store.rows.first { $0.user == user })
    }

    /// Add (nil) or edit an account in a sheet; the sidecar's answer to the change shows in the sheet
    func editAccount(_ account: AccountRow?) {
        let validName = { (values: [String: Any]) -> Bool in
            let name = values["username"] as? String ?? ""
            return !name.isEmpty && !name.contains(where: \.isWhitespace)
        }
        let values: [String: Any] = account.map { ["username": $0.user, "password": $0.password] } ?? [:]
        app.mainWindow.window?.editSheet(
            title: account == nil ? "Add test account" : "Edit test account", primary: account == nil ? Words.importUsersAdd : "OK",
            fields: [("User name", "username", nil, false), ("Password", "password", nil, false)], values: values, ready: validName,
            check: { values in
                let name = values["username"] as? String ?? ""
                if name.isEmpty { return Words.userNameMissing }
                if !validName(values) { return Words.userNameSpaces }
                if (values["password"] as? String ?? "").isEmpty { return Words.passwordMissing }
                return nil
            }
        ) { [weak self] values, finish in
            guard let self else { return finish(nil) }
            let name = values["username"] as? String ?? ""
            let password = values["password"] as? String ?? ""
            let (method, params): (String, [String: Any]) =
                account.map { ("updateAccount", ["user": $0.user, "username": name, "password": password]) }
                ?? ("addAccount", ["username": name, "password": password])
            self.app.sidecar.send(method, params) { [weak self] reply in
                switch reply {
                case .success:
                    finish(nil)
                    self?.reveal(name)
                case .failure(let error):
                    finish(error.message)
                }
            }
        }
    }

    /// Selects an account and scrolls to it (after an add or an edit, once the list came)
    private func reveal(_ user: String) {
        pendingReveal = user
        revealPending()
    }

    private var pendingReveal: String?

    private func revealPending() {
        guard let user = pendingReveal, let row = shown.firstIndex(where: { $0.user == user }) else { return }
        pendingReveal = nil
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    /// Remove (the button, Delete, Backspace): asks first when connected sessions are disconnected
    func removeSelected() {
        let users = selectedUsers
        guard !users.isEmpty, users.count < store.rows.count, let window = app.mainWindow.window else { return }
        app.sidecar.send("accountSessions", ["users": users]) { [weak self] reply in
            guard let self, case .success(let value) = reply, let info = value as? [String: Any] else { return }
            let remove = { self.change("removeAccounts", ["users": users]) }
            guard info["sessions"] as? Int ?? 0 > 0 else { return remove() }
            window.confirm(title: info["title"] as? String ?? "", text: info["text"] as? String ?? "", action: Words.removeAction, done: remove)
        }
    }

    func makeDefault() {
        guard selectedUsers.count == 1, let user = selectedUsers.first else { return }
        change("setDefaultAccount", ["user": user])
    }

    /// The `user:password` lines of the selection, or of every account without one
    func copyCredentials() {
        let users = selectedUsers
        app.sidecar.send("accountCredentials", users.isEmpty ? [:] : ["users": users]) { [weak self] reply in
            guard case .success(let value) = reply, let text = (value as? [String: Any])?["text"] as? String else { return }
            copyToClipboard(text)
            self?.showStatus(Words.credentialsCopied)
        }
    }

    private static let usersFileTypes: [UTType] = [.commaSeparatedText, .json, .plainText]

    func importUsers() {
        guard let window = app.mainWindow.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.usersFileTypes
        panel.message = Words.usersFileTypes
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            // the panel's sheet goes before the question's comes
            DispatchQueue.main.async { self.askImportMode(url, window) }
        }
    }

    private func askImportMode(_ url: URL, _ window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = Words.importUsersTitle
        alert.informativeText = Words.importUsersText + "\n\n" + Words.importUsersReplaceNote
        alert.addButton(withTitle: Words.importUsersAdd)
        alert.addButton(withTitle: Words.importUsersReplace)
        alert.addButton(withTitle: Words.cancel)
        alert.buttons[1].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            let mode = response == .alertFirstButtonReturn ? "add" : response == .alertSecondButtonReturn ? "replace" : nil
            guard let mode else { return }
            self?.change("importUsers", ["file": url.path, "mode": mode])
        }
    }

    func exportUsers() {
        guard let window = app.mainWindow.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.nameFieldStringValue = "users.csv"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.change("exportUsers", ["file": url.path])
        }
    }

    func addSeveral() {
        // one at a time: asked again (the menu works while a sheet shows) it leaves the one that shows or waits
        guard let window = app.mainWindow.window, !window.sheets.contains(where: { $0.identifier == AddSeveralSheet.identifier }) else { return }
        AddSeveralSheet(app: app) { [weak self] text in self?.showStatus(text) }.begin(on: window)
    }
}

/// The user name cell: the name, and the Default tag of the account that gets the mail naming none
final class AccountUserCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("account.user")
    private let name = NSTextField(labelWithString: "")
    let badge = TagView(Words.defaultBadge)

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = name
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.toolTip = Words.defaultAccount
        let stack = NSStackView(views: [name, badge])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ account: AccountRow) {
        name.stringValue = account.user
        badge.isHidden = !account.isDefault
        setAccessibilityName(account.isDefault ? "\(account.user), \(Words.defaultBadge)" : account.user)
    }

    /// The tag is a quiet pill, white on the selection
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { badge.emphasized = backgroundStyle == .emphasized }
    }
}

/// A small tag: its words in a rounded pill of the quiet fill, white on a selected row
final class TagView: NSView {
    private let label: NSTextField
    var emphasized = false {
        didSet {
            label.textColor = emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
            needsDisplay = true
        }
    }

    init(_ text: String) {
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .medium)
        label.textColor = .controlAccentColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        (emphasized ? NSColor.white.withAlphaComponent(0.25) : NSColor.controlAccentColor.withAlphaComponent(0.15)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

/// Add several: a user name pattern with {n}, how many, from which number, padded or not, and one password for all or
/// a generated one each. The preview under the fields (previewAccounts) says the first and last names and how many
/// exist already; creating them is one call (addAccounts)
private var addSeveralOwnerKey: UInt8 = 0

@MainActor
final class AddSeveralSheet: NSObject, NSTextFieldDelegate {
    private unowned let app: AppController
    private let done: (String) -> Void
    /// a sheet of its own (not an alert), so its buttons sit side by side at the bottom right as in a Mac dialog
    private let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    let addButton = NSButton(title: Words.addSeveralAction, target: nil, action: nil)
    let cancelButton = NSButton(title: Words.cancel, target: nil, action: nil)
    let pattern = NSTextField(string: Words.addSeveralPatternDefault)
    let count = NSTextField(string: "10")
    let first = NSTextField(string: "1")
    let pad = NSButton(checkboxWithTitle: Words.addSeveralPad, target: nil, action: nil)
    let samePassword = NSButton(radioButtonWithTitle: Words.addSeveralSamePassword, target: nil, action: nil)
    let generated = NSButton(radioButtonWithTitle: Words.addSeveralGenerate, target: nil, action: nil)
    let password = NSTextField(string: "")
    let preview = NSTextField(wrappingLabelWithString: "")
    private let previewRequest = SingleRequest()
    private var previewOK = false
    static let identifier = NSUserInterfaceItemIdentifier("addSeveral")

    init(app: AppController, done: @escaping (String) -> Void) {
        self.app = app
        self.done = done
        super.init()
    }

    /// The parameters as typed, nil while a number is not one
    private var params: [String: Any]? {
        guard let total = SettingRow.number(count.stringValue, min: 1, max: 10_000),
            let start = SettingRow.number(first.stringValue, min: 0, max: 1_000_000_000)
        else { return nil }
        var params: [String: Any] = [
            "pattern": pattern.stringValue.trimmingCharacters(in: .whitespaces), "count": total, "start": start, "pad": pad.state == .on,
        ]
        if samePassword.state == .on { params["password"] = password.stringValue }
        return params
    }

    func begin(on window: NSWindow) {
        for field in [pattern, count, first, password] {
            field.delegate = self
        }
        pattern.widthAnchor.constraint(equalToConstant: 260).isActive = true
        for field in [count, first] { field.widthAnchor.constraint(equalToConstant: 80).isActive = true }
        password.widthAnchor.constraint(equalToConstant: 200).isActive = true
        password.placeholderString = "Password"
        pattern.setAccessibilityName(Words.addSeveralPattern)
        count.setAccessibilityName(Words.addSeveralCount)
        first.setAccessibilityName(Words.addSeveralFirst)
        password.setAccessibilityName("Password")
        generated.state = .on
        for button in [pad, samePassword, generated] {
            button.target = self
            button.action = #selector(choiceChanged)
        }
        let grid = NSGridView(views: [
            [label(Words.addSeveralPattern), stacked(pattern, note(Words.addSeveralPatternNote))],
            [label(Words.addSeveralCount), count],
            [label(Words.addSeveralFirst), first],
            [NSGridCell.emptyContentView, stacked(pad, note(Words.addSeveralPadNote))],
            [label("Password"), stacked(samePassword, indented(password), generated)],
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        preview.textColor = .secondaryLabelColor
        preview.preferredMaxLayoutWidth = 400
        preview.setAccessibilityName("Preview")
        let title = NSTextField(labelWithString: Words.addSeveralTitle)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        addButton.bezelStyle = .push
        addButton.keyEquivalent = "\r"
        addButton.onClick { [weak self] in self?.submit(window) }
        cancelButton.bezelStyle = .push
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.onClick { [weak self] in
            guard let self else { return }
            window.endSheet(self.sheet)
        }
        // Cancel, then the default button at the trailing end
        // the buttons at the bottom right, the space before them taking the rest of the row
        let buttons = NSStackView(views: [NSView(), cancelButton, addButton])
        buttons.spacing = 12
        let stack = NSStackView(views: [title, grid, preview, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.setCustomSpacing(20, after: preview)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 480),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
        ])
        sheet.contentView = content
        sheet.initialFirstResponder = pattern
        sheet.setContentSize(content.fittingSize)
        choiceChanged()
        sheet.identifier = Self.identifier
        // the sheet keeps this alive until it ends: AppKit does not hold a sheet that waits behind another one, and a
        // released one crashes the window when its turn comes
        objc_setAssociatedObject(sheet, &addSeveralOwnerKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        window.beginSheet(sheet) { [sheet] _ in objc_setAssociatedObject(sheet, &addSeveralOwnerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text + ":") }

    private func note(_ text: String) -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: text)
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.preferredMaxLayoutWidth = 260
        return note
    }

    private func stacked(_ views: NSView...) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        return stack
    }

    /// The field of the same password, under its radio button and in line with its title
    private func indented(_ view: NSView) -> NSView {
        let holder = NSStackView(views: [view])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 2, right: 0)
        return holder
    }

    @objc private func choiceChanged() {
        password.isEnabled = samePassword.state == .on
        updatePreview()
    }

    func controlTextDidChange(_ obj: Notification) { updatePreview() }

    /// The first and last names and how many exist, asked as the fields change; Add waits for a preview that worked
    func updatePreview() {
        previewOK = false
        addButton.isEnabled = false
        previewRequest.run { [weak self] finish in
            guard let self else { return finish() }
            guard var params = self.params else {
                self.show(Words.addSeveralCount + ": 1 to 10,000", error: true)
                return finish()
            }
            params["password"] = nil
            self.app.sidecar.send("previewAccounts", params) { [weak self] reply in
                defer { finish() }
                guard let self else { return }
                switch reply {
                case .success(let value):
                    let info = value as? [String: Any] ?? [:]
                    let count = info["count"] as? Int ?? 0
                    let range = (count == 1 ? Words.addSeveralPreviewOne : Words.addSeveralPreview)
                        .replacingOccurrences(of: "{count}", with: groupedNumber(count, locale: AccountsView.locale))
                        .replacingOccurrences(of: "{first}", with: info["first"] as? String ?? "")
                        .replacingOccurrences(of: "{last}", with: info["last"] as? String ?? "")
                    let text = [range, info["text"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
                    self.previewOK = (info["count"] as? Int ?? 0) > (info["existing"] as? Int ?? 0)
                    self.show(text, error: false)
                case .failure(let error):
                    self.show(error.message, error: true)
                }
                let passwordReady = self.samePassword.state == .off || !self.password.stringValue.isEmpty
                self.addButton.isEnabled = self.previewOK && passwordReady
            }
        }
    }

    private func show(_ text: String, error: Bool) {
        preview.stringValue = text
        preview.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func submit(_ window: NSWindow) {
        guard let params else { return }
        addButton.isEnabled = false
        app.sidecar.send("addAccounts", params) { [weak self] reply in
            guard let self else { return }
            switch reply {
            case .success(let value):
                let result = value as? [String: Any] ?? [:]
                window.endSheet(self.sheet)
                self.done(result["text"] as? String ?? "")
            case .failure(let error):
                self.show(error.message, error: true)
            }
        }
    }
}

/// A cell of one label, its text cut at the end; numbers line up on the right in tabular digits
@MainActor
func textCell(_ identifier: NSUserInterfaceItemIdentifier, right: Bool = false, inset: CGFloat = 2) -> NSTableCellView {
    let cell = NSTableCellView()
    cell.identifier = identifier
    let text = NSTextField(labelWithString: "")
    text.lineBreakMode = .byTruncatingTail
    text.alignment = right ? .right : .left
    if right { text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
    text.translatesAutoresizingMaskIntoConstraints = false
    cell.addSubview(text)
    cell.textField = text
    NSLayoutConstraint.activate([
        text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: inset),
        text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -inset),
        text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
    ])
    return cell
}
