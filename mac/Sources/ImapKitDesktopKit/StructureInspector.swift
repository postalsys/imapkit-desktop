// The inspector of the Structure editor, under it (docs/structure-view-plan.md): the selected part with its type and
// details, its problems, its FETCH names and the ready command, each with Copy, and its content as Raw (BODY[n]) or
// Decoded (BINARY[n]) from the sidecar's messagePart: text as monospaced text, an image the sidecar recognized by its
// octets decoded by NSImage, anything else as rows of hex. Nothing of a part is ever rendered as HTML. Only the
// answer for the part and the form shown now is drawn: the content goes when the selection or the message changes,
// and a late answer is dropped.
import AppKit

/// A decoded picture on a checkerboard, scaled with nearest neighbor so a small one stays sharp
final class PixelImageView: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let square: CGFloat = 8
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        for row in 0..<Int(ceil(bounds.height / square)) {
            for column in 0..<Int(ceil(bounds.width / square)) where (row + column) % 2 == 0 {
                NSRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square).fill()
            }
        }
        NSGraphicsContext.current?.imageInterpolation = .none
        image?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.none.rawValue])
        NSColor.separatorColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

/// The size a picture is drawn at: a small one scaled up by a whole factor to at least 64 points, a large one fitting
/// the space it has
func inspectorImageSize(_ size: NSSize, fitting available: NSSize) -> NSSize {
    let longest = max(size.width, size.height, 1)
    var shown = size
    if longest < 64 {
        let factor = ceil(64 / longest)
        shown = NSSize(width: size.width * factor, height: size.height * factor)
    }
    let fit = min(1, available.width / max(shown.width, 1), available.height / max(shown.height, 1))
    return NSSize(width: max(1, (shown.width * fit).rounded()), height: max(1, (shown.height * fit).rounded()))
}

@MainActor
final class StructureInspector: NSObject {
    weak var owner: StructureView?
    let view = NSView()
    let title = NSTextField(labelWithString: "")
    let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: Words.closeInspector) ?? NSImage(), target: nil, action: nil)
    private let problems = NSStackView()
    let fetchRow = NSStackView()
    let command = NSTextField(labelWithString: "")
    private let copyCommand = NSButton(image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) ?? NSImage(), target: nil, action: nil)
    private let commandRow = NSStackView()
    let rawDecoded = NSSegmentedControl(labels: [Words.partRaw, Words.partDecoded], trackingMode: .selectOne, target: nil, action: nil)
    let info = NSTextField(labelWithString: "")
    let truncatedNote = NSTextField(labelWithString: Words.partTruncated)
    private let contentRow = NSStackView()
    let text = NSTextView()
    private let textScroll = NSTextView.scrollableTextView()
    let imageView = PixelImageView()
    private let imageArea = NSView()
    private let placeholder = NSTextField(wrappingLabelWithString: Words.structureNoPart)
    private var stack = NSStackView()
    private var imageWidth: NSLayoutConstraint?
    private var imageHeight: NSLayoutConstraint?

    /// Raw or Decoded is remembered while the app runs
    private static var decoded = true
    private var node: StructureNode?
    /// the request whose answer may be drawn: every new part, form or message makes the earlier ones stale
    private var request = 0
    /// what was asked for last (part and form), so a repeat asks once
    private var asked: (section: String, decoded: Bool)?
    /// the part and form of the content shown, nil while none is
    private(set) var shown: (section: String, decoded: Bool)?
    /// the kind of content shown: text, image, hex, or nil while there is none
    private(set) var kind: String?

    override init() {
        super.init()
        build()
    }

    private func build() {
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.isSelectable = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        closeButton.bezelStyle = .texturedRounded
        closeButton.showsBorderOnlyWhileMouseInside = true
        closeButton.imagePosition = .imageOnly
        closeButton.toolTip = "\(Words.closeInspector) (Return opens it)"
        closeButton.setAccessibilityName(Words.closeInspector)
        closeButton.onClick { [weak self] in self?.owner?.closeInspector() }

        problems.orientation = .vertical
        problems.alignment = .leading
        problems.spacing = 2

        fetchRow.spacing = 4
        command.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        command.isSelectable = true
        command.lineBreakMode = .byTruncatingTail
        command.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyCommand.bezelStyle = .texturedRounded
        copyCommand.showsBorderOnlyWhileMouseInside = true
        copyCommand.imagePosition = .imageOnly
        copyCommand.toolTip = "Copy the command"
        copyCommand.setAccessibilityName("Copy the command")
        copyCommand.onClick { [weak self] in
            guard let self else { return }
            copyToClipboard(self.command.stringValue)
            self.copyCommand.toolTip = Words.copied
        }
        commandRow.setViews([command, copyCommand], in: .leading)
        commandRow.spacing = 4

        rawDecoded.controlSize = .small
        rawDecoded.selectedSegment = Self.decoded ? 1 : 0
        rawDecoded.setAccessibilityName("Content")
        rawDecoded.setToolTip("As BODY[n] gives it", forSegment: 0)
        rawDecoded.setToolTip("As BINARY[n] gives it, the transfer encoding undone", forSegment: 1)
        rawDecoded.target = self
        rawDecoded.action = #selector(rawDecodedChanged)
        info.textColor = .secondaryLabelColor
        info.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        info.lineBreakMode = .byTruncatingTail
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        truncatedNote.textColor = StructurePalette.problem
        truncatedNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        contentRow.setViews([rawDecoded, info, truncatedNote], in: .leading)
        contentRow.spacing = 8

        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.drawsBackground = true
        text.backgroundColor = StructurePalette.background
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.setAccessibilityName("Part content")
        textScroll.documentView = text
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.borderType = .lineBorder
        textScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        textScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityName("Part image")
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageArea.addSubview(imageView)
        imageWidth = imageView.widthAnchor.constraint(equalToConstant: 64)
        imageHeight = imageView.heightAnchor.constraint(equalToConstant: 64)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: imageArea.leadingAnchor),
            imageView.topAnchor.constraint(equalTo: imageArea.topAnchor, constant: 2),
            imageWidth!, imageHeight!,
        ])
        imageArea.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageArea.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        placeholder.textColor = .secondaryLabelColor

        stack = NSStackView(views: [title, problems, fetchRow, commandRow, contentRow, textScroll, imageArea, placeholder])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 10)
        stack.setCustomSpacing(8, after: commandRow)
        for item in [textScroll, imageArea] as [NSView] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -22).isActive = true
        }
        for item in [commandRow, contentRow] as [NSView] {
            item.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -22).isActive = true
        }
        // the title leaves room for the close button, which stays 16 points from the trailing edge
        title.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -64).isActive = true
        for item in [stack, closeButton] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            closeButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            closeButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityName("Inspector")
        show(nil, loadNow: false)
    }

    /// Another message: nothing of the last one stays
    func reset() {
        node = nil
        clearContent()
    }

    /// Shows a part; its content is asked for only while the inspector shows
    func show(_ node: StructureNode?, loadNow: Bool) {
        let changed = node?.index != self.node?.index || node?.section != self.node?.section
        self.node = node
        if changed { clearContent() }
        // the content's own views (text or picture) follow the content, not the selection
        for item in [title, problems, fetchRow, commandRow, contentRow] as [NSView] { item.isHidden = node == nil }
        if node == nil {
            textScroll.isHidden = true
            imageArea.isHidden = true
        }
        placeholder.isHidden = node != nil
        guard let node else {
            title.stringValue = ""
            return
        }
        let heading = NSMutableAttributedString()
        if !node.part.isEmpty {
            heading.append(NSAttributedString(string: node.part + "  ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)]))
        }
        heading.append(NSAttributedString(string: node.type, attributes: [.foregroundColor: StructurePalette.color(node.majorType),
                                                                          .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)]))
        if !node.details.isEmpty {
            heading.append(NSAttributedString(string: "  " + node.details, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                                         .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]))
        }
        title.attributedStringValue = heading
        title.setAccessibilityName([node.part, node.type, node.details].filter { !$0.isEmpty }.joined(separator: ", "))

        problems.setViews(node.problems.map(problemLabel), in: .top)
        problems.isHidden = node.problems.isEmpty

        fetchRow.setViews(node.fetch.map(fetchButton), in: .leading)
        // no IMAP command reaches the Outbox, so its parts have none
        command.stringValue = node.command ?? ""
        commandRow.isHidden = node.command == nil
        if loadNow { load() }
    }

    /// The content goes: the text, the picture and the caption, and every answer still on its way
    private func clearContent() {
        request += 1
        asked = nil
        shown = nil
        kind = nil
        info.stringValue = ""
        truncatedNote.isHidden = true
        text.string = ""
        imageView.image = nil
        imageArea.isHidden = true
        textScroll.isHidden = node == nil
    }

    private func problemLabel(_ problem: PartProblem) -> NSView {
        let icon = NSImageView(image: StructurePalette.problemImage([problem]) ?? NSImage())
        let label = NSTextField(wrappingLabelWithString: problem.text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let row = NSStackView(views: [icon, label])
        row.spacing = 4
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityName(problem.spoken)
        return row
    }

    /// A FETCH name with the copy icon, a button that copies it
    private func fetchButton(_ name: String) -> NSView {
        let button = NSButton(title: name, image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) ?? NSImage(), target: nil, action: nil)
        button.imagePosition = .imageTrailing
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        button.toolTip = "Copy \(name)"
        button.setAccessibilityName("Copy \(name)")
        button.onClick { [weak button] in
            copyToClipboard(name)
            button?.flash(Words.copied, restore: name)
        }
        return button
    }

    @objc private func rawDecodedChanged() {
        Self.decoded = rawDecoded.selectedSegment == 1
        let node = self.node
        self.node = nil
        show(node, loadNow: true)
    }

    /// Asks the sidecar for the content of the part, once for each part and form; only the answer to the last
    /// request is drawn
    func load() {
        guard let node, let owner else { return }
        let decoded = rawDecoded.selectedSegment == 1
        guard asked.map({ $0 != (node.section, decoded) }) ?? true else { return }
        asked = (node.section, decoded)
        request += 1
        let request = self.request
        owner.loadPart?(node.section, decoded) { [weak self] result in
            guard let self, self.request == request else { return }
            self.shown = (node.section, decoded)
            switch result {
            case .success(let data): self.showContent(data)
            case .failure(let error): self.showText((error as? SidecarError)?.message ?? error.localizedDescription, note: true)
            }
        }
    }

    private func showContent(_ data: [String: Any]) {
        let size = data["size"] as? Int ?? 0
        truncatedNote.isHidden = data["truncated"] as? Bool != true
        kind = data["kind"] as? String
        info.stringValue = caption(data, size: size, image: nil)
        if size == 0 {
            return showText(Words.partEmpty, note: true)
        }
        switch kind {
        case "image":
            if let base64 = data["base64"] as? String, let bytes = Data(base64Encoded: base64), let image = NSImage(data: bytes) {
                showImage(image)
                info.stringValue = caption(data, size: size, image: image)
            } else {
                showText("The image could not be read.", note: true)
            }
        case "text":
            showText(data["text"] as? String ?? "", note: false)
        default:
            showHex(data["rows"] as? [[String: Any]] ?? [])
        }
    }

    /// "BINARY[1.2.2], 70 bytes, image/png, 1 × 1 px" from the table's words
    private func caption(_ data: [String: Any], size: Int, image: NSImage?) -> String {
        let type = data["imageType"] as? String ?? data["type"] as? String ?? node?.type ?? ""
        var text = Words.inspectorCaption.replacingOccurrences(of: "{fetch}", with: data["fetch"] as? String ?? "")
            .replacingOccurrences(of: "{size}", with: sizeText(size)).replacingOccurrences(of: "{type}", with: type)
        if let pixels = image.map(pixelSize) {
            text += ", " + Words.inspectorImageSize.replacingOccurrences(of: "{width}", with: String(Int(pixels.width)))
                .replacingOccurrences(of: "{height}", with: String(Int(pixels.height)))
        }
        return text
    }

    private func pixelSize(_ image: NSImage) -> NSSize {
        image.representations.first.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
    }

    private func showText(_ value: String, note: Bool) {
        textScroll.isHidden = false
        imageArea.isHidden = true
        text.textStorage?.setAttributedString(NSAttributedString(string: value, attributes: [
            .font: note ? NSFont.systemFont(ofSize: NSFont.systemFontSize) : NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: note ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]))
        text.scrollToBeginningOfDocument(nil)
    }

    /// The rows of hex: the offset, the octets, the printable text
    private func showHex(_ rows: [[String: Any]]) {
        textScroll.isHidden = false
        imageArea.isHidden = true
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let result = NSMutableAttributedString()
        for row in rows {
            let offset = String(format: "%08x", row["offset"] as? Int ?? 0)
            let hex = (row["hex"] as? String ?? "").padding(toLength: 47, withPad: " ", startingAt: 0)
            result.append(NSAttributedString(string: offset + "  ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            result.append(NSAttributedString(string: hex + "  ", attributes: [.font: font, .foregroundColor: StructureColors.number.color]))
            result.append(NSAttributedString(string: (row["text"] as? String ?? "") + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        text.textStorage?.setAttributedString(result)
        text.scrollToBeginningOfDocument(nil)
    }

    /// A picture by the one sizing rule (inspectorImageSize), on its checkerboard
    private func showImage(_ image: NSImage) {
        textScroll.isHidden = true
        imageArea.isHidden = false
        imageView.image = image
        let pixels = pixelSize(image)
        let size = inspectorImageSize(pixels, fitting: NSSize(width: max(64, imageArea.bounds.width), height: max(64, imageArea.bounds.height - 4)))
        imageWidth?.constant = size.width
        imageHeight?.constant = size.height
        imageView.setAccessibilityName("Part image, \(Int(pixels.width)) by \(Int(pixels.height)) pixels")
    }
}
