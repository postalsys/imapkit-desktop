// The main window: the sidebar (the server's state with Start or Stop, then the sections in their groups) and the
// selected section (docs/design.md).
import AppKit

@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private unowned let app: AppController
    private let split = MainSplitController()
    let sidebar: SidebarViewController
    private let content = SectionContainerController()

    init(app: AppController) {
        self.app = app
        sidebar = SidebarViewController(app: app)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = Words.appName
        window.minSize = NSSize(width: 720, height: 500)
        window.setFrameAutosaveName("MainWindow")
        window.toolbarStyle = .unified
        // Tab goes through the sidebar and the section in the order they show, also after a section is rebuilt
        window.autorecalculatesKeyViewLoop = true
        window.titlebarSeparatorStyle = .automatic
        super.init(window: window)
        window.delegate = self

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        // the sidebar is 220 points whatever the section does (the list hidden in focus mode gives its width to the
        // reading pane, not to the sidebar)
        sidebarItem.minimumThickness = 220
        sidebarItem.maximumThickness = 220
        sidebarItem.canCollapse = true
        // the window's width folds the sidebar below 920 points (MainSplitController), not AppKit's own threshold
        sidebarItem.canCollapseFromWindowResize = false
        // the sidebar keeps its width, the section takes what the window gains or loses
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        split.addSplitViewItem(sidebarItem)
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.titlebarSeparatorStyle = .line
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "MainSplit"

        window.contentViewController = split
        // a toolbar of its own, so the title sits in the section's half and the sidebar reaches the top
        let toolbar = NSToolbar(identifier: "Main")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        window.toolbar = toolbar
        // the split view controller sized the window to fit its minimum; the first start opens it at 1280 x 800 where
        // that is at most 85% of the screen, else at 1040 x 700
        if !window.setFrameUsingName("MainWindow") {
            window.setContentSize(Self.firstSize(window.screen ?? NSScreen.main))
            window.center()
        }
        split.splitView.setPosition(220, ofDividerAt: 0)
        sidebar.onSelect = { [weak self] section in self?.show(section) }
        // F6 moves between the sidebar and the section, as on Windows and Linux
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 97, event.window === self.window,
                event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad]).isEmpty
            else { return event }
            self.toggleFocus()
            return nil
        }
        select(.overview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var keyMonitor: Any?

    /// Focus to the sidebar's list, or from there to the first control of the section (only the section while the
    /// sidebar is hidden)
    func toggleFocus() {
        guard let window else { return }
        // a hidden sidebar is skipped: F6 stays in the section
        if !sidebarShown || sidebar.view.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(content.firstKeyView)
        } else if let responder = window.firstResponder as? NSView, responder.isDescendant(of: sidebar.view) {
            window.makeFirstResponder(content.firstKeyView)
        } else {
            window.makeFirstResponder(sidebar.list)
        }
    }

    /// The size of a first start: 1280 x 800 where it takes at most 85% of the screen's visible area
    static func firstSize(_ screen: NSScreen?) -> NSSize {
        let visible = screen?.visibleFrame.size ?? .zero
        return visible.width * 0.85 >= 1280 && visible.height * 0.85 >= 800 ? NSSize(width: 1280, height: 800) : NSSize(width: 1040, height: 700)
    }

    // MARK: toolbar

    /// the sidebar button over the sidebar, as in Mail and Finder, and the separator that follows the sidebar's edge
    private static let fixedItems: [NSToolbarItem.Identifier] = [.toggleSidebar, .sidebarTrackingSeparator]

    /// the section's items in the toolbar: next to the title, or after a flexible space at its trailing end
    private var sectionItems: [NSToolbarItem] = []

    private func showToolbarItems(_ items: [NSToolbarItem]) {
        guard let toolbar = window?.toolbar else { return }
        let fixed = Self.fixedItems.count
        while toolbar.items.count > fixed { toolbar.removeItem(at: fixed) }
        sectionItems = items
        guard !items.isEmpty else { return }
        let identifiers = [NSToolbarItem.Identifier.flexibleSpace] + items.map(\.itemIdentifier)
        for (index, identifier) in identifiers.enumerated() {
            toolbar.insertItem(withItemIdentifier: identifier, at: fixed + index)
        }
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool)
        -> NSToolbarItem?
    {
        sectionItems.first { $0.itemIdentifier == itemIdentifier }
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.fixedItems }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.fixedItems + [.flexibleSpace] + sectionItems.map(\.itemIdentifier)
    }

    /// Whether the sidebar shows (it collapses when the window gets narrow, and with the toolbar's sidebar button)
    var sidebarShown: Bool { !(split.splitViewItems.first?.isCollapsed ?? false) }

    /// Shows a section and selects it in the sidebar
    public func select(_ section: Section) {
        sidebar.select(section)
        show(section)
    }

    public var selectedSection: Section { content.section }

    /// Draws the section's content again with the app's state (the overview came)
    func refreshSection() { content.refresh() }

    /// The section that fills the content area while it shows (Connections, Messages, Client)
    var fullSection: FullSectionView? { content.fullSection }

    private func show(_ section: Section) {
        guard let info = sections.first(where: { $0.id == section }) else { return }
        content.show(info, app: app)
        content.refresh()
        showToolbarItems(content.fullSection?.toolbarItems ?? [])
        window?.title = info.title
        window?.subtitle = ""
    }
}

/// The sidebar: the server's state and the sections
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private unowned let app: AppController
    private let outline = NSOutlineView()
    var list: NSView { outline }
    let status = ServerStatusView()
    var onSelect: ((Section) -> Void)?
    private var selecting = false

    // the rows: each group, then its sections
    private let groups: [(Group, [SectionInfo])] = Group.allCases.map { group in (group, sections.filter { $0.group == group }) }

    init(app: AppController) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("section"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityName("Sections")

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        // a scroller only while the list overflows, as Mac apps do whatever the scroll bar setting
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = true

        status.onAction = { [weak self] in
            guard let self else { return }
            self.app.run(self.app.state.server == .running ? .stopServer : .startServer)
        }

        let stack = NSStackView(views: [status, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        status.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 10),
            // the button's right edge lines up with the selection of the rows under it
            status.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -10),
            scroll.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
        view = stack
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        app.state.observe { [weak self] in self?.refresh() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // the status sits under the title bar, where the sidebar's material starts
        if let window = view.window, let stack = view as? NSStackView {
            let top = window.frame.height - window.contentLayoutRect.maxY
            if stack.edgeInsets.top != top + 4 { stack.edgeInsets.top = top + 4 }
        }
    }

    private func refresh() {
        status.update(app.state)
        // the counts of the sections that show one, only when a count changed
        for info in sections where info.badge != nil && badges[info.id] != badgeText(info) {
            let row = outline.row(forItem: info.id as AnyObject)
            if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
        }
    }

    func select(_ section: Section) {
        let row = outline.row(forItem: section as AnyObject)
        guard row >= 0, outline.selectedRow != row else { return }
        selecting = true
        outline.selectRowIndexes([row], byExtendingSelection: false)
        selecting = false
    }

    // MARK: outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return groups.count }
        if let group = item as? Group { return groups.first { $0.0 == group }?.1.count ?? 0 }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return groups[index].0 }
        let group = item as! Group
        return groups.first { $0.0 == group }!.1[index].id
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Group }
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is Group }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Section }
    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { false }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? Group {
            let cell = NSTableCellView()
            let label = NSTextField(labelWithString: groupTitles[group] ?? "")
            cell.textField = label
            cell.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
        guard let section = item as? Section, let info = sections.first(where: { $0.id == section }) else { return nil }
        let cell = NSTableCellView()
        let image = NSImageView(image: Icons.image(info.icon))
        image.contentTintColor = .controlAccentColor
        let label = NSTextField(labelWithString: info.title)
        label.lineBreakMode = .byTruncatingTail
        badges[section] = badgeText(info)
        let badge = NSTextField(labelWithString: badgeText(info))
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
        cell.setAccessibilityName(badge.stringValue.isEmpty ? info.title : "\(info.title), \(badge.stringValue)")
        return cell
    }

    /// The count a section shows after its title (its badge in the table), nothing for zero
    private func badgeText(_ info: SectionInfo) -> String {
        let count = info.badge.map(app.state.count) ?? 0
        return count > 0 ? "\(count)" : ""
    }

    /// the counts the rows show, to redraw a row only when its count changed
    private var badges: [Section: String] = [:]

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, let section = outline.item(atRow: outline.selectedRow) as? Section else { return }
        onSelect?(section)
    }
}

/// The split of the window. The sidebar folds away below a window of about 920 points and comes back above it, as in
/// Mail; one the user hid (the toolbar's button, View > Hide Sidebar) stays hidden, one the user showed in a narrow
/// window stays until the window narrows again
@MainActor
final class MainSplitController: NSSplitViewController {
    /// the window's width under which the sidebar folds away, with 16 points between folding and coming back
    static let foldBelow: CGFloat = 912
    static let showFrom: CGFloat = 928
    private var hiddenByUser = false
    private var foldedByWidth = false
    private var lastWidth: CGFloat = 0

    override func toggleSidebar(_ sender: Any?) {
        let item = splitViewItems.first
        hiddenByUser = !(item?.isCollapsed ?? true)
        foldedByWidth = false
        super.toggleSidebar(sender)
    }

    /// View > Show Sidebar says what it does: Hide Sidebar while the sidebar shows
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)), let menuItem = item as? NSMenuItem {
            menuItem.title = splitViewItems.first?.isCollapsed ?? true ? "Show Sidebar" : "Hide Sidebar"
        }
        return super.validateUserInterfaceItem(item)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard let item = splitViewItems.first, let width = view.window?.frame.width, width != lastWidth else { return }
        let narrowing = width < lastWidth
        lastWidth = width
        if narrowing, width < Self.foldBelow, !item.isCollapsed {
            foldedByWidth = true
            item.animator().isCollapsed = true
        } else if !narrowing, width >= Self.showFrom, item.isCollapsed, foldedByWidth, !hiddenByUser {
            foldedByWidth = false
            item.animator().isCollapsed = false
        }
    }
}

/// The server's state at the top of the sidebar: a dot, Running or Stopped, and Start or Stop
@MainActor
final class ServerStatusView: NSView {
    private let dot = DotView()
    private let label = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    let button = NSButton(title: Words.start, target: nil, action: nil)
    var onAction: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        button.bezelStyle = .push
        button.controlSize = .small
        button.target = self
        button.action = #selector(act)
        for view in [dot, label, detail, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dot.widthAnchor.constraint(equalToConstant: 9),
            dot.heightAnchor.constraint(equalToConstant: 9),
            dot.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            detail.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            detail.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 1),
            detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: detail.trailingAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func act() { onAction?() }

    func update(_ state: AppState) {
        label.stringValue = state.server.label
        let color: NSColor
        switch state.server {
        case .running: color = .systemGreen
        case .starting: color = .systemYellow
        case .failed: color = .systemRed
        case .stopped: color = .tertiaryLabelColor
        }
        dot.color = color
        // the sidecar's line: where IMAP listens, why the start failed, or that it does not listen
        detail.stringValue = state.detail
        button.title = state.server == .running ? Words.stop : Words.start
        // Start is what the user came for while the server does not run: the prominent, accent-filled button
        button.tintProminence = state.server == .running ? .automatic : .primary
        button.isEnabled = state.server != .starting
        // read as "Server, Running, IMAP 127.0.0.1:1143"; the button says what it does
        setAccessibilityName(["Server", label.stringValue, detail.stringValue].filter { !$0.isEmpty }.joined(separator: ", "))
        button.setAccessibilityName(state.server == .running ? "Stop the server" : "Start the server")
    }
}

/// A round dot in a color that follows the appearance
@MainActor
final class DotView: NSView {
    var color: NSColor = .tertiaryLabelColor {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = bounds.width / 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// The selected section: the restart bar while the settings changed, the line that says what it is for, and its
/// content. Its title is the window's title, in the toolbar, as System Settings shows its panes
@MainActor
final class SectionContainerController: NSViewController {
    private(set) var section: Section = .overview
    private let scroll = NSScrollView()
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let body = NSStackView()
    /// where the forms start: moved to the title's x when the sidebar is hidden (alignWithTitle)
    private var stackLeading: NSLayoutConstraint!
    private var restartBar: RestartBar?
    /// the title's description and the forms of a settings section
    private let contentStack = NSStackView()
    /// the restart bar: on a settings section under the title's description, above the forms and as wide (the title
    /// is the window's, in the toolbar, so the bar does not come between the two); at the top of the sections that
    /// fill the area (Accounts, Connections, Messages, Client), which start under it (fullTopToSafeArea, fullTopToBar)
    private var barOverForms: [NSLayoutConstraint] = []
    private var barOverArea: [NSLayoutConstraint] = []
    private var content: SectionContent?
    private var fullView: FullSectionView?
    var fullSection: FullSectionView? { fullView }
    private weak var app: AppController?

    override func loadView() {
        subtitle.textColor = .secondaryLabelColor
        subtitle.font = .systemFont(ofSize: NSFont.systemFontSize)
        body.orientation = .vertical
        body.alignment = .leading

        let stack = contentStack
        stack.setViews([subtitle, body], in: .top)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 28, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.addSubview(stack)
        stackLeading = stack.leadingAnchor.constraint(equalTo: document.leadingAnchor)
        // below a window resize, so the offset never makes the section wider than the window gives it
        stackLeading.priority = NSLayoutConstraint.Priority(490)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stackLeading,
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            body.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 20),
            // the forms read best up to about 720 points wide, at the leading edge as in System Settings; a wider
            // window leaves room after them (the trailing edge only limits them, it does not hold the window)
            body.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -28),
            body.widthAnchor.constraint(lessThanOrEqualToConstant: 720),
            {
                // below the priority of a window resize (510), so it never holds the window's width
                let fill = body.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -28)
                fill.priority = .defaultLow
                return fill
            }(),
        ])
        let container = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // the scroll view reaches under the toolbar, so the line under the title can sit close to it (updateInsets)
        scroll.automaticallyAdjustsContentInsets = false
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
    }

    func show(_ info: SectionInfo, app: AppController) {
        if self.app == nil {
            self.app = app
            let bar = RestartBar(app: app)
            bar.isHidden = !(app.state.changed)
            bar.translatesAutoresizingMaskIntoConstraints = false
            restartBar = bar
            app.state.observe { [weak self] in self?.refresh() }
        }
        section = info.id
        let fills = [.accounts, .connections, .messages, .client].contains(info.id)
        placeRestartBar(floating: fills)
        fullView?.stop()
        fullView?.view.removeFromSuperview()
        fullView = nil
        fullTopToSafeArea = nil
        fullTopToBar = nil
        // Accounts, Connections, Messages and Client fill the section, without the line under the title
        let full: FullSectionView? =
            switch info.id {
            case .accounts: AccountsView(app: app)
            case .connections: ConnectionsView(app: app)
            case .messages: MessagesView(app: app)
            case .client: ClientView(app: app)
            default: nil
            }
        if let full {
            fullView = full
            content = nil
            scroll.isHidden = true
            full.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(full.view)
            // under the restart bar while it shows, never under it: the bar takes its own place (placeFullView)
            fullTopToSafeArea = full.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
            fullTopToBar = restartBar.map { full.view.topAnchor.constraint(equalTo: $0.bottomAnchor, constant: 8) }
            placeFullView()
            NSLayoutConstraint.activate([
                full.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                full.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                full.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            return
        }
        scroll.isHidden = false
        subtitle.stringValue = info.subtitle
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let content = SectionContent(section: info.id, app: app)
        self.content = content
        body.addArrangedSubview(content.view)
        content.view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        updateInsets()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// The restart bar at the top of a section that fills the area, or under the description of a settings section
    private func placeRestartBar(floating: Bool) {
        guard let bar = restartBar else { return }
        NSLayoutConstraint.deactivate(barOverForms + barOverArea)
        if bar.superview === contentStack { contentStack.removeArrangedSubview(bar) }
        bar.removeFromSuperview()
        if floating {
            view.addSubview(bar)
            barOverArea = [
                bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
                bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
                bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            ]
            NSLayoutConstraint.activate(barOverArea)
        } else {
            contentStack.insertArrangedSubview(bar, at: 1)
            barOverForms = [bar.leadingAnchor.constraint(equalTo: body.leadingAnchor), bar.trailingAnchor.constraint(equalTo: body.trailingAnchor)]
            NSLayoutConstraint.activate(barOverForms)
        }
    }

    /// The first control of the section that takes the keyboard, for F6
    var firstKeyView: NSView? {
        let root = fullView?.view ?? scroll.documentView
        func first(_ view: NSView) -> NSView? {
            if view.canBecomeKeyView, !view.isHiddenOrHasHiddenAncestor { return view }
            for sub in view.subviews { if let found = first(sub) { return found } }
            return nil
        }
        return root.flatMap(first)
    }

    func refresh() {
        content?.refresh()
        restartBar?.isHidden = !(app?.state.changed ?? false)
        placeFullView()
        updateInsets()
    }

    /// the top of a section that fills the area: under the toolbar, or under the restart bar while it shows
    private var fullTopToSafeArea: NSLayoutConstraint?
    private var fullTopToBar: NSLayoutConstraint?

    private func placeFullView() {
        let underBar = fullTopToBar != nil && !(restartBar?.isHidden ?? true)
        fullTopToSafeArea?.isActive = !underBar
        fullTopToBar?.isActive = underBar
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateInsets()
        alignWithTitle()
    }

    /// The forms start at the title's x: with the sidebar hidden the title moves right of the window's buttons and
    /// the sidebar button, and the line under it and the forms move with it
    private func alignWithTitle() {
        guard let window = view.window else { return }
        // only while the sidebar is collapsed: shown, the title sits over the forms already, and an offset left from
        // the hidden state would make the section too wide for the sidebar to come back
        let collapsed = (window.contentViewController as? NSSplitViewController)?.splitViewItems.first?.isCollapsed ?? false
        var offset: CGFloat = 0
        if collapsed, let titlebar = window.standardWindowButton(.closeButton)?.superview, let title = Self.label(window.title, in: titlebar) {
            // the stack's own inset (20) puts the line under the title at the stack's leading edge plus 20
            offset = max(0, (view.convert(title.bounds, from: title).minX - 20).rounded())
        }
        if stackLeading.constant != offset { stackLeading.constant = offset }
    }

    private static func label(_ text: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.stringValue == text, !field.isHidden { return field }
        for sub in view.subviews {
            if let found = label(text, in: sub) { return found }
        }
        return nil
    }

    /// The line under the title starts about 8 points under the title in the toolbar, as System Settings has it (the
    /// restart bar of a settings section is in the content, under the description)
    private func updateInsets() {
        let toolbar = view.safeAreaInsets.top
        let top = max(0, toolbar - 14)
        guard scroll.contentInsets.top != top else { return }
        scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
        scroll.scrollerInsets = NSEdgeInsets(top: toolbar, left: 0, bottom: 0, right: 0)
    }
}

/// A view whose origin is at the top, for scrolled content
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
