// The reading pane of Messages. A switcher at its top shows the message, its Structure (Structure.swift) or its
// Source. The message: the header (the sender with its initials, the date, the subject, To and Cc; for a message of
// the Outbox the SMTP envelope, Bcc recipients included), the bar while pictures from the internet are blocked, the
// attachments with Save and Save all, and the message in the locked-down preview (Preview.swift); the source (the
// sidecar's document) shows in a preview of its own. Also the sheet of the section: New message.
import AppKit

/// What the reading pane shows of the open message
enum ReaderMode: Int {
    case message, structure, source
}

@MainActor
final class MessageReader: NSObject {
    let view = LayoutView()
    let preview = MessagePreview()
    let structure = StructureView()
    let sourcePreview = MessagePreview()
    weak var owner: MessagesView?
    private unowned let app: AppController

    /// The message shown, nil for none
    private(set) var uid: Int?
    private var path = ""
    private var message: [String: Any] = [:]
    /// Message, Structure or Source; it stays while other messages open
    private(set) var mode = ReaderMode.message
    let modeSwitcher = NSSegmentedControl(labels: [Words.viewMessage, Words.viewStructure, Words.viewSource], trackingMode: .selectOne, target: nil, action: nil)
    private let modeBar = NSView()
    /// the message actions (read, flag, move, delete, save), given by the section, at the bar's leading edge
    private let actions = NSStackView()
    /// Source's Wrap lines, at the bar's trailing edge while the source shows
    let wrapLines = NSButton(checkboxWithTitle: "Wrap lines", target: nil, action: nil)
    /// focus mode: the button at the end of the bar, and the line over it with the way back and the place in the list
    let expandButton = NSButton(image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Focus on message") ?? NSImage(),
                                target: nil, action: nil)
    private let navigation = NSStackView()
    let backButton = NSButton(title: "", target: nil, action: nil)
    private let position = NSTextField(labelWithString: "")
    private let upButton = NSButton(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Previous message") ?? NSImage(), target: nil, action: nil)
    private let downButton = NSButton(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Next message") ?? NSImage(), target: nil, action: nil)
    var onBack: (() -> Void)?
    var onStep: ((Int) -> Void)?
    var onFocus: (() -> Void)?
    /// the message whose structure and source are shown, so a switch back and forth loads them once
    private var structureOf: (String, Int)?
    private var sourceOf: (String, Int)?

    let emptyLabel = NSTextField(labelWithString: Words.noMessageSelected)
    /// the messages selected while none is open (more than one keeps the bar of actions)
    private var selectionCount = 0
    private var modeTrailing: NSView?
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
        // the address goes on a line of its own when it does not fit beside the name, it is never cut off (showSender)
        fromLabel.lineBreakMode = .byCharWrapping
        fromLabel.isSelectable = true
        fromLabel.maximumNumberOfLines = 0
        fromLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subjectLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .regular)
        subjectLabel.isSelectable = true
        subjectLabel.maximumNumberOfLines = 3
        subjectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 2

        // the header's lines wrap at the pane's width as it is now (a label keeps the width it first wrapped at), and
        // the sender's address moves beside or under the name
        view.onLayout = { [weak self] _ in
            guard let self else { return }
            let width = self.headerWidth
            guard width != self.senderWidth else { return }
            for label in [self.fromLabel, self.subjectLabel] + self.details.arrangedSubviews.compactMap({ $0 as? NSTextField }) {
                label.preferredMaxLayoutWidth = width
            }
            self.showSender()
        }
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
        header.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 16, right: 14)
        avatar.widthAnchor.constraint(equalToConstant: 34).isActive = true
        // the lines take the header's width (headerWidth), they do not hug their text
        lines.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -72).isActive = true
        // 16 points under the last line in every layout: a top-aligned stack does not hold its bottom inset by
        // itself, the header would end right under the Date line wherever nothing makes it taller
        header.bottomAnchor.constraint(greaterThanOrEqualTo: lines.bottomAnchor, constant: 16).isActive = true
        header.bottomAnchor.constraint(greaterThanOrEqualTo: avatar.bottomAnchor, constant: 16).isActive = true
        avatar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        header.setAccessibilityElement(true)
        header.setAccessibilityRole(.group)
        header.setAccessibilityName("Message header")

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
        attachmentsBar.setAccessibilityName("Attachments")

        modeSwitcher.target = self
        modeSwitcher.action = #selector(modeChanged)
        modeSwitcher.selectedSegment = 0
        modeSwitcher.setAccessibilityName("Show")
        modeSwitcher.setToolTip("The message as a reader sees it", forSegment: 0)
        modeSwitcher.setToolTip("The parts, header fields and BODYSTRUCTURE as IMAP describes them", forSegment: 1)
        modeSwitcher.setToolTip("The raw message as the server stores it", forSegment: 2)
        // the editor reads parts through the open message, and its selection marks the attachment in Message
        structure.loadPart = { [weak self] section, decoded, done in
            guard let self, let uid = self.uid else { return }
            self.owner?.call("messagePart", ["path": self.path, "uid": uid, "part": section, "decoded": decoded]) { reply in
                switch reply {
                case .success(let value): done(.success(value as? [String: Any] ?? [:]))
                case .failure(let error): done(.failure(error))
                }
            }
        }
        structure.onSelect = { [weak self] node in self?.markAttachment(node) }
        modeSwitcher.controlSize = .small
        actions.spacing = 0
        wrapLines.controlSize = .small
        wrapLines.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        wrapLines.state = .on
        wrapLines.toolTip = "Wrap long lines; a marker shows where a line goes on"
        // the sidecar wraps the lines or not: the source is asked for again
        wrapLines.onClick { [weak self] in
            self?.sourceOf = nil
            self?.loadMode()
        }
        for button in [expandButton, upButton, downButton] {
            button.bezelStyle = .texturedRounded
            button.showsBorderOnlyWhileMouseInside = true
            button.imagePosition = .imageOnly
        }
        expandButton.toolTip = "Focus on message"
        expandButton.onClick { [weak self] in self?.onFocus?() }
        upButton.toolTip = "Previous message (Up)"
        upButton.onClick { [weak self] in self?.onStep?(-1) }
        downButton.toolTip = "Next message (Down)"
        downButton.onClick { [weak self] in self?.onStep?(1) }
        backButton.bezelStyle = .texturedRounded
        backButton.showsBorderOnlyWhileMouseInside = true
        backButton.toolTip = "Back to the list (Esc)"
        backButton.onClick { [weak self] in self?.onBack?() }
        position.textColor = .secondaryLabelColor
        position.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        navigation.setViews([backButton, position, upButton, downButton], in: .leading)
        navigation.spacing = 4
        navigation.isHidden = true
        let trailing = NSStackView(views: [wrapLines, expandButton])
        modeTrailing = trailing
        trailing.setCustomSpacing(20, after: wrapLines)
        trailing.spacing = 4
        let bar = NSView()
        for item in [actions, modeSwitcher, trailing] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(item)
        }
        // the switcher is centered when there is room, else it keeps clear of the actions and the buttons at the end
        let centered = modeSwitcher.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
        centered.priority = NSLayoutConstraint.Priority(480)
        // the centering and the gaps give way below the hold of the list (495) and of a window resize (500): the bar
        // never makes the window or the reading pane wider, a narrower section changes the layout instead
        // (MessagesLayout)
        func gap(_ constraint: NSLayoutConstraint) -> NSLayoutConstraint {
            constraint.priority = NSLayoutConstraint.Priority(490)
            return constraint
        }
        NSLayoutConstraint.activate([
            actions.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
            actions.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            modeSwitcher.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            modeSwitcher.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            centered,
            gap(modeSwitcher.leadingAnchor.constraint(greaterThanOrEqualTo: actions.trailingAnchor, constant: 8)),
            gap(trailing.leadingAnchor.constraint(greaterThanOrEqualTo: modeSwitcher.trailingAnchor, constant: 8)),
            trailing.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -6),
            trailing.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        let modeLine = SeparatorLine()
        let barStack = NSStackView(views: [bar, modeLine])
        barStack.orientation = .vertical
        barStack.spacing = 0
        for item in [bar, modeLine] as [NSView] {
            item.widthAnchor.constraint(equalTo: barStack.widthAnchor).isActive = true
        }
        barStack.translatesAutoresizingMaskIntoConstraints = false
        modeBar.addSubview(barStack)
        NSLayoutConstraint.activate([
            barStack.topAnchor.constraint(equalTo: modeBar.topAnchor),
            barStack.leadingAnchor.constraint(equalTo: modeBar.leadingAnchor),
            barStack.trailingAnchor.constraint(equalTo: modeBar.trailingAnchor),
            barStack.bottomAnchor.constraint(equalTo: modeBar.bottomAnchor),
        ])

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

        for item in [modeBar, content, structure.view, sourcePreview.view, emptyLabel] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        // the message, its structure and its source take the same place under the switcher
        for item in [content, structure.view, sourcePreview.view] as [NSView] {
            NSLayoutConstraint.activate([
                item.topAnchor.constraint(equalTo: modeBar.bottomAnchor),
                item.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                item.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                item.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            modeBar.topAnchor.constraint(equalTo: view.topAnchor),
            modeBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            modeBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24),
        ])
    }

    /// Nothing open: the pane says how many messages are selected
    func showSelectionCount(_ count: Int) {
        selectionCount = count
        uid = nil
        message = [:]
        structureOf = nil
        sourceOf = nil
        emptyLabel.isHidden = false
        emptyLabel.stringValue = count > 1 ? "\(count) messages selected" : Words.noMessageSelected
        preview.clear()
        structure.show(nil)
        sourcePreview.clear()
        updateMode()
    }

    /// The message actions of the section, at the bar's leading edge after the way back of focus mode and of the
    /// narrow tier
    func setActions(_ buttons: [NSView]) {
        actions.setViews([navigation] + buttons, in: .leading)
        actions.setCustomSpacing(10, after: navigation)
    }

    /// The line over the bar: `back` is the way back ("‹ Inbox"), `position` the place in the list ("3 of 12") with
    /// the steps up and down; nil hides them
    func setNavigation(back: String?, position: String?, focus: Bool, canStep: (up: Bool, down: Bool)) {
        navigation.isHidden = back == nil
        // no step past the first or the last message
        upButton.isEnabled = canStep.up
        downButton.isEnabled = canStep.down
        backButton.title = back ?? ""
        self.position.stringValue = position ?? ""
        for item in [self.position, upButton, downButton] as [NSView] { item.isHidden = position == nil }
        expandButton.image = NSImage(systemSymbolName: focus ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                     accessibilityDescription: focus ? "Leave focus" : "Focus on message")
        expandButton.toolTip = focus ? "Leave focus (Esc)" : "Focus on message (\u{21E7}\u{2318}\u{21A9})"
    }

    /// Shows the message, its structure or its source, loading what the open message has not loaded yet
    func setMode(_ mode: ReaderMode) {
        self.mode = mode
        modeSwitcher.selectedSegment = mode.rawValue
        updateMode()
        loadMode()
    }

    @objc private func modeChanged() {
        setMode(ReaderMode(rawValue: modeSwitcher.selectedSegment) ?? .message)
    }

    /// The switcher shows while a message is open; Copy BODYSTRUCTURE while its structure shows
    private func updateMode() {
        let open = !message.isEmpty
        // several selected messages keep the bar for the actions that apply to them all (read, flag, move, delete);
        // the switcher and focus are for one open message
        modeBar.isHidden = !open && selectionCount < 2
        modeSwitcher.isHidden = !open
        modeTrailing?.isHidden = !open
        content.isHidden = !open || mode != .message
        structure.view.isHidden = !open || mode != .structure
        sourcePreview.view.isHidden = !open || mode != .source
        wrapLines.isHidden = mode != .source
    }

    private func loadMode() {
        guard let uid else { return }
        if mode == .structure {
            load("messageStructure", uid: uid, loaded: &structureOf) { [weak self] data in
                guard let self else { return }
                self.structure.show(data)
                if let pending = self.pendingAttachment {
                    self.pendingAttachment = nil
                    self.structure.selectAttachment(filename: pending.filename, type: pending.type)
                }
                self.updateMode()
            }
        }
        if mode == .source {
            // the sidecar's document: a line each in SF Mono (ui-monospace), numbered, wrapped as Wrap lines says
            load("messageSource", uid: uid, loaded: &sourceOf, ["wrap": wrapLines.state == .on]) { [weak self] data in
                self?.sourcePreview.show(data["sourceDocument"] as? String ?? "")
            }
        }
    }

    /// Asks the sidecar for the structure or the source of the open message, once a message: `loaded` remembers
    /// which one it was asked for, `show` gets the answer while that message is still open
    private func load(_ method: String, uid: Int, loaded: inout (String, Int)?, _ params: [String: Any] = [:],
                      show: @escaping ([String: Any]) -> Void) {
        let path = self.path
        guard loaded.map({ $0 != (path, uid) }) ?? true else { return }
        loaded = (path, uid)
        owner?.call(method, params.merging(["path": path, "uid": uid]) { $1 }) { [weak self] reply in
            guard let self, self.uid == uid, self.path == path else { return }
            guard case .success(let value) = reply, let data = value as? [String: Any] else {
                self.app.report(reply)
                return
            }
            show(data)
        }
    }

    /// The previews in the look of the app's setting
    func setAppearance(messagesAsSent: Bool) {
        preview.setAppearance(messagesAsSent: messagesAsSent)
        sourcePreview.setAppearance(messagesAsSent: messagesAsSent)
    }

    func clear() {
        showSelectionCount(0)
    }

    /// Opens a message, marked as read
    func open(path: String, uid: Int) {
        self.path = path
        self.uid = uid
        loadMode()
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
        updateMode()
        let name = message["fromName"] as? String ?? ""
        let address = message["fromAddress"] as? String ?? ""
        sender = (name, address)
        showSender()
        fromLabel.toolTip = message["from"] as? String
        avatar.initials = senderInitials(name: name, address: address)
        let subject = message["subject"] as? String ?? ""
        subjectLabel.stringValue = subject.isEmpty ? Words.noSubject : subject
        subjectLabel.textColor = subject.isEmpty ? .secondaryLabelColor : .labelColor

        var rows: [(String, String)] = []
        let to = addressList(message["toList"])
        rows.append(("To", to.isEmpty ? "(none)" : to))
        let cc = addressList(message["ccList"])
        if !cc.isEmpty { rows.append(("Cc", cc)) }
        let date = headerDateText((message["date"] as? String).flatMap(parseISODate))
        if !date.isEmpty { rows.append(("Date", date)) }
        // a message of the Outbox: its SMTP envelope and who logged in, as the sidecar words them
        for detail in message["details"] as? [[String: Any]] ?? [] {
            rows.append((detail["label"] as? String ?? "", detail["value"] as? String ?? ""))
        }
        details.setViews(rows.map(detailLine), in: .top)

        let attachments = message["attachments"] as? [[String: Any]] ?? []
        attachmentChips = attachments.enumerated().map { (attachmentButton($0.offset, $0.element), $0.element["filename"] as? String ?? "",
                                                          ($0.element["contentType"] as? String ?? "").lowercased()) }
        attachmentButtons.setViews(attachmentChips.map(\.button), in: .leading)
        attachmentsBar.isHidden = attachments.isEmpty

        remoteBar.isHidden = remoteImages || message["remoteImages"] as? Bool != true
        preview.show(message["previewHtml"] as? String ?? "", remoteImages: remoteImages)
    }

    /// the sender's name and address, put on one line or two as the width allows
    private var sender = (name: "", address: "")
    private var senderWidth: CGFloat = 0

    /// The sender: the address beside the name when both fit, on a line of its own when not, never cut off
    private func showSender() {
        let (name, address) = sender
        senderWidth = headerWidth
        let nameText = NSAttributedString(string: name.isEmpty ? (address.isEmpty ? "(no sender)" : address) : name,
                                          attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold), .foregroundColor: NSColor.labelColor])
        let text = NSMutableAttributedString(attributedString: nameText)
        if !name.isEmpty, !address.isEmpty {
            let addressText = NSAttributedString(string: address, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
            let fits = senderWidth <= 0 || nameText.size().width + 12 + addressText.size().width <= senderWidth
            text.append(NSAttributedString(string: fits ? "  " : "\n"))
            text.append(addressText)
        }
        fromLabel.attributedStringValue = text
    }

    /// The space between the header's last line and the line under the header, for the UI test
    var headerGap: CGFloat {
        guard let last = details.arrangedSubviews.last(where: { !$0.isHidden }), let header = details.superview?.superview else { return -1 }
        let lastBottom = header.convert(last.bounds, from: last)
        return header.isFlipped ? header.bounds.maxY - lastBottom.maxY : lastBottom.minY - header.bounds.minY
    }

    /// The width of the header's lines: the pane less the initials and the margins (InitialsView 34, gaps 14, 10, 14)
    private var headerWidth: CGFloat { max(0, view.bounds.width - 72) }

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
        label.preferredMaxLayoutWidth = headerWidth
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
        button.setAccessibilityName("Save \(name), \(size)")
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.onClick { [weak self] in self?.saveAttachment(index, name: name) }
        // the part of the attachment in Structure, from its menu
        let menu = NSMenu()
        menu.addItem(withTitle: "Save \(name)\u{2026}", action: nil, keyEquivalent: "").onSelect { [weak self] in self?.saveAttachment(index, name: name) }
        menu.addItem(withTitle: Words.showInStructure, action: nil, keyEquivalent: "").onSelect { [weak self] in
            self?.showInStructure(filename: name, type: (attachment["contentType"] as? String ?? "").lowercased())
        }
        button.menu = menu
        return button
    }

    /// the attachments' buttons with the file name and type that find their part in Structure
    private var attachmentChips: [(button: NSButton, filename: String, type: String)] = []
    /// an attachment chosen in Message whose part Structure selects once the structure is loaded
    private var pendingAttachment: (filename: String, type: String)?

    /// Shows Structure with the part of an attachment selected
    func showInStructure(filename: String, type: String) {
        if structureOf.map({ $0 == (path, uid ?? -1) }) == true {
            structure.selectAttachment(filename: filename, type: type)
        } else {
            pendingAttachment = (filename, type)
        }
        setMode(.structure)
    }

    /// The attachment of the part selected in Structure stands out in Message (its button in the accent color)
    private func markAttachment(_ node: StructureNode?) {
        for chip in attachmentChips {
            let marked = node.map { chip.filename == $0.filename && chip.type == $0.type } ?? false
            chip.button.bezelColor = marked ? .controlAccentColor : nil
        }
    }

    /// The attachment button marked for the part selected in Structure, for the UI test
    var markedAttachment: String? { attachmentChips.first { $0.button.bezelColor != nil }?.filename }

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

/// The sidecar's recipients (`[{ name, address }]`) as a header shows them: Name <address>, or the address alone
func addressList(_ list: Any?) -> String {
    (list as? [[String: Any]] ?? []).map { entry in
        let name = entry["name"] as? String ?? ""
        let address = entry["address"] as? String ?? ""
        return name.isEmpty ? address : address.isEmpty ? name : "\(name) <\(address)>"
    }.joined(separator: ", ")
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
/// A view in a rounded 6 point frame like a text field's, its border in the appearance's separator color
final class RoundedBezelView: NSView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }
}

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
        setAccessibilityName(text)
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
            field.setAccessibilityName(label)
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
        let note = NSTextField(wrappingLabelWithString: Words.composeNote)
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor

        body.font = .systemFont(ofSize: NSFont.systemFontSize)
        body.isRichText = false
        body.allowsUndo = true
        body.textContainerInset = NSSize(width: 4, height: 6)
        body.setAccessibilityName("Message text")
        let scroll = NSTextView.scrollableTextView()
        scroll.documentView = body
        body.isVerticallyResizable = true
        body.autoresizingMask = [.width]
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        // the rounded 6 point bezel of the fields above
        let bezel = RoundedBezelView(scroll)

        let cancel = NSButton(title: Words.cancel, target: nil, action: nil)
        cancel.keyEquivalent = "\u{1b}"
        cancel.onClick { [weak self] in self?.close() }
        addButton.keyEquivalent = "\r"
        addButton.keyEquivalentModifierMask = [.command]
        addButton.onClick { [weak self] in self?.add() }
        let buttons = NSStackView(views: [NSView(), cancel, addButton])
        buttons.spacing = 8

        // the body's label, as the fields above have theirs
        let bodyLabel = NSTextField(labelWithString: "Message text:")
        let stack = NSStackView(views: [heading, note, grid, bodyLabel, bezel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: heading)
        stack.setCustomSpacing(4, after: bodyLabel)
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
            bezel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            bezel.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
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
