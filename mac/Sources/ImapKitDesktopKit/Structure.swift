// Structure (docs/design.md, Messages): a message the way IMAP describes it to a client, for client developers. The
// parts as a tree with their section numbers (what BODY[1.2] fetches), type, encoding, size and lines; the header
// fields in their order; and the BODYSTRUCTURE as a FETCH sends it, to copy into a test. The sidecar's
// messageStructure gives all three from ImapKit, so they never differ from what a client reads.
import AppKit

/// A part of the tree: the sidecar's `{ part, type, parameters, encoding, size, lines, disposition, filename, parts }`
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
        details = StructurePart.details(data)
    }

    /// What else a developer looks for: the disposition and file name, the charset, the boundary of a multipart
    static func details(_ data: [String: Any]) -> String {
        let parameters = data["parameters"] as? [String: Any] ?? [:]
        var items: [String] = []
        if let disposition = data["disposition"] as? String { items.append(disposition) }
        if let filename = data["filename"] as? String { items.append("\u{201C}\(filename)\u{201D}") }
        if let charset = parameters["charset"] as? String { items.append("charset \(charset)") }
        if let boundary = parameters["boundary"] as? String { items.append("boundary \(boundary)") }
        if let id = data["id"] as? String { items.append("Content-ID \(id)") }
        return items.joined(separator: ", ")
    }

    /// The section number as a FETCH names it; the multipart that is the message's body has none
    var label: String { part.isEmpty ? "Body" : part }
}

/// The Structure of a message in a sheet: Parts, Headers and BODYSTRUCTURE
@MainActor
final class StructureSheet: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    let outline = NSOutlineView()
    let headerTable = NSTableView()
    let switcher = NSSegmentedControl(labels: ["Parts", "Headers", "BODYSTRUCTURE"], trackingMode: .selectOne, target: nil, action: nil)
    private let root: StructurePart
    private let headers: [(name: String, value: String)]
    private let bodystructure: String
    private let tabs = NSTabView()
    private var parent: NSWindow?

    init(title: String, structure: [String: Any]) {
        root = StructurePart(structure["structure"] as? [String: Any] ?? [:])
        headers = (structure["headers"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["value"] as? String ?? "") }
        bodystructure = structure["bodystructure"] as? String ?? ""
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 520, height: 320)
        super.init()

        let heading = NSTextField(labelWithString: "Structure of \u{201C}\(title)\u{201D}")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copy = NSButton(title: "Copy BODYSTRUCTURE", target: nil, action: nil)
        copy.onClick { [weak self] in copyToClipboard(self?.bodystructure ?? "") }
        let close = NSButton(title: "Close", target: nil, action: nil)
        close.keyEquivalent = "\u{1b}"
        close.onClick { [weak self] in self?.close() }
        let top = NSStackView(views: [heading, NSView(), copy, close])
        top.spacing = 8

        switcher.selectedSegment = 0
        switcher.target = self
        switcher.action = #selector(switchTab)
        switcher.setAccessibilityLabel("View")

        tabs.tabViewType = .noTabsNoBorder
        for (label, view) in [("Parts", partsView()), ("Headers", headersView()), ("BODYSTRUCTURE", bodystructureView())] {
            let item = NSTabViewItem(identifier: label)
            item.label = label
            item.view = view
            tabs.addTabViewItem(item)
        }

        let line = SeparatorLine()
        let content = NSView()
        for item in [top, switcher, line, tabs] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(item)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            switcher.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 12),
            switcher.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            line.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: line.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
    }

    @objc func switchTab() {
        tabs.selectTabViewItem(at: switcher.selectedSegment)
    }

    private func column(_ id: String, _ title: String, width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        return column
    }

    private func scrolled(_ table: NSTableView) -> NSScrollView {
        table.style = .inset
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        return scroll
    }

    private func partsView() -> NSView {
        for (id, title, width) in [("part", "Part", 90.0), ("type", "Type", 170.0), ("encoding", "Encoding", 110.0), ("size", "Size", 80.0), ("lines", "Lines", 60.0), ("details", "Details", 200.0)] {
            outline.addTableColumn(column(id, title, width: width))
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Parts")
        return scrolled(outline)
    }

    private func headersView() -> NSView {
        headerTable.addTableColumn(column("name", "Name", width: 180))
        headerTable.addTableColumn(column("value", "Value", width: 520))
        headerTable.dataSource = self
        headerTable.delegate = self
        headerTable.usesAutomaticRowHeights = true
        headerTable.setAccessibilityLabel("Headers")
        return scrolled(headerTable)
    }

    private func bodystructureView() -> NSView {
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 12, height: 10)
        text.string = bodystructure
        text.setAccessibilityLabel("BODYSTRUCTURE")
        scroll.drawsBackground = false
        return scroll
    }

    // MARK: - Parts

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? 1 : (item as? StructurePart)?.parts.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        item == nil ? root : (item as! StructurePart).parts[index]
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

    // MARK: - Sheet

    func begin(on parent: NSWindow) {
        self.parent = parent
        objc_setAssociatedObject(window, &structureOwnerKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        parent.beginSheet(window)
    }

    func close() {
        parent?.endSheet(window)
        objc_setAssociatedObject(window, &structureOwnerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

private var structureOwnerKey: UInt8 = 0
