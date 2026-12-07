// Structure (docs/design.md, Messages): a message the way IMAP describes it to a client, for client developers. The
// parts as a tree with their section numbers (what BODY[1.2] fetches), type, encoding, size and lines; the header
// fields in their order; and the BODYSTRUCTURE as a FETCH sends it, to copy into a test. The sidecar's
// messageStructure gives all three from ImapKit, so they never differ from what a client reads.
import AppKit

/// A part of the tree: the sidecar's `{ part, type, encoding, size, lines, details, parts }`
final class StructurePart: NSObject {
    let part: String
    let type: String
    let encoding: String
    let size: Int?
    let lines: Int?
    let details: String
    let parts: [StructurePart]

    init(_ data: [String: Any]) {
        part = data["part"] as? String ?? ""
        type = data["type"] as? String ?? ""
        encoding = data["encoding"] as? String ?? ""
        size = data["size"] as? Int
        lines = data["lines"] as? Int
        parts = (data["parts"] as? [[String: Any]] ?? []).map(StructurePart.init)
        // the disposition and file name, the charset, the boundary, the Content-ID, as the sidecar joins them
        details = data["details"] as? String ?? ""
    }

    /// The section number as a FETCH names it; the multipart that is the message's body has none
    var label: String { part.isEmpty ? "Body" : part }
}

/// The Structure of a message in the reading pane: Parts, Headers and BODYSTRUCTURE, switched at its top
@MainActor
final class StructureView: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let view = LayoutView()
    /// what the parts tree leaves out at its width: below 560 points the details go on a second line under the type,
    /// below 480 the encoding too
    private var folded = (details: false, encoding: false)
    let outline = NSOutlineView()
    let headerTable = NSTableView()
    let switcher = NSSegmentedControl(labels: ["Parts", "Headers", "BODYSTRUCTURE"], trackingMode: .selectOne, target: nil, action: nil)
    private(set) var bodystructure = ""
    private var root: StructurePart?
    private var headers: [(name: String, value: String)] = []
    private let bodystructureText = NSTextView()
    private let tabs = NSTabView()

    override init() {
        super.init()
        switcher.selectedSegment = 0
        switcher.controlSize = .small
        switcher.target = self
        switcher.action = #selector(switchTab)
        switcher.setAccessibilityLabel("Structure view")
        switcher.setToolTip("The parts with their section numbers", forSegment: 0)
        switcher.setToolTip("The header fields in their order", forSegment: 1)
        switcher.setToolTip("The BODYSTRUCTURE as a FETCH sends it", forSegment: 2)

        tabs.tabViewType = .noTabsNoBorder
        for (label, view) in [("Parts", partsView()), ("Headers", headersView()), ("BODYSTRUCTURE", bodystructureView())] {
            let item = NSTabViewItem(identifier: label)
            item.label = label
            item.view = view
            tabs.addTabViewItem(item)
        }

        for item in [switcher, tabs] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        view.onLayout = { [weak self] _ in self?.fitColumns() }
        // the clip view gets its width after the pane's layout pass: the columns follow it too
        if let clip = outline.enclosingScrollView?.contentView {
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: clip)
        }
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            switcher.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            tabs.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 8),
            tabs.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Shows the sidecar's messageStructure of a message, nil for none
    func show(_ structure: [String: Any]?) {
        root = structure.map { StructurePart($0["structure"] as? [String: Any] ?? [:]) }
        headers = (structure?["headers"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["value"] as? String ?? "") }
        bodystructure = structure?["bodystructure"] as? String ?? ""
        bodystructureText.string = bodystructure
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        fitColumns()
        headerTable.reloadData()
    }

    /// Part, Size, Lines and Encoding keep their widths, Type and Details share what the pane has left (Type at least
    /// 96 points, a narrow pane scrolls to Encoding and Details)
    /// The parts fill the pane's width and never scroll sideways: Part, Size and Lines keep their widths, Type and
    /// Details share the rest; a narrow pane folds the details (below 560) and the encoding (below 480) under the type
    private func fitColumns() {
        guard let width = outline.enclosingScrollView?.contentView.bounds.width, width > 0 else { return }
        let fold = (details: width < 560, encoding: width < 480)
        if fold != folded {
            folded = fold
            outline.tableColumn(withIdentifier: .init("details"))?.isHidden = fold.details
            outline.tableColumn(withIdentifier: .init("encoding"))?.isHidden = fold.encoding
            outline.reloadData()
            outline.expandItem(nil, expandChildren: true)
        }
        let shown = outline.tableColumns.filter { !$0.isHidden }
        let fixed = shown.filter { ["part", "size", "lines", "encoding"].contains($0.identifier.rawValue) }.map(\.width).reduce(0, +)
        let spacing = outline.intercellSpacing.width * CGFloat(shown.count) + 24
        let rest = max(80, width - fixed - spacing)
        outline.tableColumn(withIdentifier: .init("type"))?.width = (fold.details ? rest : rest * 0.5).rounded(.down)
        if !fold.details { outline.tableColumn(withIdentifier: .init("details"))?.width = (rest * 0.5).rounded(.down) }
    }

    @objc private func clipResized() { fitColumns() }

    /// A row with a folded column's text under its type is two lines high
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let part = item as? StructurePart else { return outlineView.rowHeight }
        let under = (folded.encoding && !part.encoding.isEmpty) || (folded.details && !part.details.isEmpty)
        return under ? 38 : 22
    }

    @objc func switchTab() {
        tabs.selectTabViewItem(at: switcher.selectedSegment)
    }

    private func column(_ id: String, _ title: String, width: CGFloat, right: Bool = false) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        column.minWidth = min(width, 44)
        if right { column.headerCell.alignment = .right }
        return column
    }

    private func scrolled(_ table: NSTableView) -> NSScrollView {
        table.style = .inset
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        // the parts fit the width (fitColumns), the headers wrap
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    private func partsView() -> NSView {
        // numbers line up on the right, as in Finder's Size column
        // Size and Lines come right after Type, so a narrow pane still shows them and scrolls to the rest
        for (id, title, width, right) in [("part", "Part", 64.0, false), ("type", "Type", 160.0, false), ("size", "Size", 64.0, true),
                                          ("lines", "Lines", 44.0, true), ("encoding", "Encoding", 76.0, false), ("details", "Details", 200.0, false)] {
            outline.addTableColumn(column(id, title, width: width, right: right))
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.intercellSpacing.width = 8
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Parts")
        return scrolled(outline)
    }

    private func headersView() -> NSView {
        headerTable.addTableColumn(column("name", "Name", width: 160))
        headerTable.addTableColumn(column("value", "Value", width: 360))
        headerTable.dataSource = self
        headerTable.delegate = self
        headerTable.usesAutomaticRowHeights = true
        headerTable.setAccessibilityLabel("Headers")
        return scrolled(headerTable)
    }

    private func bodystructureView() -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.documentView = bodystructureText
        bodystructureText.isEditable = false
        bodystructureText.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        bodystructureText.textContainerInset = NSSize(width: 12, height: 10)
        bodystructureText.isVerticallyResizable = true
        bodystructureText.autoresizingMask = [.width]
        bodystructureText.setAccessibilityLabel("BODYSTRUCTURE")
        bodystructureText.drawsBackground = false
        scroll.drawsBackground = false
        return scroll
    }

    // MARK: - Parts

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? (root == nil ? 0 : 1) : (item as? StructurePart)?.parts.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        item == nil ? root! : (item as! StructurePart).parts[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? StructurePart)?.parts.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let part = item as? StructurePart, let id = tableColumn?.identifier.rawValue else { return nil }
        let value: String = switch id {
        case "part": part.label
        case "type": part.type
        case "encoding": part.encoding
        case "size": part.size.map(sizeText) ?? ""
        case "lines": part.lines.map(String.init) ?? ""
        default: part.details
        }
        let cell = label(value, monospaced: id == "part")
        cell.textColor = id == "details" ? .secondaryLabelColor : .labelColor
        if id == "size" || id == "lines" { cell.alignment = .right }
        // a folded column's text goes on a second, dim line under the type
        let under = [folded.encoding ? part.encoding : "", folded.details ? part.details : ""].filter { !$0.isEmpty }
        if id == "type", !under.isEmpty {
            let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            let text = NSMutableAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor])
            text.append(NSAttributedString(string: "\n" + under.joined(separator: ", "), attributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor]))
            cell.attributedStringValue = text
            cell.lineBreakMode = .byWordWrapping
            cell.maximumNumberOfLines = 0
            cell.preferredMaxLayoutWidth = tableColumn?.width ?? 0
        }
        return cell
    }

    // MARK: - Headers

    func numberOfRows(in tableView: NSTableView) -> Int { headers.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let field = headers[row]
        let cell = label(tableColumn?.identifier.rawValue == "name" ? field.name : field.value, monospaced: false)
        cell.textColor = tableColumn?.identifier.rawValue == "name" ? .secondaryLabelColor : .labelColor
        cell.lineBreakMode = .byCharWrapping
        cell.maximumNumberOfLines = 0
        return cell
    }

    private func label(_ text: String, monospaced: Bool) -> NSTextField {
        let cell = NSTextField(labelWithString: text)
        cell.lineBreakMode = .byTruncatingTail
        cell.isSelectable = true
        if monospaced { cell.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
        return cell
    }
}
