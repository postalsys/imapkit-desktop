// The reading pane of Messages: the header (the sender with its initials, the date, the subject, To and Cc; for a
// message of the Outbox the SMTP envelope, Bcc recipients included), the bar while pictures from the internet are
// blocked, the attachments with Save and Save all, and the message in the locked-down preview (Preview.swift). Also
// the sheets of the section: New message and the message source.
import AppKit

@MainActor
final class MessageReader: NSObject {
    let view = NSView()
    let preview = MessagePreview()
    weak var owner: MessagesView?
    private unowned let app: AppController

    /// The message shown, nil for none
    private(set) var uid: Int?
    private var path = ""
    private var message: [String: Any] = [:]

    private let emptyLabel = NSTextField(labelWithString: "No message selected")
    private let content = NSStackView()
    private let avatar = InitialsView()
    private let fromLabel = NSTextField(labelWithString: "")
    let subjectLabel = NSTextField(wrappingLabelWithString: "")
    private let details = NSStackView()
    let remoteBar = NoticeBar(icon: "image_off", text: "Pictures from the internet are blocked.", button: "Show pictures")
    private let attachmentsBar = NSStackView()
    private let attachmentButtons = NSStackView()

    init(app: AppController) {
        self.app = app
        super.init()
        build()
        clear()
    }

    private func build() {
        emptyLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 4, weight: .regular)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center

        fromLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold)
        fromLabel.lineBreakMode = .byTruncatingTail
        fromLabel.isSelectable = true
        fromLabel.maximumNumberOfLines = 1
        fromLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subjectLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .regular)
        subjectLabel.isSelectable = true
        subjectLabel.maximumNumberOfLines = 3
        subjectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 2

        let lines = NSStackView(views: [fromLabel, subjectLabel, details])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 3
        lines.setCustomSpacing(4, after: subjectLabel)
        for item in [fromLabel, subjectLabel, details] as [NSView] {
            item.widthAnchor.constraint(equalTo: lines.widthAnchor).isActive = true
        }
        let header = NSStackView(views: [avatar, lines])
        header.alignment = .top
        header.spacing = 10
        header.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        avatar.widthAnchor.constraint(equalToConstant: 34).isActive = true
        avatar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        header.setAccessibilityElement(true)
        header.setAccessibilityRole(.group)
        header.setAccessibilityLabel("Message header")

        remoteBar.onAction = { [weak self] in self?.showRemotePictures() }

        let clip = NSImageView(image: Icons.image("attach"))
        clip.contentTintColor = .secondaryLabelColor
        clip.setContentHuggingPriority(.required, for: .horizontal)
        attachmentButtons.spacing = 6
        attachmentButtons.setClippingResistancePriority(.defaultLow, for: .horizontal)
        attachmentButtons.setHuggingPriority(.defaultLow, for: .horizontal)
        let saveAll = NSButton(title: "Save all\u{2026}", target: nil, action: nil)
        saveAll.bezelStyle = .push
        saveAll.controlSize = .small
        saveAll.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        saveAll.onClick { [weak self] in self?.saveAllAttachments() }
        saveAll.setContentCompressionResistancePriority(.required, for: .horizontal)
        attachmentsBar.setViews([clip, attachmentButtons, saveAll], in: .leading)
        attachmentsBar.spacing = 8
        attachmentsBar.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 8, right: 14)
        attachmentsBar.setAccessibilityElement(true)
        attachmentsBar.setAccessibilityRole(.group)
        attachmentsBar.setAccessibilityLabel("Attachments")

        let line = SeparatorLine()
        content.setViews([header, attachmentsBar, line, remoteBar, preview.view], in: .top)
        content.orientation = .vertical
        content.spacing = 0
        content.alignment = .leading
        content.setHuggingPriority(.defaultLow, for: .vertical)
        for item in [header, attachmentsBar, line, preview.view] as [NSView] {
            item.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        remoteBar.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        preview.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        // the header and the bars keep their height, the message takes what is left
        preview.view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        for item in [header, attachmentsBar, remoteBar] as [NSView] {
            item.setContentCompressionResistancePriority(.required, for: .vertical)
            item.setContentHuggingPriority(.required, for: .vertical)
        }

        for item in [content, emptyLabel] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24),
        ])
    }

    /// Nothing open: the pane says how many messages are selected
    func showSelectionCount(_ count: Int) {
        uid = nil
        message = [:]
        content.isHidden = true
        emptyLabel.isHidden = false
        emptyLabel.stringValue = count > 1 ? "\(count) messages selected" : "No message selected"
        preview.clear()
    }

    func clear() {
        showSelectionCount(0)
    }

    /// Opens a message, marked as read
    func open(path: String, uid: Int) {
        self.path = path
        self.uid = uid
        owner?.call("message", ["path": path, "uid": uid, "markSeen": true]) { [weak self] reply in
            guard let self, self.uid == uid, self.path == path else { return }
            guard case .success(let value) = reply, let message = value as? [String: Any] else {
                self.clear()
                return
            }
            self.show(message, remoteImages: false)
        }
    }

    private func show(_ message: [String: Any], remoteImages: Bool) {
        self.message = message
        emptyLabel.isHidden = true
        content.isHidden = false
        let from = splitAddress(message["from"] as? String ?? "")
        let sender = NSMutableAttributedString(string: from.name.isEmpty ? (from.address.isEmpty ? "(no sender)" : from.address) : from.name,
                                               attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold), .foregroundColor: NSColor.labelColor])
        if !from.name.isEmpty, !from.address.isEmpty {
            sender.append(NSAttributedString(string: "  " + from.address,
                                             attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let oneLine = NSMutableParagraphStyle()
        oneLine.lineBreakMode = .byTruncatingTail
        sender.addAttribute(.paragraphStyle, value: oneLine, range: NSRange(location: 0, length: sender.length))
        fromLabel.attributedStringValue = sender
        fromLabel.toolTip = message["from"] as? String
        avatar.initials = senderInitials(message["from"] as? String ?? "")
        let subject = message["subject"] as? String ?? ""
        subjectLabel.stringValue = subject.isEmpty ? "(no subject)" : subject
        subjectLabel.textColor = subject.isEmpty ? .secondaryLabelColor : .labelColor

        var rows: [(String, String)] = []
        let to = displayAddresses(message["to"] as? String ?? "")
        rows.append(("To", to.isEmpty ? "(none)" : to))
        let cc = displayAddresses(message["cc"] as? String ?? "")
        if !cc.isEmpty { rows.append(("Cc", cc)) }
        let date = headerDateText((message["date"] as? String).flatMap(parseISODate))
        if !date.isEmpty { rows.append(("Date", date)) }
        if let envelope = envelopeLines(message["envelope"] as? [String: Any]) {
            rows.append(("MAIL FROM", envelope.mailFrom))
            rows.append(("RCPT TO", envelope.rcptTo))
            if let user = message["user"] as? String, !user.isEmpty { rows.append(("Logged in as", user)) }
        }
        details.setViews(rows.map(detailLine), in: .top)

        let attachments = message["attachments"] as? [[String: Any]] ?? []
        attachmentButtons.setViews(attachments.enumerated().map { attachmentButton($0.offset, $0.element) }, in: .leading)
        attachmentsBar.isHidden = attachments.isEmpty

        remoteBar.isHidden = remoteImages || message["remoteImages"] as? Bool != true
        preview.show(message["previewHtml"] as? String ?? "", remoteImages: remoteImages)
    }

    /// A line of the header: its label in the quiet color, then the value
    private func detailLine(_ row: (String, String)) -> NSView {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let text = NSMutableAttributedString(string: row.0 + ": ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        text.append(NSAttributedString(string: row.1, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = text
        label.isSelectable = true
        // a long list of recipients wraps, up to three lines
        label.maximumNumberOfLines = 3
        label.toolTip = row.1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func attachmentButton(_ index: Int, _ attachment: [String: Any]) -> NSButton {
        let name = attachment["filename"] as? String ?? "attachment"
        let size = sizeText(attachment["size"] as? Int ?? 0)
        let button = NSButton(title: "\(name)  \(size)", target: nil, action: nil)
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.lineBreakMode = .byTruncatingMiddle
        button.toolTip = "Save \(name)" + (attachment["inline"] as? Bool == true ? ", an embedded image" : "")
        button.setAccessibilityLabel("Save \(name), \(size)")
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.onClick { [weak self] in self?.saveAttachment(index, name: name) }
        return button
    }

    /// Loads the message again with its pictures from the internet, for this message only
    func showRemotePictures() {
        guard let uid else { return }
        let path = self.path
        owner?.call("message", ["path": path, "uid": uid, "remoteImages": true]) { [weak self] reply in
            guard let self, self.uid == uid, self.path == path, case .success(let value) = reply, let message = value as? [String: Any] else { return }
            self.show(message, remoteImages: true)
        }
    }

    private func saveAttachment(_ index: Int, name: String) {
        guard let uid, let window = view.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        let path = self.path
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.owner?.call("saveAttachment", ["path": path, "uid": uid, "index": index, "file": url.path])
        }
    }

    private func saveAllAttachments() {
        guard let uid, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.message = "Choose a folder for the attachments. Files that are there already are kept."
        let path = self.path
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.owner?.call("saveAttachments", ["path": path, "uid": uid, "dir": url.path])
        }
    }
}

/// Addresses as a header shows them: without the quotes around display names
func displayAddresses(_ text: String) -> String {
    text.replacingOccurrences(of: "\"", with: "")
}

/// The sender's initials in a circle, as Apple Mail shows them
final class InitialsView: NSView {
    var initials = "" {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.withAlphaComponent(0.35).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let font = NSFont.systemFont(ofSize: bounds.height * 0.38, weight: .medium)
        let text = NSAttributedString(string: initials, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

/// A bar over the message: an icon, a sentence and a button, on a tint of the accent color
@MainActor
final class NoticeBar: NSView {
    var onAction: (() -> Void)?
    let button: NSButton

    init(icon: String, text: String, button title: String) {
        button = NSButton(title: title, target: nil, action: nil)
        super.init(frame: .zero)
        wantsLayer = true
        let image = NSImageView(image: Icons.image(icon))
        image.contentTintColor = .secondaryLabelColor
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.onClick { [weak self] in self?.onAction?() }
        let stack = NSStackView(views: [image, label, button])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.16).cgColor
        }
    }
}

/// New message: From (the account's address), To, Cc, Subject and the text, added to a folder with composeMessage
@MainActor
final class ComposeSheet: NSObject, NSWindowDelegate {
    let window: NSWindow
    let fields: [String: NSTextField]
    let body = NSTextView()
    let addButton: NSButton
    var onSend: (([String: Any]) -> Void)?
    private var parent: NSWindow?

    init(target: String, from: String) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 420, height: 320)
        var made: [String: NSTextField] = [:]
        let grid = NSGridView(numberOfColumns: 2, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for (label, key, value, placeholder) in [("From", "from", from, ""), ("To", "to", "", "name@example.com, other@example.com"), ("Cc", "cc", "", ""),
                                                  ("Subject", "subject", "", "")] {
            let field = NSTextField(string: value)
            field.placeholderString = placeholder
            field.setAccessibilityLabel(label)
            let title = NSTextField(labelWithString: label + ":")
            title.alignment = .right
            grid.addRow(with: [title, field])
            made[key] = field
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        fields = made
        addButton = NSButton(title: "Add message", target: nil, action: nil)
        super.init()

        let heading = NSTextField(labelWithString: "New message in \(target)")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "The message is added to the folder as it is, nothing is sent.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor

        body.font = .systemFont(ofSize: NSFont.systemFontSize)
        body.isRichText = false
        body.allowsUndo = true
        body.textContainerInset = NSSize(width: 4, height: 6)
        body.setAccessibilityLabel("Message text")
        let scroll = NSTextView.scrollableTextView()
        scroll.documentView = body
        body.isVerticallyResizable = true
        body.autoresizingMask = [.width]
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true

        let cancel = NSButton(title: Words.cancel, target: nil, action: nil)
        cancel.keyEquivalent = "\u{1b}"
        cancel.onClick { [weak self] in self?.close() }
        addButton.keyEquivalent = "\r"
        addButton.keyEquivalentModifierMask = [.command]
        addButton.onClick { [weak self] in self?.add() }
        let buttons = NSStackView(views: [NSView(), cancel, addButton])
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, note, grid, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: heading)
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        for key in ["from", "to", "cc", "subject"] {
            made[key]?.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        }
        window.contentView = content
        window.initialFirstResponder = made["to"]
    }

    func begin(on parent: NSWindow) {
        self.parent = parent
        // the sheet keeps itself alive while it shows
        objc_setAssociatedObject(window, &sheetOwnerKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        parent.beginSheet(window)
    }

    func close() {
        parent?.endSheet(window)
        objc_setAssociatedObject(window, &sheetOwnerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func add() {
        var values: [String: Any] = [:]
        for (key, field) in fields { values[key] = field.stringValue.trimmingCharacters(in: .whitespaces) }
        values["text"] = body.string
        close()
        onSend?(values)
    }
}

private var sheetOwnerKey: UInt8 = 0

/// The source of a message in a sheet, in the same locked-down preview as the message
@MainActor
final class SourceSheet: NSObject {
    let window: NSWindow
    let preview = MessagePreview()
    private var parent: NSWindow?

    init(title: String, html: String, messagesAsSent: Bool) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 480, height: 320)
        super.init()
        let heading = NSTextField(labelWithString: "Source of \u{201C}\(title)\u{201D}")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = NSButton(title: "Close", target: nil, action: nil)
        close.keyEquivalent = "\u{1b}"
        close.onClick { [weak self] in self?.close() }
        let line = SeparatorLine()
        let content = NSView()
        for item in [heading, close, line, preview.view] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(item)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            heading.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            close.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            close.leadingAnchor.constraint(greaterThanOrEqualTo: heading.trailingAnchor, constant: 12),
            line.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.view.topAnchor.constraint(equalTo: line.bottomAnchor),
            preview.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            preview.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        preview.setAppearance(messagesAsSent: messagesAsSent)
        preview.show(html)
    }

    func begin(on parent: NSWindow) {
        self.parent = parent
        objc_setAssociatedObject(window, &sheetOwnerKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        parent.beginSheet(window)
    }

    func close() {
        parent?.endSheet(window)
        objc_setAssociatedObject(window, &sheetOwnerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
