// The layout of Messages (docs/design.md, Messages): where the folders, the list and the reading pane go for the
// section's width C, the Reading pane preference (right, bottom or off), Show folders and focus mode.
//
// - C of 1000 and up: three panes, folders 200 (160 to 280), list 320 (260 to 480), the reading pane the rest (420 at
//   least)
// - C from 700 to 999: the folders fold into a picker over the list; list 300, the reading pane the rest
// - C under 700: one pane at a time, the list, or the reading pane with a way back
//
// The tiers change 8 points past their bounds either way (16 points of hysteresis). The dividers are remembered. The
// numbers are the table's (MessagesLayoutMetrics, [messages_layout] in shell/ui.toml).
import AppKit

private typealias M = MessagesLayoutMetrics

/// How wide the section is, and what that leaves room for
enum MessagesTier: Equatable {
    case wide, middle, narrow

    /// The tier for a width, staying in `current` within 8 points of a bound
    static func of(width: CGFloat, current: MessagesTier?) -> MessagesTier {
        // half the hysteresis on either side of a bound, from the tier the section is in
        let half = M.hysteresis / 2
        func tier(_ wide: CGFloat, _ middle: CGFloat) -> MessagesTier {
            width >= M.wideFrom + wide ? .wide : width >= M.middleFrom + middle ? .middle : .narrow
        }
        switch current {
        case nil: return tier(0, 0)
        case .wide: return tier(-half, -half)
        case .middle: return tier(half, -half)
        case .narrow: return tier(half, half)
        }
    }
}

/// The Reading pane preference
enum ReadingPane: String {
    case right, bottom, off
}

/// A view that says when it was laid out, for the layout to follow its width
class LayoutView: NSView {
    var onLayout: ((NSView) -> Void)?

    override func layout() {
        super.layout()
        onLayout?(self)
    }
}

@MainActor
final class MessagesLayout: NSObject, NSSplitViewDelegate {
    let view = LayoutView()
    private let folderPane: NSView
    private let listPane: NSView
    private let readerPane: NSView
    private let outer = NSSplitView()
    private var middleWidth: NSLayoutConstraint!
    /// the folders beside the list keep at least their minimum width
    private var foldersMinWidth: NSLayoutConstraint!
    /// the reading pane under the list keeps at least 240 points
    private var bottomHeight: NSLayoutConstraint!
    private let inner = NSSplitView()

    private(set) var tier: MessagesTier?
    private(set) var readingPane = ReadingPane.right
    private(set) var showFolders = true
    /// the reading pane over the whole section
    private(set) var focus = false
    /// in the narrow tier: the reading pane shows instead of the list
    private(set) var narrowReader = false
    /// tells the section what changed, for its bars (the picker, the way back, the focus line)
    var onChange: (() -> Void)?
    /// the arrangement last made, so a layout pass that changes nothing does not arrange again
    private var arranged: String?
    private var placing = false

    init(folders: NSView, list: NSView, reader: NSView) {
        folderPane = folders
        listPane = list
        readerPane = reader
        super.init()
        for split in [outer, inner] {
            split.dividerStyle = .thin
            split.delegate = self
        }
        outer.isVertical = true
        outer.addArrangedSubview(inner)
        outer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: view.topAnchor),
            outer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            outer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        view.onLayout = { [weak self] view in self?.follow(width: view.bounds.width) }
        // the list never goes below its 260 points (a remembered or animated divider included); in the middle tier it
        // is 300, held above the split's own resizing and below a window resize
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: M.listMin).isActive = true
        middleWidth = list.widthAnchor.constraint(equalToConstant: M.middleListWidth)
        middleWidth.priority = NSLayoutConstraint.Priority(496)
        bottomHeight = reader.heightAnchor.constraint(greaterThanOrEqualToConstant: M.bottomReaderMin)
        bottomHeight.priority = NSLayoutConstraint.Priority(496)
        // the folders beside the list never go below their 160 points, whatever the window or a divider does
        foldersMinWidth = folderPane.widthAnchor.constraint(greaterThanOrEqualToConstant: M.foldersMin)
    }

    /// The folders show in the section (not in the picker)
    var foldersInPane: Bool { tier == .wide && showFolders && !focus }

    /// The list shows: everywhere but focus mode and the reading pane of the narrow tier
    var listShown: Bool { !focus && !(tier == .narrow && narrowReader) }

    /// The reading pane shows beside or under the list, or alone
    var readerShown: Bool {
        focus || (tier == .narrow ? narrowReader : readingPane != .off)
    }

    func set(readingPane: ReadingPane, showFolders: Bool) {
        guard readingPane != self.readingPane || showFolders != self.showFolders else { return }
        self.readingPane = readingPane
        self.showFolders = showFolders
        arrange()
    }

    func set(focus: Bool) {
        guard focus != self.focus else { return }
        self.focus = focus
        arrange()
    }

    /// The narrow tier shows the reading pane (a message opened) or the list (the way back)
    func set(narrowReader: Bool) {
        guard narrowReader != self.narrowReader else { return }
        self.narrowReader = narrowReader
        arrange()
    }

    private func follow(width: CGFloat) {
        guard width > 0 else { return }
        let next = MessagesTier.of(width: width, current: tier)
        guard next != tier else { return }
        tier = next
        // a narrow section opens on the list
        if next != .narrow { narrowReader = false }
        // the layout is changed after this pass, not inside it
        Task { @MainActor [weak self] in self?.arrange() }
    }

    /// Puts the panes into the splits for the state: the folders in the outer split, the list and the reading pane
    /// side by side or one over the other in the inner one
    private func arrange() {
        guard let tier else { return }
        let key = "\(tier) \(readingPane) \(showFolders) \(focus) \(narrowReader)"
        guard key != arranged else { return }
        arranged = key
        placing = true
        for split in [outer, inner] {
            split.arrangedSubviews.filter { $0 !== inner }.forEach {
                split.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
        }
        if foldersInPane {
            // the picker's popover holds the folders by constraints; the split sets their frame
            folderPane.removeFromSuperview()
            folderPane.translatesAutoresizingMaskIntoConstraints = true
            // back from the picker's popover (260 points) at the remembered width, the design's 200 the first time
            folderPane.setFrameSize(NSSize(width: remembered(Self.foldersKey, M.foldersWidth, M.foldersMin, M.foldersMax), height: folderPane.frame.height))
            outer.insertArrangedSubview(folderPane, at: 0)
        }
        inner.isVertical = readingPane != .bottom || focus || tier == .narrow
        if listShown { inner.addArrangedSubview(listPane) }
        if readerShown { inner.addArrangedSubview(readerPane) }
        middleWidth.isActive = tier == .middle && inner.isVertical && listShown && readerShown
        foldersMinWidth.isActive = foldersInPane
        bottomHeight.isActive = !inner.isVertical && listShown && readerShown
        // the folders and the list keep their sizes, the reading pane takes what the window gains or loses; they hold
        // above the reading pane's bar (480, 490), which gives way first, and below a window resize (500)
        outer.setHoldingPriority(foldersInPane ? Self.holds + 1 : .defaultLow - 1, forSubviewAt: 0)
        if outer.arrangedSubviews.count > 1 { outer.setHoldingPriority(.defaultLow - 1, forSubviewAt: 1) }
        if inner.arrangedSubviews.count > 1 {
            // under the list the two share a height change, beside it the list keeps its width
            inner.setHoldingPriority(inner.isVertical ? Self.holds : .defaultLow, forSubviewAt: 0)
            inner.setHoldingPriority(.defaultLow - 1, forSubviewAt: 1)
        }
        view.layoutSubtreeIfNeeded()
        placeDividers()
        placing = false
        onChange?()
        // the splits may get their sizes only in the next pass (the section coming on screen): place them again then
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.placing = true
            self.placeDividers()
            self.placing = false
        }
    }

    // MARK: dividers

    private static let holds = NSLayoutConstraint.Priority(495)
    /// the list under the reading pane keeps a few rows (not in the table, the Mac's own)
    private static let bottomListMin: CGFloat = 120
    private static let foldersKey = "MessagesFoldersWidth"
    private static let listKey = "MessagesListWidth"
    private static let listHeightKey = "MessagesListHeight"

    private func remembered(_ key: String, _ fallback: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        let value = UserDefaults.standard.object(forKey: key) as? Double
        return min(high, max(low, value.map { CGFloat($0) } ?? fallback))
    }

    /// The dividers at the remembered sizes (the design's sizes the first time), in their bounds
    private func placeDividers() {
        if foldersInPane {
            outer.setPosition(remembered(Self.foldersKey, M.foldersWidth, M.foldersMin, M.foldersMax), ofDividerAt: 0)
        }
        guard inner.arrangedSubviews.count == 2 else { return }
        if inner.isVertical {
            // the middle tier's list is 300 points, the wide one's the remembered width in its bounds; a list that would
            // leave the reading pane less than 420 points gives way, down to its minimum of 260
            let wide = min(remembered(Self.listKey, M.listWidth, M.listMin, M.listMax), max(M.listMin, inner.bounds.width - M.readerMin))
            inner.setPosition(tier == .middle ? M.middleListWidth : wide, ofDividerAt: 0)
        } else {
            // an even split the first time; the reading pane keeps at least 240 points
            let list = (inner.bounds.height * M.bottomListPercent / 100).rounded()
            inner.setPosition(
                remembered(Self.listHeightKey, list, Self.bottomListMin, max(Self.bottomListMin, inner.bounds.height - M.bottomReaderMin)),
                ofDividerAt: 0)
        }
    }

    /// A divider the user dragged is remembered
    func splitViewDidResizeSubviews(_ notification: Notification) {
        // only a drag of the divider by the user; the split's own resizing (a window resize, a pane that comes or
        // goes) moves dividers too and is not a choice to remember
        guard !placing, notification.userInfo?["NSSplitViewDividerIndex"] != nil, NSApp.currentEvent?.type == .leftMouseDragged,
            let split = notification.object as? NSSplitView, let first = split.arrangedSubviews.first
        else { return }
        if split === outer, foldersInPane {
            UserDefaults.standard.set(Double(first.frame.width), forKey: Self.foldersKey)
        } else if split === inner, split.arrangedSubviews.count == 2, first === listPane {
            if split.isVertical {
                if tier == .wide { UserDefaults.standard.set(Double(first.frame.width), forKey: Self.listKey) }
            } else {
                UserDefaults.standard.set(Double(first.frame.height), forKey: Self.listHeightKey)
            }
        }
    }

    /// The panes stay in their bounds while a divider is dragged
    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if splitView === outer, foldersInPane { return min(M.foldersMax, max(M.foldersMin, proposedPosition)) }
        if splitView === inner, !splitView.isVertical, splitView.arrangedSubviews.count == 2 {
            return min(max(Self.bottomListMin, splitView.bounds.height - M.bottomReaderMin), max(Self.bottomListMin, proposedPosition))
        }
        if splitView === inner, splitView.isVertical, splitView.arrangedSubviews.count == 2 {
            let most = min(M.listMax, splitView.bounds.width - M.readerMin)
            return min(max(M.listMin, most), max(M.listMin, proposedPosition))
        }
        return proposedPosition
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
}
