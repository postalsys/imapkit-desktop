// Wire, the Structure editor's mode for checking what a client parses (docs/structure-view-plan.md): the
// BODYSTRUCTURE laid out by WireDocument (StructureModel.swift), a part per block. The type tokens are in their
// type's color, numbers and NIL in theirs, and the hints in the hint color in italics; Copy leaves the hints out. The
// gutter (a ruler) has a part's number on the line of its opening bracket, its problem icon and its fold arrow, and a
// rule along the lines of the selected part; the brackets of the selected part are highlighted.
import AppKit

extension NSAttributedString.Key {
    /// marks the inlay hints, which Copy leaves out
    static let structureHint = NSAttributedString.Key("ImapKitStructureHint")
}

/// The text of Wire: read-only, selectable, with the editor's keys
final class WireTextView: NSTextView {
    weak var owner: StructureView?
    weak var wire: StructureWire?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard let owner, modifiers.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 126: owner.step(-1)
        case 125: owner.step(1)
        case 123: owner.foldKey(open: false)
        case 124: owner.foldKey(open: true)
        case 36, 76: owner.openInspector()
        default: super.keyDown(with: event)
        }
    }

    /// A selection of text copies as plain text without the hints; without one, Copy takes the selected part's slice
    override func copy(_ sender: Any?) {
        guard let wire, selectedRange().length > 0 else {
            owner?.copySelectedPart()
            return
        }
        copyToClipboard(wire.document?.plain(selectedRange()) ?? "")
    }

    /// A click selects the innermost part around it
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard selectedRange().length == 0, let part = wire?.document?.part(at: selectedRange().location) else { return }
        owner?.select(part, from: wire)
    }
}

/// The gutter of Wire
final class WireRuler: NSRulerView {
    weak var wire: StructureWire?

    override var isFlipped: Bool { true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let wire, let document = wire.document, let textView = clientView as? NSTextView, let layout = textView.layoutManager,
            let container = textView.textContainer, let owner = wire.owner, let structure = owner.document
        else { return }
        StructurePalette.background.setFill()
        bounds.fill()
        let origin = convert(NSPoint.zero, from: textView).y + textView.textContainerOrigin.y
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let firstLine = document.line(of: characters.location)
        let lastLine = document.line(of: NSMaxRange(characters))
        func lineRect(_ line: Int) -> NSRect {
            let start = document.lineStarts[line]
            let glyph = layout.glyphIndexForCharacter(at: min(start, max(0, (document.text as NSString).length - 1)))
            var rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            rect.origin.y += origin
            return rect
        }
        let numberWidth = ruleThickness - 34
        // every part that takes more than a line on screen (a wrapped part too): a 2 point bar on the gutter's edge,
        // the selected part's in the accent over its lines
        let visibleSpans = document.brackets.keys.compactMap { index in span(of: index).map { (index, $0) } }
            .filter { $0.1.intersects(bounds) && ($0.1.height > 24 || $0.0 == owner.selected) }
        for (index, rect) in visibleSpans.sorted(by: { ($0.0 == owner.selected ? 1 : 0) < ($1.0 == owner.selected ? 1 : 0) }) {
            (index == owner.selected ? NSColor.controlAccentColor : NSColor.separatorColor).setFill()
            rect.fill()
        }
        for line in firstLine...max(firstLine, lastLine) where line < document.lineStarts.count {
            let rect = lineRect(line)
            guard let index = document.opening[line] else { continue }
            let node = structure.nodes[index]
            let attributes: [NSAttributedString.Key: Any] = [.font: OutlineMetrics.numberFont, .foregroundColor: NSColor.secondaryLabelColor]
            let number = node.part as NSString
            let size = number.size(withAttributes: attributes)
            let firstHeight = min(rect.height, 17)
            number.draw(at: NSPoint(x: 6 + numberWidth - size.width, y: rect.minY + (firstHeight - size.height) / 2), withAttributes: attributes)
            if let icon = StructurePalette.problemImage(node.problems) {
                icon.draw(in: NSRect(x: numberWidth + 8, y: rect.minY + (firstHeight - 14) / 2, width: 14, height: 14).integral)
            }
            if node.canFold,
                let arrow = StructurePalette.symbolImage(
                    owner.folded.contains(index) ? "chevron.right" : "chevron.down", pointSize: 8, weight: .bold,
                    color: .secondaryLabelColor, key: "wire")
            {
                let size = arrow.size
                arrow.draw(
                    in: NSRect(x: ruleThickness - 12 - size.width / 2, y: rect.minY + (firstHeight - size.height) / 2, width: size.width, height: size.height)
                        .integral)
            }
        }
    }

    /// The bar of a part in the gutter: from the top of its opening bracket's line to the bottom of its closing
    /// bracket's line, as laid out (wrapped lines included)
    func span(of index: Int) -> NSRect? {
        guard let document = wire?.document, let brackets = document.brackets[index], let textView = clientView as? NSTextView,
            let layout = textView.layoutManager
        else { return nil }
        let origin = convert(NSPoint.zero, from: textView).y + textView.textContainerOrigin.y
        let length = (document.text as NSString).length
        guard brackets.close < length else { return nil }
        let top = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: brackets.open), effectiveRange: nil)
        let bottom = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: brackets.close), effectiveRange: nil)
        return NSRect(x: ruleThickness - 2, y: top.minY + origin + 2, width: 2, height: bottom.maxY - top.minY - 4)
    }

    /// A click on a part's line in the gutter folds it (on its arrow) or selects it
    override func mouseDown(with event: NSEvent) {
        guard let wire, let document = wire.document, let textView = clientView as? NSTextView, let layout = textView.layoutManager,
            let container = textView.textContainer
        else { return }
        let point = convert(event.locationInWindow, from: nil)
        let inText = NSPoint(x: 0, y: textView.convert(point, from: self).y - textView.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: inText, in: container)
        let line = document.line(of: layout.characterIndexForGlyph(at: glyph))
        guard let index = document.opening[line] else { return }
        if point.x >= ruleThickness - 20 {
            wire.owner?.toggleFold(index)
        } else {
            wire.owner?.select(index, from: nil)
        }
    }
}

@MainActor
final class StructureWire: NSObject {
    weak var owner: StructureView? { didSet { textView.owner = owner } }
    let scroll = NSScrollView()
    let textView: WireTextView
    let ruler: WireRuler
    private(set) var document: WireDocument?
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let hintFont: NSFont = {
        let italic = NSFontManager.shared.convert(NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), toHaveTrait: .italicFontMask)
        return italic
    }()

    override init() {
        textView = WireTextView(frame: .zero)
        ruler = WireRuler(scrollView: scroll, orientation: .verticalRuler)
        super.init()
        textView.wire = self
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.font = Self.font
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.backgroundColor = StructurePalette.background
        textView.setAccessibilityName("BODYSTRUCTURE")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.backgroundColor = StructurePalette.background
        ruler.wire = self
        ruler.clientView = textView
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        NotificationCenter.default.addObserver(self, selector: #selector(redrawRuler), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scroll.contentView.postsBoundsChangedNotifications = true
    }

    @objc private func redrawRuler() { ruler.needsDisplay = true }

    /// Lays the text out again: the document, the folding or the hints changed
    func reload() {
        guard let owner, let structure = owner.document else {
            document = nil
            textView.textStorage?.setAttributedString(NSAttributedString())
            return
        }
        let document = WireDocument(structure, hints: owner.hintsToggle.state == .on, folded: owner.folded)
        self.document = document
        let text = NSMutableAttributedString(string: document.text, attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor])
        let space = (" " as NSString).size(withAttributes: [.font: Self.font]).width
        // a wrapped line goes on one step further in than its line
        for (line, start) in document.lineStarts.enumerated() {
            let end = line + 1 < document.lineStarts.count ? document.lineStarts[line + 1] : (document.text as NSString).length
            let style = NSMutableParagraphStyle()
            style.headIndent = space * CGFloat(document.lineIndents[line] * 2 + 4)
            style.lineSpacing = 2
            text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: end - start))
        }
        for run in document.runs {
            switch run.kind {
            case .bracket: text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: run.range)
            case .string: break
            case .number: text.addAttribute(.foregroundColor, value: StructureColors.number.color, range: run.range)
            case .nilValue: text.addAttribute(.foregroundColor, value: StructureColors.nil.color, range: run.range)
            case .ellipsis: text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: run.range)
            case .hint:
                text.addAttributes([.foregroundColor: StructureColors.hint.color, .font: Self.hintFont, .structureHint: true], range: run.range)
            case .type(let major):
                text.addAttribute(.foregroundColor, value: StructurePalette.color(major), range: run.range)
            }
        }
        textView.textStorage?.setAttributedString(text)
        ruler.ruleThickness = ceil(structure.nodes.map { ($0.part as NSString).size(withAttributes: [.font: OutlineMetrics.numberFont]).width }.max() ?? 0) + 46
        syncSelection()
    }

    /// The selected part's brackets highlighted and, unless the click that selected it was here, in view
    func syncSelection(moveCaret: Bool = true) {
        guard let layout = textView.layoutManager else { return }
        let length = (textView.string as NSString).length
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        if let selected = owner?.selected, let brackets = document?.brackets[selected] {
            for offset in [brackets.open, brackets.close] where offset < length {
                layout.addTemporaryAttribute(.backgroundColor, value: StructurePalette.bracket, forCharacterRange: NSRange(location: offset, length: 1))
            }
            if moveCaret {
                textView.setSelectedRange(NSRange(location: brackets.open, length: 0))
                textView.scrollRangeToVisible(NSRange(location: brackets.open, length: 1))
            }
        }
        ruler.needsDisplay = true
    }
}
