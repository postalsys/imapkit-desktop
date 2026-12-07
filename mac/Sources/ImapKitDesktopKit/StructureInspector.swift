// The inspector of the Structure editor, under it (docs/structure-view-plan.md): the selected part with its type and
// details, its problems, its FETCH names and the ready command, each with Copy, and its content as Raw (BODY[n]) or
// Decoded (BINARY[n]) from the sidecar's messagePart: text as monospaced text, an image the sidecar recognized by its
// octets decoded by NSImage, anything else as rows of hex. Nothing of a part is ever rendered as HTML.
import AppKit

@MainActor
final class StructureInspector: NSObject {
    weak var owner: StructureView?
    let view = NSView()
    let title = NSTextField(labelWithString: "")
    let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: Words.closeInspector) ?? NSImage(), target: nil, action: nil)
    private let problems = NSStackView()
    let fetchRow = NSStackView()
    let command = NSTextField(labelWithString: "")
    private let copyCommand = NSButton(title: "Copy", target: nil, action: nil)
    private let commandRow = NSStackView()
    let rawDecoded = NSSegmentedControl(labels: [Words.partRaw, Words.partDecoded], trackingMode: .selectOne, target: nil, action: nil)
    let info = NSTextField(labelWithString: "")
    let truncatedNote = NSTextField(labelWithString: Words.partTruncated)
    let text = NSTextView()
    private let textScroll = NSTextView.scrollableTextView()
    let imageView = NSImageView()
    private let imageArea = NSView()
    private let placeholder = NSTextField(wrappingLabelWithString: Words.structureNoPart)
    private var stack = NSStackView()
    private var imageWidth: NSLayoutConstraint?
    private var imageHeight: NSLayoutConstraint?

    /// Raw or Decoded is remembered while the app runs
    private static var decoded = true
    private var node: StructureNode?
    /// the content shown: which part and how, so a repeat asks once
    private(set) var loaded: (section: String, decoded: Bool)?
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
        let titleRow = NSStackView(views: [title, closeButton])
        titleRow.setHuggingPriority(.defaultLow, for: .horizontal)

        problems.orientation = .vertical
        problems.alignment = .leading
        problems.spacing = 2

        fetchRow.spacing = 4
        command.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        command.isSelectable = true
        command.lineBreakMode = .byTruncatingTail
        command.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for button in [copyCommand] {
            button.bezelStyle = .push
            button.controlSize = .small
        }
        copyCommand.setAccessibilityName("Copy the command")
        copyCommand.onClick { [weak self] in
            guard let self else { return }
            copyToClipboard(self.command.stringValue)
            self.copyCommand.flash(Words.copied, restore: "Copy")
        }
        commandRow.setViews([command, copyCommand], in: .leading)
        commandRow.spacing = 6

        rawDecoded.controlSize = .small
        rawDecoded.selectedSegment = Self.decoded ? 1 : 0
        rawDecoded.setAccessibilityName("Content")
        rawDecoded.setToolTip("As BODY[n] gives it", forSegment: 0)
        rawDecoded.setToolTip("As BINARY[n] gives it, the transfer encoding undone", forSegment: 1)
        rawDecoded.target = self
        rawDecoded.action = #selector(rawDecodedChanged)
        info.textColor = .secondaryLabelColor
        info.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        truncatedNote.textColor = StructurePalette.problem
        truncatedNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        let contentRow = NSStackView(views: [rawDecoded, info, truncatedNote])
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

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityName("Part image")
        imageView.wantsLayer = true
        imageView.layer?.borderWidth = 1
        imageView.layer?.borderColor = NSColor.separatorColor.cgColor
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

        stack = NSStackView(views: [titleRow, problems, fetchRow, commandRow, contentRow, textScroll, imageArea, placeholder])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 10)
        stack.setCustomSpacing(8, after: commandRow)
        for item in [titleRow, textScroll, imageArea] as [NSView] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -22).isActive = true
        }
        commandRow.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -22).isActive = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityName("Inspector")
        show(nil, loadNow: false)
    }

    /// Shows a part; its content is asked for only while the inspector shows
    func show(_ node: StructureNode?, loadNow: Bool) {
        let changed = node?.index != self.node?.index || node?.section != self.node?.section
        self.node = node
        let views: [NSView] = stack.arrangedSubviews
        for item in views where item !== placeholder { item.isHidden = node == nil }
        // the close button stays, so the inspector can be closed with no part selected
        (views.first as? NSStackView)?.isHidden = false
        placeholder.isHidden = node != nil
        guard let node else {
            title.stringValue = ""
            loaded = nil
            kind = nil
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
        command.stringValue = node.command ?? ""
        commandRow.isHidden = node.command == nil
        if changed { loaded = nil }
        if loadNow { load() }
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

    /// A FETCH name as a small button that copies it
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
        load()
    }

    /// Asks the sidecar for the content of the part, once for each part and form
    func load() {
        guard let node, let owner else { return }
        let decoded = rawDecoded.selectedSegment == 1
        guard loaded.map({ $0 != (node.section, decoded) }) ?? true else { return }
        loaded = (node.section, decoded)
        let section = node.section
        owner.loadPart?(section, decoded) { [weak self] result in
            guard let self, self.loaded.map({ $0 == (section, decoded) }) == true else { return }
            switch result {
            case .success(let data): self.showContent(data)
            case .failure(let error): self.showText((error as? SidecarError)?.message ?? error.localizedDescription, note: true)
            }
        }
    }

    private func showContent(_ data: [String: Any]) {
        let size = data["size"] as? Int ?? 0
        truncatedNote.isHidden = data["truncated"] as? Bool != true
        let read = data["fetch"] as? String ?? ""
        info.stringValue = "\(read), \(sizeText(size))"
        kind = data["kind"] as? String
        if size == 0 {
            return showText(Words.partEmpty, note: true)
        }
        switch kind {
        case "image":
            if let base64 = data["base64"] as? String, let bytes = Data(base64Encoded: base64), let image = NSImage(data: bytes) {
                showImage(image, type: data["imageType"] as? String ?? "")
            } else {
                showText("The image could not be read.", note: true)
            }
        case "text":
            showText(data["text"] as? String ?? "", note: false)
        default:
            showHex(data["rows"] as? [[String: Any]] ?? [])
        }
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
            result.append(NSAttributedString(string: offset + "  ", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]))
            result.append(NSAttributedString(string: hex + "  ", attributes: [.font: font, .foregroundColor: StructureColors.number.color]))
            result.append(NSAttributedString(string: (row["text"] as? String ?? "") + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        text.textStorage?.setAttributedString(result)
        text.scrollToBeginningOfDocument(nil)
    }

    /// An image at its size, a small one larger so it can be seen, a large one fitting the inspector
    private func showImage(_ image: NSImage, type: String) {
        textScroll.isHidden = true
        imageArea.isHidden = false
        imageView.image = image
        let pixels = image.representations.first.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
        info.stringValue += ", \(type), \(Int(pixels.width)) \u{00D7} \(Int(pixels.height)) px"
        let available = NSSize(width: max(64, imageArea.bounds.width), height: max(64, imageArea.bounds.height - 4))
        var shown = image.size
        if shown.width < 64, shown.height < 64 {
            let factor = (64 / max(shown.width, shown.height, 1)).rounded(.down)
            shown = NSSize(width: shown.width * factor, height: shown.height * factor)
        }
        let fit = min(1, available.width / max(shown.width, 1), available.height / max(shown.height, 1))
        imageWidth?.constant = (shown.width * fit).rounded()
        imageHeight?.constant = (shown.height * fit).rounded()
        imageView.setAccessibilityName("Part image, \(Int(pixels.width)) by \(Int(pixels.height)) pixels")
    }
}
