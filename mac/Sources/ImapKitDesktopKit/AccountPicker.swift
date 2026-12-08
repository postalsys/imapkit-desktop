// The account picker of Messages: a pop-up button that opens a popover with a search field over the list of the test
// accounts, so a thousand accounts are found by typing a few letters. The list comes from the app's AccountsStore
// (accountList), which opens no mailboxes.
import AppKit

/// A pop-up button that shows the chosen account and opens the picker's popover instead of a menu
final class AccountPickerButton: NSPopUpButton {
    var onOpen: (() -> Void)?

    override func mouseDown(with event: NSEvent) { onOpen?() }

    /// Space, Return and the arrows open the picker from the keyboard, as they open a pop-up's menu
    override func keyDown(with event: NSEvent) {
        if [49, 36, 76, 125, 126].contains(event.keyCode) { onOpen?() } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen?()
        return true
    }

    /// The chosen account as the button's one item
    func show(_ account: String?) {
        removeAllItems()
        addItem(withTitle: account ?? "")
    }
}

/// The popover: the search field, then the accounts that hold what is typed; Return or a click chooses, Escape closes
@MainActor
final class AccountPicker: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let popover = NSPopover()
    let search = NSSearchField()
    let table = NSTableView()
    private(set) var shown: [String] = []
    private var all: [String] = []
    private var chosen: String?
    private var defaultAccount: String?
    var onChoose: ((String) -> Void)?
    /// the search and the list, in the picker's own popover or in the folder picker's (showInline)
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 360))
    /// the place of the list in the folder picker's popover, with the way back to the folders, while it shows there
    private var inline: NSView?
    private var onBack: (() -> Void)?
    /// whether the list shows, in its popover or in the folder picker's
    var isOpen: Bool { popover.isShown || inline != nil }
    /// the height the list wants, for the folder picker's popover to follow
    var onResize: ((CGFloat) -> Void)?

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("account"))
        table.addTableColumn(column)
        table.headerView = nil
        // rows of 24 points, the selection an inset rounded band, as in a Mac source list
        table.style = .inset
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.setAccessibilityName("Test accounts")
        search.placeholderString = Words.accountsSearch
        search.setAccessibilityName(Words.accountsSearch)
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.target = self
        search.action = #selector(searchChanged)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        for item in [search, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(item)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
        ])
        let controller = NSViewController()
        controller.view = NSView(frame: content.frame)
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
    }

    /// Opens under the button with every account and the chosen one selected, the search field taking the keys
    func show(_ accounts: [String], chosen: String?, defaultAccount: String?, under button: NSView) {
        // a popover needs a view in a window to point at (AppKit throws otherwise)
        guard button.window != nil, let holder = popover.contentViewController?.view else { return }
        prepare(accounts, chosen: chosen, defaultAccount: defaultAccount)
        place(content, in: holder)
        width = max(280, button.bounds.width)
        filter()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(search)
    }

    /// In the folder picker's popover (a narrow window): the list takes the folders' place under a way back to them,
    /// a second popover over the first would cover it
    func showInline(_ accounts: [String], chosen: String?, defaultAccount: String?, in holder: NSView, back: @escaping () -> Void) {
        prepare(accounts, chosen: chosen, defaultAccount: defaultAccount)
        onBack = back
        let backButton = NSButton(title: "\u{2039} Mailboxes", target: nil, action: nil)
        backButton.bezelStyle = .texturedRounded
        backButton.showsBorderOnlyWhileMouseInside = true
        backButton.toolTip = "Back to the folders"
        backButton.onClick { [weak self] in self?.closeInline() }
        let view = NSView()
        backButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backButton)
        place(content, in: view, top: backButton.bottomAnchor)
        NSLayoutConstraint.activate([
            backButton.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            backButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
        ])
        place(view, in: holder)
        inline = view
        width = holder.bounds.width
        filter()
        holder.window?.makeFirstResponder(search)
    }

    /// Back to the folders (the way back, Escape or a pick)
    func closeInline() {
        guard let view = inline else { return }
        inline = nil
        view.removeFromSuperview()
        let back = onBack
        onBack = nil
        back?()
    }

    private func prepare(_ accounts: [String], chosen: String?, defaultAccount: String?) {
        all = accounts
        self.chosen = chosen
        self.defaultAccount = defaultAccount
        search.stringValue = ""
    }

    /// Pins a view to all edges of another (or under a view at the top)
    private func place(_ view: NSView, in holder: NSView, top: NSLayoutYAxisAnchor? = nil) {
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: top ?? holder.topAnchor, constant: top == nil ? 0 : 4),
            view.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
        ])
    }

    @objc private func searchChanged() { filter() }

    /// The accounts whose user name holds the search (any case), the chosen one selected, else the first
    func filter() {
        shown = accountsMatching(all, search.stringValue) { $0 }
        table.reloadData()
        fit()
        select(shown.firstIndex { $0 == chosen } ?? 0)
    }

    private var width: CGFloat = 280

    /// As high as the accounts that show, up to 12 rows (more scroll), at least one row's height
    private func fit() {
        let rows = CGFloat(min(max(shown.count, 1), 12))
        let height = (10 + search.intrinsicContentSize.height + 8 + rows * (table.rowHeight + table.intercellSpacing.height) + 8).rounded(.up)
        if inline != nil {
            onResize?(height + 8 + 28)
            return
        }
        let size = NSSize(width: width, height: height)
        if popover.contentSize != size { popover.contentSize = size }
    }

    private func select(_ row: Int) {
        guard row >= 0, row < shown.count else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    /// Up and Down in the search field move the selection, Return chooses, Escape closes
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let step = commandSelector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            select(max(0, min(shown.count - 1, table.selectedRow + step)))
            return true
        case #selector(NSResponder.insertNewline(_:)):
            choose(table.selectedRow)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if inline != nil { closeInline() } else { popover.close() }
            return true
        default:
            return false
        }
    }

    @objc private func clicked() { choose(table.clickedRow) }

    func choose(_ row: Int) {
        guard row >= 0, row < shown.count else { return }
        let account = shown[row]
        popover.close()
        closeInline()
        onChoose?(account)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    /// The selected account in the accent color while the search field has the keys: it is what Return chooses
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: EmphasizedRowView.identifier, owner: nil) as? EmphasizedRowView ?? EmphasizedRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: PickerAccountCell.identifier, owner: nil) as? PickerAccountCell ?? PickerAccountCell()
        cell.show(shown[row], current: shown[row] == chosen, isDefault: shown[row] == defaultAccount)
        return cell
    }
}

/// A row view whose selection is always drawn in the accent color
final class EmphasizedRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("picker.row")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }
}

/// A row of the picker: a checkmark on the account that shows, the name, and the Default tag
final class PickerAccountCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("picker.account")
    private let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Current") ?? NSImage())
    private let name = NSTextField(labelWithString: "")
    private let badge = TagView(Words.defaultBadge)

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        check.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        check.widthAnchor.constraint(equalToConstant: 14).isActive = true
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = name
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = NSStackView(views: [check, name, badge])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ account: String, current: Bool, isDefault: Bool) {
        name.stringValue = account
        // the mark keeps its place, so the names line up
        check.alphaValue = current ? 1 : 0
        badge.isHidden = !isDefault
        setAccessibilityName([account, isDefault ? Words.defaultBadge : nil, current ? "current" : nil].compactMap { $0 }.joined(separator: ", "))
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let selected = backgroundStyle == .emphasized
            badge.emphasized = selected
            check.contentTintColor = selected ? .alternateSelectedControlTextColor : .controlAccentColor
        }
    }
}
