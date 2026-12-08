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
    var onChoose: ((String) -> Void)?

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("account"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowSizeStyle = .default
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
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 360))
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
        controller.view = content
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
    }

    /// Opens under the button with every account and the chosen one selected, the search field taking the keys
    func show(_ accounts: [String], chosen: String?, under button: NSView) {
        // a popover needs a view in a window to point at (AppKit throws otherwise)
        guard button.window != nil else { return }
        all = accounts
        self.chosen = chosen
        search.stringValue = ""
        width = max(280, button.bounds.width)
        filter()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(search)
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
            popover.close()
            return true
        default:
            return false
        }
    }

    @objc private func clicked() { choose(table.clickedRow) }

    func choose(_ row: Int) {
        guard row >= 0, row < shown.count else { return }
        popover.close()
        onChoose?(shown[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    /// The selected account in the accent color while the search field has the keys: it is what Return chooses
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: EmphasizedRowView.identifier, owner: nil) as? EmphasizedRowView ?? EmphasizedRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("picker.account")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView ?? textCell(identifier, inset: 8)
        cell.textField?.lineBreakMode = .byTruncatingMiddle
        cell.textField?.stringValue = shown[row]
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
