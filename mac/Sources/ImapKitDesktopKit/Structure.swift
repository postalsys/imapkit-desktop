// Structure (docs/structure-view-plan.md): a message the way IMAP describes it to a client, for client developers.
// One editor with two modes that share the selection, the folding and the inspector: Outline, a row per part
// (StructureOutline.swift), and Wire, the BODYSTRUCTURE laid out with its hints (StructureWire.swift); Headers lists
// the header fields. The inspector under them (StructureInspector.swift) shows the selected part's FETCH names, a
// ready command and its content. The sidecar's messageStructure and messagePart give everything from ImapKit, so
// nothing differs from what a client reads, and no part of a message is ever rendered as HTML.
import AppKit

/// What the editor shows
enum StructureMode: Int {
    case outline, wire, headers
}

/// The colors of the table ([colors.structure]) as colors that follow the appearance
extension ThemeColor {
    var color: NSColor {
        let light = self.light
        let dark = self.dark
        return NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        }
    }
}

enum StructurePalette {
    /// The color of a media type: its chip, its size bar and its token in Wire
    static func color(_ major: String) -> NSColor {
        switch major.lowercased() {
        case "text": StructureColors.text.color
        case "image": StructureColors.image.color
        case "audio", "video": StructureColors.audioVideo.color
        case "application": StructureColors.application.color
        case "message": StructureColors.message.color
        default: StructureColors.multipart.color
        }
    }

    /// The symbol of a media type's chip
    static func symbol(_ major: String) -> String {
        switch major.lowercased() {
        case "text": "doc.plaintext"
        case "image": "photo"
        case "audio": "waveform"
        case "video": "film"
        case "message": "envelope"
        case "multipart": "rectangle.stack"
        default: "doc"
        }
    }

    /// The matching brackets of the selected part: the accent at the table's alpha
    static var bracket: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor.controlAccentColor.withAlphaComponent(dark ? StructureColors.bracket.dark : StructureColors.bracket.light)
        }
    }

    static let background = StructureColors.background.color
    static let problem = StructureColors.problem.color

    /// The gutter's icon of a part's problems: a warning wins over a note
    static func problemImage(_ problems: [PartProblem]) -> NSImage? {
        guard !problems.isEmpty else { return nil }
        let warning = problems.contains(where: \.warning)
        let image = NSImage(systemSymbolName: warning ? "exclamationmark.triangle.fill" : "info.circle", accessibilityDescription: warning ? Words.problemWarning : Words.problemInfo)
        return image?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold).applying(.init(paletteColors: [warning ? problem : .secondaryLabelColor])))
    }
}

/// The root view of the editor: Mod+1, Mod+2 and Mod+F while the editor has the keys
final class StructureRootView: LayoutView {
    var onKeyEquivalent: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self), onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The Structure of a message in the reading pane
@MainActor
final class StructureView: NSObject, NSSplitViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let view = StructureRootView()
    /// Outline | Wire | Headers
    let modeControl = NSSegmentedControl(labels: [Words.structureOutline, Words.structureWire, Words.structureHeaders], trackingMode: .selectOne,
                                         target: nil, action: nil)
    let hintsToggle = NSButton(checkboxWithTitle: Words.showHints, target: nil, action: nil)
    let problemsButton = NSButton(title: "", target: nil, action: nil)
    let expandAllButton = NSButton(title: Words.expandAll, target: nil, action: nil)
    let collapseAllButton = NSButton(title: Words.collapseAll, target: nil, action: nil)
    let filterButton = NSButton(title: "", target: nil, action: nil)
    let copyButton = NSButton(title: Words.copyBodystructure, target: nil, action: nil)
    let filterField = NSSearchField()
    private let filterBar = NSView()
    let outline: StructureOutline
    let wire: StructureWire
    let inspector: StructureInspector
    let headerTable = NSTableView()
    private let split = NSSplitView()
    private let editorArea = NSView()
    private var headersScroll = NSScrollView()

    /// the hints of Wire and the inspector's height are remembered while the app runs
    private static var hintsOn = true
    private static var inspectorHeight: CGFloat = 220
    private static var inspectorClosed = false

    private(set) var document: StructureDocument?
    private(set) var mode = StructureMode.outline
    /// the selected part, by its index in the flat list
    private(set) var selected: Int?
    /// the folded parts (multiparts and embedded messages) and the open envelopes, shared by both modes
    private(set) var folded = Set<Int>()
    private(set) var openEnvelopes = Set<Int>()
    private(set) var filter = ""
    /// what the editor asks the sidecar for: a part's content (section, decoded)
    var loadPart: ((String, Bool, @escaping (Result<[String: Any], Error>) -> Void) -> Void)?
    /// the selected part changed, for the links with the Message view
    var onSelect: ((StructureNode?) -> Void)?
    private var narrow = false

    var bodystructure: String { document?.bodystructure ?? "" }

    override init() {
        outline = StructureOutline()
        wire = StructureWire()
        inspector = StructureInspector()
        super.init()
        outline.owner = self
        wire.owner = self
        inspector.owner = self
        build()
    }

    private func build() {
        modeControl.selectedSegment = 0
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityName("Structure view")
        modeControl.setToolTip("A row per part (\u{2318}1)", forSegment: 0)
        modeControl.setToolTip("The BODYSTRUCTURE as a client parses it (\u{2318}2)", forSegment: 1)
        modeControl.setToolTip("The header fields in their order", forSegment: 2)

        hintsToggle.controlSize = .small
        hintsToggle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hintsToggle.state = Self.hintsOn ? .on : .off
        hintsToggle.toolTip = "The names of the positional fields, never copied"
        hintsToggle.onClick { [weak self] in
            guard let self else { return }
            Self.hintsOn = self.hintsToggle.state == .on
            self.wire.reload()
        }

        problemsButton.isBordered = false
        problemsButton.controlSize = .small
        problemsButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        problemsButton.imagePosition = .imageLeading
        problemsButton.contentTintColor = StructurePalette.problem
        problemsButton.toolTip = "Select the next part with a problem"
        problemsButton.onClick { [weak self] in self?.selectNextProblem() }

        for (button, symbol, tip) in [(expandAllButton, "rectangle.expand.vertical", Words.expandAll), (collapseAllButton, "rectangle.compress.vertical", Words.collapseAll),
                                      (filterButton, "line.3.horizontal.decrease.circle", Words.structureFilter + " (\u{2318}F)"),
                                      (copyButton, "doc.on.doc", "\(Words.copyBodystructure), as a FETCH sends it")] {
            button.bezelStyle = .texturedRounded
            button.showsBorderOnlyWhileMouseInside = true
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            button.imagePosition = .noImage
            button.toolTip = tip
            button.setAccessibilityName(button.title.isEmpty ? tip : button.title)
        }
        filterButton.imagePosition = .imageOnly
        filterButton.setButtonType(.pushOnPushOff)
        expandAllButton.onClick { [weak self] in self?.setAllFolded(false) }
        collapseAllButton.onClick { [weak self] in self?.setAllFolded(true) }
        filterButton.onClick { [weak self] in self?.showFilter(self?.filterBar.isHidden ?? false) }
        copyButton.onClick { [weak self] in copyToClipboard(self?.bodystructure ?? "") }

        let leading = NSStackView(views: [modeControl, problemsButton])
        leading.spacing = 10
        let trailing = NSStackView(views: [hintsToggle, expandAllButton, collapseAllButton, filterButton, copyButton])
        trailing.spacing = 2
        trailing.setCustomSpacing(10, after: hintsToggle)
        let bar = NSView()
        for item in [leading, trailing] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(item)
        }
        // the trailing buttons give way before the modes: a narrow pane shows them as icons (fitBar)
        let gap = trailing.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: 8)
        gap.priority = NSLayoutConstraint.Priority(490)
        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            leading.topAnchor.constraint(equalTo: bar.topAnchor, constant: 7),
            leading.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -7),
            trailing.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            trailing.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            gap,
        ])

        filterField.placeholderString = Words.structureFilter
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        filterField.sendsSearchStringImmediately = true
        filterField.delegate = self
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.setAccessibilityName(Words.structureFilter)
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterBar.addSubview(filterField)
        NSLayoutConstraint.activate([
            filterField.leadingAnchor.constraint(equalTo: filterBar.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: filterBar.trailingAnchor, constant: -10),
            filterField.topAnchor.constraint(equalTo: filterBar.topAnchor),
            filterField.bottomAnchor.constraint(equalTo: filterBar.bottomAnchor, constant: -6),
        ])
        filterBar.isHidden = true

        headerTable.addTableColumn(column("name", "Name", width: 160))
        headerTable.addTableColumn(column("value", "Value", width: 360))
        headerTable.dataSource = self
        headerTable.delegate = self
        headerTable.usesAutomaticRowHeights = true
        headerTable.style = .inset
        headerTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        headerTable.setAccessibilityName("Headers")
        headersScroll.documentView = headerTable
        headersScroll.hasVerticalScroller = true
        headersScroll.autohidesScrollers = true
        headersScroll.drawsBackground = false

        for item in [outline.scroll, wire.scroll, headersScroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            editorArea.addSubview(item)
            NSLayoutConstraint.activate([
                item.topAnchor.constraint(equalTo: editorArea.topAnchor),
                item.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor),
                item.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
                item.bottomAnchor.constraint(equalTo: editorArea.bottomAnchor),
            ])
        }
        split.isVertical = false
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(editorArea)
        split.addArrangedSubview(inspector.view)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 1)

        let barLine = SeparatorLine()
        let stack = NSStackView(views: [bar, filterBar, barLine, split])
        stack.orientation = .vertical
        stack.spacing = 0
        for item in [bar, filterBar, barLine, split] as [NSView] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        split.setContentHuggingPriority(.defaultLow, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        view.onLayout = { [weak self] _ in self?.fitBar() }
        view.onKeyEquivalent = { [weak self] event in self?.keyEquivalent(event) ?? false }
        updateMode()
    }

    private func column(_ id: String, _ title: String, width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        column.minWidth = 44
        return column
    }

    // MARK: - Data

    /// Shows the sidecar's messageStructure of a message, nil for none: the top part selected, every part unfolded
    /// and the envelopes folded
    func show(_ structure: [String: Any]?) {
        document = structure.map(StructureDocument.init)
        folded = []
        openEnvelopes = []
        selected = document?.nodes.isEmpty == false ? 0 : nil
        let summary = document?.problemSummary ?? ""
        problemsButton.title = summary
        problemsButton.isHidden = summary.isEmpty
        problemsButton.image = document.flatMap { StructurePalette.problemImage($0.nodes.flatMap(\.problems)) }
        problemsButton.setAccessibilityName(summary.isEmpty ? nil : "\(Words.structureProblemsTitle): \(summary)")
        copyButton.isEnabled = !bodystructure.isEmpty
        headerTable.reloadData()
        reload()
        inspector.show(selectedNode, loadNow: !inspector.view.isHidden)
    }

    var selectedNode: StructureNode? { selected.flatMap { document?.nodes[$0] } }

    /// Lays out both modes again after the folding, the filter or the hints changed
    private func reload() {
        outline.reload()
        wire.reload()
    }

    /// Selects a part in both modes, from either; nil clears the selection
    func select(_ index: Int?, from source: AnyObject? = nil) {
        guard index != selected else { return }
        selected = index
        // a part in a folded part opens its way
        if let index, let document {
            let closed = document.ancestors(of: index).filter { folded.contains($0) }
            if !closed.isEmpty {
                folded.subtract(closed)
                reload()
            }
        }
        if source !== outline { outline.syncSelection() }
        wire.syncSelection(moveCaret: source !== wire)
        inspector.show(selectedNode, loadNow: !inspector.view.isHidden)
        onSelect?(selectedNode)
    }

    /// Selects the part of an attachment of the Message view (its file name and type) and shows Structure
    func selectAttachment(filename: String, type: String) {
        guard let index = document?.node(forAttachment: filename, type: type) else { return }
        select(index)
    }

    func toggleFold(_ index: Int) {
        setFolded(index, !folded.contains(index))
    }

    func setFolded(_ index: Int, _ fold: Bool) {
        guard document?.nodes[index].canFold == true, folded.contains(index) != fold else { return }
        if fold { folded.insert(index) } else { folded.remove(index) }
        reload()
    }

    func toggleEnvelope(_ index: Int) {
        if openEnvelopes.contains(index) { openEnvelopes.remove(index) } else { openEnvelopes.insert(index) }
        outline.reload()
    }

    func setAllFolded(_ fold: Bool) {
        guard let document else { return }
        // Collapse all keeps the top open, so the message's parts still show
        folded = fold ? Set(document.nodes.filter { $0.canFold && $0.index != 0 }.map(\.index)) : []
        if !fold { openEnvelopes = Set(document.nodes.filter { $0.envelope != nil }.map(\.index)) } else { openEnvelopes = [] }
        // a selected part that folds away gives the selection to the outermost folded part it is in
        if let selected, let hiding = document.ancestors(of: selected).last(where: folded.contains) { self.selected = hiding }
        reload()
        inspector.show(selectedNode, loadNow: !inspector.view.isHidden)
    }

    /// The parts in the order the keys go through them: the parts in no folded part (in Outline, those the filter
    /// leaves)
    var visibleParts: [Int] {
        guard let document else { return [] }
        return document.rows(folded: folded, openEnvelopes: [], filter: mode == .outline ? filter : "").compactMap {
            if case .part(let index) = $0 { index } else { nil }
        }
    }

    /// Up and Down: the part before or after the selected one
    func step(_ delta: Int) {
        let parts = visibleParts
        guard !parts.isEmpty else { return }
        let index = selected.flatMap { parts.firstIndex(of: $0) }.map { max(0, min(parts.count - 1, $0 + delta)) } ?? 0
        select(parts[index])
    }

    /// Left folds the selected part, or goes to the part it is in; Right unfolds it, or goes to its first part
    func foldKey(open: Bool) {
        guard let document, let selected else { return }
        let node = document.nodes[selected]
        if open {
            if folded.contains(selected) { setFolded(selected, false) } else if let first = node.children.first { select(first) }
        } else {
            if node.canFold, !folded.contains(selected) { setFolded(selected, true) } else if let parent = node.parent { select(parent) }
        }
    }

    private func selectNextProblem() {
        guard let document else { return }
        let withProblems = document.nodes.filter { !$0.problems.isEmpty }.map(\.index)
        guard !withProblems.isEmpty else { return }
        select(withProblems.first { $0 > (selected ?? -1) } ?? withProblems[0])
        openInspector()
    }

    /// Mod+C: the selected part's slice of the BODYSTRUCTURE
    func copySelectedPart() {
        guard let wire = selectedNode?.wire else { return NSSound.beep() }
        copyToClipboard(wire)
    }

    // MARK: - Modes

    @objc private func modeChanged() {
        setMode(StructureMode(rawValue: modeControl.selectedSegment) ?? .outline)
    }

    func setMode(_ mode: StructureMode) {
        self.mode = mode
        modeControl.selectedSegment = mode.rawValue
        updateMode()
        if mode != .headers { outline.reload() }
        let target: NSView = switch mode {
        case .outline: outline.table
        case .wire: wire.textView
        case .headers: headerTable
        }
        if view.window?.firstResponder is NSView, (view.window?.firstResponder as? NSView)?.isDescendant(of: view) == true {
            view.window?.makeFirstResponder(target)
        }
    }

    private func updateMode() {
        outline.scroll.isHidden = mode != .outline
        wire.scroll.isHidden = mode != .wire
        headersScroll.isHidden = mode != .headers
        hintsToggle.isHidden = mode != .wire
        for button in [expandAllButton, collapseAllButton, filterButton] { button.isHidden = mode == .headers }
        filterBar.isHidden = mode != .outline || (filter.isEmpty && !filterShown)
        // a closed inspector leaves the split, so the editor takes the whole height
        let shown = mode != .headers && !Self.inspectorClosed
        if shown, inspector.view.superview !== split {
            split.addArrangedSubview(inspector.view)
            split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 1)
        } else if !shown, inspector.view.superview === split {
            split.removeArrangedSubview(inspector.view)
            inspector.view.removeFromSuperview()
        }
        inspector.view.isHidden = !shown
        split.adjustSubviews()
        placeInspector()
    }

    private var filterShown = false

    /// Mod+F: the filter under the bar, in Outline
    func showFilter(_ show: Bool) {
        filterShown = show
        filterButton.state = show ? .on : .off
        if show, mode != .outline { setMode(.outline) }
        updateMode()
        if show {
            view.window?.makeFirstResponder(filterField)
        } else {
            filterField.stringValue = ""
            filterChanged()
            view.window?.makeFirstResponder(outline.table)
        }
    }

    @objc private func filterChanged() {
        filter = filterField.stringValue
        outline.reload()
    }

    /// Escape in the filter closes it, Down goes to the parts
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            showFilter(false)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) || commandSelector == #selector(NSResponder.insertNewline(_:)) {
            view.window?.makeFirstResponder(outline.table)
            return true
        }
        return false
    }

    /// Whether the editor has the keys, or the filter field is being typed in
    var hasKeys: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: view)
    }

    var filterActive: Bool {
        (view.window?.firstResponder as? NSText)?.delegate === filterField
    }

    private func keyEquivalent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard modifiers == [.command] else { return false }
        switch event.charactersIgnoringModifiers {
        case "1": setMode(.outline)
        case "2": setMode(.wire)
        case "f": showFilter(true)
        default: return false
        }
        return true
    }

    /// The secondary buttons as icons in a narrow pane, with their names as tips
    private func fitBar() {
        let isNarrow = view.bounds.width < 600
        guard isNarrow != narrow else { return }
        narrow = isNarrow
        for button in [expandAllButton, collapseAllButton, copyButton] { button.imagePosition = isNarrow ? .imageOnly : .noImage }
    }

    // MARK: - Inspector

    /// Return: the inspector shows the selected part
    func openInspector() {
        guard mode != .headers else { return }
        Self.inspectorClosed = false
        updateMode()
        inspector.show(selectedNode, loadNow: true)
    }

    func closeInspector() {
        Self.inspectorClosed = true
        updateMode()
        view.window?.makeFirstResponder(mode == .wire ? wire.textView : outline.table)
    }

    /// The inspector at its remembered height, the editor at least 120 points
    private func placeInspector() {
        guard !inspector.view.isHidden, split.bounds.height > 0 else { return }
        let height = min(Self.inspectorHeight, max(120, split.bounds.height - 120))
        split.setPosition(split.bounds.height - height - split.dividerThickness, ofDividerAt: 0)
    }

    private var placing = false

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // a drag of the divider is remembered, a resize of the pane keeps the inspector's height
        guard !inspector.view.isHidden, split.bounds.height > 0 else { return }
        if NSApp.currentEvent?.type == .leftMouseDragged {
            Self.inspectorHeight = inspector.view.frame.height
        } else if !placing, abs(inspector.view.frame.height - min(Self.inspectorHeight, max(120, split.bounds.height - 120))) > 1 {
            placing = true
            placeInspector()
            placing = false
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, 80)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, splitView.bounds.height - 100)
    }

    // MARK: - Headers

    func numberOfRows(in tableView: NSTableView) -> Int { document?.headers.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let field = document?.headers[row] else { return nil }
        let name = tableColumn?.identifier.rawValue == "name"
        let cell = NSTextField(labelWithString: name ? field.name : field.value)
        cell.isSelectable = true
        cell.textColor = name ? .secondaryLabelColor : .labelColor
        cell.lineBreakMode = .byCharWrapping
        cell.maximumNumberOfLines = 0
        return cell
    }
}
