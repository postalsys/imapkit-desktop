// Outline, the Structure editor's mode for reading (docs/structure-view-plan.md): a row per part, drawn by
// StructureRowCell. The gutter holds the section number (dimmed and right-aligned like line numbers), the problem
// icon and the fold arrow; then the indent guides, the media type's chip and the type in its color, the encoding, the
// size with a bar scaled to the whole message, and the details. An embedded message has its envelope as a row that
// opens to its fields. Rows never scroll sideways: a narrow pane puts the details (below 560 points) and the encoding
// (below 480) on a second line.
import AppKit

/// Where the columns of the rows are, for the pane's width
struct OutlineMetrics {
    var numberWidth: CGFloat = 0
    var gutter: CGFloat = 0
    var encodingX: CGFloat = 0
    var sizeX: CGFloat = 0
    var barX: CGFloat = 0
    var detailsX: CGFloat = 0
    var width: CGFloat = 0
    var foldDetails = false
    var foldEncoding = false

    static let indent: CGFloat = 14
    static let chip: CGFloat = 20
    static let sizeWidth: CGFloat = 64
    static let barWidth: CGFloat = 36
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let typeFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let smallFont = NSFont.systemFont(ofSize: 12)
    static let sizeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    init() {}

    init(_ document: StructureDocument, width: CGFloat) {
        self.width = width
        numberWidth = ceil(document.nodes.map { ($0.part as NSString).size(withAttributes: [.font: Self.numberFont]).width }.max() ?? 0)
        // the number, the problem icon and the fold arrow
        gutter = 8 + max(numberWidth, 14) + 4 + 16 + 14
        foldDetails = width < 560
        foldEncoding = width < 480
        let typeEnd =
            document.nodes.map { node in
                content(node.depth) + Self.chip + 6 + (node.type as NSString).size(withAttributes: [.font: Self.typeFont]).width
            }.max() ?? gutter
        let encodingWidth = (document.nodes.compactMap(\.encoding).map { ($0 as NSString).size(withAttributes: [.font: Self.smallFont]).width }.max() ?? 0) + 14
        // the type column takes what it needs, at most about half of a wide pane
        encodingX = min(typeEnd + 14, max(gutter + 160, width * (foldDetails ? 0.6 : 0.45)))
        sizeX = foldEncoding ? encodingX : encodingX + encodingWidth
        barX = sizeX + Self.sizeWidth + 6
        detailsX = barX + Self.barWidth + 14
    }

    /// Where a part of the depth starts, after the gutter and the indent guides
    func content(_ depth: Int) -> CGFloat { gutter + CGFloat(depth) * Self.indent }

    /// the height of one line of the small font, and of a row of one line
    static let smallLine = ceil(smallFont.ascender - smallFont.descender + smallFont.leading)
    static let rowHeight: CGFloat = 26

    /// The height of a text of the small font wrapped at a width
    static func wrappedHeight(_ text: String, width: CGFloat) -> CGFloat {
        ceil(
            (text as NSString).boundingRect(
                with: NSSize(width: max(width, 40), height: 100_000), options: [.usesLineFragmentOrigin],
                attributes: [.font: smallFont]
            ).height)
    }

    /// Where the folded line under the type starts
    func underX(_ node: StructureNode) -> CGFloat { content(node.depth) + Self.chip + 4 }

    /// What goes on the line under the type: the encoding below 480 points, the details below 560
    func under(_ node: StructureNode) -> String {
        [foldEncoding ? node.encoding : nil, foldDetails && !node.details.isEmpty ? node.details : nil].compactMap { $0 }.joined(separator: ", ")
    }

    /// The height of a part's row: the details are never cut off, they wrap in their column (or under the type)
    func height(of node: StructureNode, width: CGFloat? = nil) -> CGFloat {
        let width = width ?? self.width
        let under = under(node)
        if !under.isEmpty { return Self.rowHeight - 4 + Self.wrappedHeight(under, width: width - 8 - underX(node)) + 4 }
        guard !node.details.isEmpty else { return Self.rowHeight }
        let details = Self.wrappedHeight(node.details, width: width - 8 - detailsX)
        return Self.rowHeight + max(0, details - Self.smallLine)
    }
}

/// The table of the rows: the keys of the editor (docs/structure-view-plan.md, Keyboard)
final class StructureTable: NSTableView {
    weak var owner: StructureView?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard let owner, modifiers.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 123: owner.foldKey(open: false)
        case 124: owner.foldKey(open: true)
        case 36, 76: owner.openInspector()
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { owner?.copySelectedPart() }

    /// A click on a fold arrow folds, anywhere else selects
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        if row >= 0, let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? StructureRowCell, cell.isArrow(at: convert(point, to: cell)) {
            cell.onArrow?()
            return
        }
        super.mouseDown(with: event)
    }
}

/// The rows of Outline
@MainActor
final class StructureOutline: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var owner: StructureView? { didSet { table.owner = owner } }
    let table = StructureTable()
    let scroll = NSScrollView()
    private(set) var rows: [OutlineRow] = []
    private(set) var metrics = OutlineMetrics()
    /// the width the rows' heights were measured at
    private var heightsWidth: CGFloat = 0
    /// the message the metrics were measured for (StructureView.generation)
    private var measured = -1
    private var syncing = false
    private let emptyLabel = NSTextField(labelWithString: Words.structureNoMatch)

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("part"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = StructurePalette.background
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityName("Parts")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.backgroundColor = StructurePalette.background
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
        ])
        // the rows follow the pane's width
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
    }

    @objc private func resized() {
        guard let document = owner?.document else { return }
        let width = scroll.contentView.bounds.width
        guard abs(width - heightsWidth) > 0.5 else { return }
        heightsWidth = width
        metrics = OutlineMetrics(document, width: width)
        table.tableColumns.first?.width = width
        // the wrapped details change the rows' heights with the width
        noteHeights()
        for row in 0..<rows.count {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? StructureRowCell)?.metrics = metrics
        }
    }

    /// The rows take their new heights at once: NSTableView animates a height change by default, and while it runs
    /// the rows are between their old and new sizes, a row too short for its details (as a slower Mac shows)
    private func noteHeights() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }
    }

    /// The rows again, after the document, the folding or the filter changed
    func reload() {
        guard let owner, let document = owner.document else {
            rows = []
            table.reloadData()
            emptyLabel.isHidden = true
            return
        }
        rows = document.rows(folded: owner.folded, openEnvelopes: owner.openEnvelopes, filter: owner.filter)
        // the columns depend on the message and the width only, not on the folding or the filter
        let width = max(scroll.contentView.bounds.width, 200)
        if measured != owner.generation || abs(metrics.width - width) > 0.5 {
            metrics = OutlineMetrics(document, width: width)
            measured = owner.generation
        }
        table.tableColumns.first?.width = metrics.width
        table.reloadData()
        // the heights follow the wrapped details at this width
        heightsWidth = metrics.width
        noteHeights()
        emptyLabel.isHidden = !rows.isEmpty
        syncSelection()
    }

    /// The table's selection follows the editor's
    func syncSelection() {
        guard let selected = owner?.selected, let row = rows.firstIndex(of: .part(selected)) else {
            syncing = true
            table.deselectAll(nil)
            syncing = false
            return
        }
        syncing = true
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        syncing = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard case .part(let index) = rows[row], let node = owner?.document?.nodes[index] else { return 22 }
        return metrics.height(of: node)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let owner, let document = owner.document else { return nil }
        let cell = tableView.makeView(withIdentifier: StructureRowCell.identifier, owner: nil) as? StructureRowCell ?? StructureRowCell()
        let item = rows[row]
        let index = item.node
        let filtering = !owner.filter.trimmingCharacters(in: .whitespaces).isEmpty
        cell.configure(
            row: item, document: document, metrics: metrics, folded: owner.folded.contains(index),
            envelopeOpen: owner.openEnvelopes.contains(index), dimmed: filtering && !document.nodes[index].matches(owner.filter))
        switch item {
        case .part: cell.onArrow = { [weak owner] in owner?.toggleFold(index) }
        case .envelope, .field: cell.onArrow = { [weak owner] in owner?.toggleEnvelope(index) }
        }
        return cell
    }

    /// The envelope's rows are not parts: they cannot be selected, a click on the envelope row opens it
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .envelope(let index) = rows[row] {
            owner?.toggleEnvelope(index)
            return false
        }
        if case .field = rows[row] { return false }
        return true
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, table.selectedRow >= 0, case .part(let index) = rows[table.selectedRow] else { return }
        owner?.select(index, from: self)
    }
}

/// A row of Outline, drawn: the gutter, the guides, the chip, the type, the encoding, the size with its bar and the
/// details; in white on the selection while the table has the keys
final class StructureRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("structureRow")
    private var item = OutlineRow.part(0)
    private var node: StructureNode?
    var metrics = OutlineMetrics() { didSet { needsDisplay = true } }
    private var folded = false
    private var envelopeOpen = false
    private var dimmed = false
    var onArrow: (() -> Void)?

    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The row is laid out at the width of the pane (OutlineMetrics), whatever width the table gave the reused view:
    /// the heights are measured at that width, the text wraps at it
    func configure(row: OutlineRow, document: StructureDocument, metrics: OutlineMetrics, folded: Bool, envelopeOpen: Bool, dimmed: Bool) {
        item = row
        node = document.nodes[row.node]
        self.metrics = metrics
        self.folded = folded
        self.envelopeOpen = envelopeOpen
        self.dimmed = dimmed
        switch row {
        case .part: setAccessibilityName(node?.label)
        case .envelope: setAccessibilityName(Words.structureEnvelope + ", " + (envelopeOpen ? "open" : "folded"))
        case .field(_, let field):
            let entry = node?.envelope?[field]
            setAccessibilityName("\(entry?.label ?? ""): \(entry?.value ?? "NIL")")
        }
        needsDisplay = true
    }

    private var selectedLook: Bool { backgroundStyle == .emphasized }
    /// how the row's inks look, for the cached symbol images: selected, dimmed by the filter, or plain
    private var look: String { selectedLook ? "selected" : dimmed ? "dimmed" : "plain" }

    private func ink(_ color: NSColor) -> NSColor {
        let base = selectedLook ? NSColor.alternateSelectedControlTextColor : color
        return dimmed ? base.withAlphaComponent(0.45) : base
    }

    /// The fold arrow's place: in the gutter for a part, before the label for an envelope
    private var arrowRect: NSRect {
        switch item {
        case .part: NSRect(x: metrics.gutter - 14, y: 0, width: 14, height: min(bounds.height, 26))
        default: NSRect(x: metrics.content(depth) - 2, y: 0, width: 14, height: bounds.height)
        }
    }

    private var depth: Int {
        guard let node else { return 0 }
        switch item {
        case .part: return node.depth
        case .envelope: return node.depth + 1
        case .field: return node.depth + 2
        }
    }

    /// The height the row needs for its wrapped details, for the UI test: the row must be as tall
    var neededHeight: CGFloat {
        guard case .part = item, let node else { return 0 }
        return metrics.height(of: node)
    }

    func isArrow(at point: NSPoint) -> Bool {
        switch item {
        case .part: node?.canFold == true && arrowRect.insetBy(dx: -2, dy: 0).contains(point)
        case .envelope: true
        case .field: false
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let node else { return }
        let lineHeight: CGFloat = 26
        // the indent guides, one per level the row is in
        NSColor.separatorColor.withAlphaComponent(selectedLook ? 0 : 0.6).setFill()
        for level in 0..<depth {
            NSRect(x: metrics.content(level) + 6, y: 0, width: 1, height: bounds.height).fill()
        }
        switch item {
        case .part: drawPart(node, lineHeight: lineHeight)
        case .envelope:
            drawArrow(open: envelopeOpen, at: arrowRect)
            draw(
                Words.structureEnvelope, x: metrics.content(depth) + 14, y: 0, height: bounds.height, font: OutlineMetrics.smallFont,
                color: .secondaryLabelColor,
                maxX: metrics.width - 8)
        case .field(_, let field):
            guard let entry = node.envelope?[field] else { return }
            let x = metrics.content(depth)
            draw(entry.label, x: x, y: 0, height: bounds.height, font: OutlineMetrics.smallFont, color: .secondaryLabelColor, maxX: x + 84)
            // NIL as Wire writes it: monospaced, in the NIL color
            draw(
                entry.value ?? "NIL", x: x + 92, y: 0, height: bounds.height,
                font: entry.value == nil ? NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular) : OutlineMetrics.smallFont,
                color: entry.value == nil ? StructureColors.nil.color : .labelColor, maxX: metrics.width - 8)
        }
    }

    private func drawPart(_ node: StructureNode, lineHeight: CGFloat) {
        let color = StructurePalette.color(node.majorType)
        // the gutter: the number, the problem icon, the fold arrow
        let number = node.part as NSString
        let numberSize = number.size(withAttributes: [.font: OutlineMetrics.numberFont])
        draw(
            node.part, x: 8 + max(metrics.numberWidth, 14) - numberSize.width, y: 0, height: lineHeight, font: OutlineMetrics.numberFont,
            color: .secondaryLabelColor, maxX: metrics.gutter)
        if let icon = StructurePalette.problemImage(node.problems) {
            icon.draw(in: NSRect(x: 8 + max(metrics.numberWidth, 14) + 2, y: (lineHeight - 14) / 2, width: 14, height: 14).integral)
        }
        if node.canFold { drawArrow(open: !folded, at: arrowRect) }
        // the chip, then the type in its color
        let x = metrics.content(node.depth)
        let chip = NSRect(x: x, y: (lineHeight - 16) / 2, width: OutlineMetrics.chip - 2, height: 16)
        let chipPath = NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4)
        (selectedLook ? NSColor.white.withAlphaComponent(0.25) : color.withAlphaComponent(0.16)).setFill()
        chipPath.fill()
        if let symbol = StructurePalette.symbolImage(
            StructurePalette.symbol(node.majorType), pointSize: 9, weight: .semibold, color: ink(color),
            key: "\(node.majorType)|\(look)")
        {
            let size = symbol.size
            symbol.draw(in: NSRect(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2, width: size.width, height: size.height).integral)
        }
        let typeX = x + OutlineMetrics.chip + 4
        let typeMax = metrics.foldEncoding || node.encoding == nil ? (metrics.foldDetails ? metrics.width - 8 : metrics.detailsX - 8) : metrics.encodingX - 8
        draw(node.type, x: typeX, y: 0, height: lineHeight, font: OutlineMetrics.typeFont, color: color, maxX: max(typeX + 40, typeMax))
        // the encoding, the size and its bar
        if !metrics.foldEncoding, let encoding = node.encoding {
            draw(encoding, x: metrics.encodingX, y: 0, height: lineHeight, font: OutlineMetrics.smallFont, color: .secondaryLabelColor, maxX: metrics.sizeX - 6)
        }
        if let size = node.size {
            let text = sizeText(size) as NSString
            let width = text.size(withAttributes: [.font: OutlineMetrics.sizeFont]).width
            draw(
                text as String, x: metrics.sizeX + OutlineMetrics.sizeWidth - width, y: 0, height: lineHeight, font: OutlineMetrics.sizeFont,
                color: .labelColor, maxX: metrics.barX)
            let track = NSRect(x: metrics.barX, y: lineHeight / 2 - 1.5, width: OutlineMetrics.barWidth, height: 3)
            (selectedLook ? NSColor.white.withAlphaComponent(0.25) : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
            let share = max(2, (OutlineMetrics.barWidth * CGFloat(node.share)).rounded())
            ink(color).setFill()
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: min(share, track.width), height: 3), xRadius: 1.5, yRadius: 1.5).fill()
        }
        // the details: on the line, or with the encoding on a second line under the type
        // the details in their column, wrapped, or with the encoding under the type
        let under = metrics.under(node)
        if !metrics.foldDetails, !node.details.isEmpty {
            drawWrapped(node.details, x: metrics.detailsX, y: (lineHeight - OutlineMetrics.smallLine) / 2, maxX: metrics.width - 8)
        }
        if !under.isEmpty {
            drawWrapped(under, x: metrics.underX(node), y: lineHeight - 4, maxX: metrics.width - 8)
        }
    }

    private func drawArrow(open: Bool, at rect: NSRect) {
        guard
            let image = StructurePalette.symbolImage(
                open ? "chevron.down" : "chevron.right", pointSize: 9, weight: .bold, color: ink(.secondaryLabelColor),
                key: look)
        else { return }
        let size = image.size
        image.draw(in: NSRect(x: rect.midX - size.width / 2, y: min(rect.height, 26) / 2 - size.height / 2, width: size.width, height: size.height).integral)
    }

    /// Text in the small font and the secondary color, wrapped at maxX, never cut off
    private func drawWrapped(_ text: String, x: CGFloat, y: CGFloat, maxX: CGFloat) {
        let width = max(40, maxX - x)
        let attributes: [NSAttributedString.Key: Any] = [.font: OutlineMetrics.smallFont, .foregroundColor: ink(.secondaryLabelColor)]
        (text as NSString).draw(
            with: NSRect(x: x, y: y, width: width, height: OutlineMetrics.wrappedHeight(text, width: width)),
            options: [.usesLineFragmentOrigin], attributes: attributes)
    }

    /// One line of text, vertically centered in its band and cut at maxX
    private func draw(_ text: String, x: CGFloat, y: CGFloat, height: CGFloat, font: NSFont, color: NSColor, maxX: CGFloat) {
        guard maxX > x + 4 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink(color), .paragraphStyle: style]
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        (text as NSString).draw(
            with: NSRect(x: x, y: y + (height - lineHeight) / 2, width: maxX - x, height: lineHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}
