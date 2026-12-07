// The content of the sections: the settings forms of the table, with the groups a section draws itself (custom in
// shell/settings.toml), and the restart bar that shows while the settings differ from the running ones.
import AppKit

/// The content of one section, rebuilt when it is shown; refreshed on every change of the app's state
@MainActor
final class SectionContent {
    let view = NSStackView()
    private var rows: [SettingRow] = []
    private var refreshers: [() -> Void] = []
    private unowned let app: AppController

    init(section: Section, app: AppController) {
        self.app = app
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 26
        guard let page = pages.first(where: { $0.section == section }) else {
            placeholder()
            return
        }
        for group in page.groups {
            let form = FormGroupView(title: group.title, description: group.description, accessory: accessory(group))
            if let custom = group.custom {
                build(custom, into: form)
            } else {
                for row in group.rows {
                    let setting = SettingRow(row, state: app.state) { [weak app] key, value in app?.edit(key, value) }
                    rows.append(setting)
                    form.add(setting.view)
                }
            }
            view.addArrangedSubview(form)
            form.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        }
    }

    private func placeholder() {
        let note = NSTextField(wrappingLabelWithString: Words.comingSoon)
        note.textColor = .tertiaryLabelColor
        view.addArrangedSubview(note)
    }

    func refresh() {
        rows.forEach { $0.refresh() }
        refreshers.forEach { $0() }
    }

    // MARK: custom groups

    private func accessory(_ group: RowGroup) -> NSView? {
        switch group.custom {
        case "client_settings":
            let button = NSButton(title: Words.copyAll, target: nil, action: nil)
            button.bezelStyle = .push
            button.controlSize = .small
            button.onClick { [weak app] in
                guard let text = app?.overview?["text"] as? String else { return }
                copy(text)
                button.flash(Words.copied, restore: Words.copyAll)
            }
            return button
        default:
            return nil
        }
    }

    private func build(_ custom: String, into form: FormGroupView) {
        switch custom {
        case "status": statusGroup(form)
        case "client_settings": clientSettingsGroup(form)
        default: form.add(RowView(title: Words.comingSoon, description: nil, control: nil))
        }
    }

    /// The server's state and where it listens, one row a service, with Start, Stop or Restart
    private func statusGroup(_ form: FormGroupView) {
        let button = NSButton(title: Words.start, target: nil, action: nil)
        button.bezelStyle = .push
        button.keyEquivalent = ""
        let head = RowView(title: "", description: nil, control: button)
        head.titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
        form.add(head)
        button.onClick { [weak app] in
            guard let app else { return }
            app.run(app.state.server == .running ? .stopServer : .startServer)
        }
        var serviceRows: [NSView] = []
        refreshers.append { [weak app, weak form] in
            guard let app, let form else { return }
            let state = app.state
            head.titleLabel.stringValue = state.server.label
            if case .failed(let error) = state.server {
                head.descriptionLabel?.stringValue = error
            }
            button.title = state.server == .running ? Words.stop : Words.start
            button.isEnabled = state.server != .starting
            let services = app.overview?["services"] as? [[String: Any]] ?? []
            serviceRows.forEach { $0.removeFromSuperview() }
            serviceRows = []
            for service in services {
                let detail = service["detail"] as? String ?? ""
                let address = NSTextField(labelWithString: service["address"] as? String ?? "")
                address.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                address.isSelectable = true
                address.textColor = state.server == .running ? .labelColor : .secondaryLabelColor
                let row = RowView(title: service["name"] as? String ?? "", description: detail.isEmpty ? nil : detail, control: address)
                form.add(row)
                serviceRows.append(row)
                if let line = form.box.arrangedSubviews.dropLast().last, line is SeparatorLine { serviceRows.append(line) }
            }
        }
    }

    /// What to enter in an email client, a row a value with its own Copy button
    private func clientSettingsGroup(_ form: FormGroupView) {
        var built: [NSView] = []
        refreshers.append { [weak app, weak form] in
            guard let app, let form else { return }
            built.forEach { $0.removeFromSuperview() }
            built = []
            let groups = app.overview?["clientSettings"] as? [[String: Any]] ?? []
            for group in groups {
                let heading = RowView(title: group["title"] as? String ?? "", description: nil, control: nil)
                heading.titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                heading.titleLabel.textColor = .secondaryLabelColor
                form.add(heading)
                built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
                for row in group["rows"] as? [[String: String]] ?? [] {
                    let value = row["value"] ?? ""
                    let text = NSTextField(labelWithString: value)
                    text.isSelectable = true
                    text.lineBreakMode = .byTruncatingMiddle
                    let copyButton = NSButton(title: Words.copy, target: nil, action: nil)
                    copyButton.bezelStyle = .push
                    copyButton.controlSize = .small
                    copyButton.setAccessibilityLabel("\(Words.copy) \(row["label"] ?? "")")
                    copyButton.onClick {
                        copy(value)
                        copyButton.flash(Words.copied, restore: Words.copy)
                    }
                    let control = NSStackView(views: [text, copyButton])
                    control.spacing = 10
                    form.add(RowView(title: row["label"] ?? "", description: nil, control: control))
                    built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
                }
            }
        }
    }
}

/// Puts text on the clipboard
@MainActor
func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// The bar over every section while the settings differ from the running ones: Restart applies them, Discard drops them
@MainActor
final class RestartBar: NSView {
    init(app: AppController) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let icon = NSImageView(image: NSImage(systemSymbolName: "arrow.clockwise.circle.fill", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        let text = NSTextField(wrappingLabelWithString: Words.restartBar)
        let discard = NSButton(title: Words.discard, target: nil, action: nil)
        let restart = NSButton(title: Words.restart, target: nil, action: nil)
        restart.keyEquivalent = "\r"
        discard.onClick { [weak app] in app?.discardChanges() }
        restart.onClick { [weak app] in app?.run(.restartServer) }
        let stack = NSStackView(views: [icon, text, discard, restart])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(Words.restartBar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        }
    }
}

/// The target of a button's closure, kept alive by the button
private final class ClickHandler: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }
}

private var clickHandlerKey: UInt8 = 0

extension NSButton {
    /// Runs a closure when the button is clicked; the closure lives as long as the button
    func onClick(_ handler: @escaping () -> Void) {
        let target = ClickHandler(handler)
        objc_setAssociatedObject(self, &clickHandlerKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        self.target = target
        action = #selector(ClickHandler.run)
    }

    /// Shows other words for a moment, Copied after Copy
    func flash(_ words: String, restore: String) {
        title = words
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.title = restore
        }
    }
}
