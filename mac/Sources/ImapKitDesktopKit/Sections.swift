// The content of the sections: the settings forms of the table, with the groups a section draws itself (custom in
// shell/settings.toml), and the restart bar that shows while the settings differ from the running ones.
import AppKit

/// The content of one section, rebuilt when it is shown; refreshed on every change of the app's state
@MainActor
final class SectionContent: NSObject {
    let view = NSStackView()
    private var rows: [SettingRow] = []
    private var refreshers: [() -> Void] = []
    private unowned let app: AppController

    init(section: Section, app: AppController) {
        self.app = app
        super.init()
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
        case "extensions":
            return extensionsAccessory()
        case "client_settings":
            let button = NSButton(title: Words.copyAll, target: nil, action: nil)
            button.bezelStyle = .push
            button.controlSize = .small
            button.onClick { [weak app] in
                guard let text = app?.overview?["text"] as? String else { return }
                copyToClipboard(text)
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
        case "extensions": extensionsGroup(form)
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

    // MARK: Extensions

    private var extensionsFilter = ""
    private var extensionsData: [String: Any]?

    /// The plugins of the draft
    private var plugins: [String] { app.state.value("plugins") as? [String] ?? [] }

    /// A search field and the presets, over the extensions
    private func extensionsAccessory() -> NSView {
        let search = NSSearchField()
        search.placeholderString = Words.search
        search.widthAnchor.constraint(equalToConstant: 200).isActive = true
        search.sendsSearchStringImmediately = true
        let presets = NSPopUpButton(frame: .zero, pullsDown: true)
        presets.addItem(withTitle: "Presets")
        presets.target = self
        presets.action = #selector(applyPreset(_:))
        presets.setAccessibilityLabel("Presets")
        let defaults = NSButton(title: Words.restoreDefaults, target: nil, action: nil)
        defaults.bezelStyle = .push
        defaults.onClick { [weak self] in self?.applyPlugins(nil) }
        search.target = self
        search.action = #selector(filterExtensions(_:))
        extensionsPresets = presets
        let stack = NSStackView(views: [search, presets, defaults])
        stack.spacing = 8
        return stack
    }

    private weak var extensionsPresets: NSPopUpButton?

    @objc private func filterExtensions(_ sender: NSSearchField) {
        extensionsFilter = sender.stringValue.lowercased()
        refreshers.forEach { $0() }
    }

    @objc private func applyPreset(_ sender: NSPopUpButton) {
        guard let preset = sender.selectedItem?.representedObject as? [String] else { return }
        applyPlugins(preset)
    }

    /// Sets the draft's plugins, nil for the defaults
    private func applyPlugins(_ names: [String]?) {
        app.edit("plugins", names ?? (app.state.defaults["plugins"] as? [String] ?? []))
    }

    /// The extensions in their groups, a switch each, with what loads them and what they conflict with
    private func extensionsGroup(_ form: FormGroupView) {
        var built: [NSView] = []
        var requested: [String]?
        refreshers.append { [weak self, weak form] in
            guard let self, let form else { return }
            let selection = self.plugins
            if requested != selection {
                requested = selection
                self.app.sidecar.send("extensions", ["plugins": selection]) { [weak self] reply in
                    guard let self, case .success(let value) = reply else { return }
                    self.extensionsData = value as? [String: Any]
                    self.refreshers.forEach { $0() }
                }
            }
            guard let data = self.extensionsData else { return }
            if let presets = self.extensionsPresets, presets.numberOfItems == 1 {
                for preset in data["presets"] as? [[String: Any]] ?? [] {
                    presets.addItem(withTitle: preset["label"] as? String ?? "")
                    presets.lastItem?.toolTip = preset["description"] as? String
                    presets.lastItem?.representedObject = preset["extensions"]
                }
            }
            built.forEach { $0.removeFromSuperview() }
            built = []
            let filter = self.extensionsFilter
            for group in data["groups"] as? [[String: Any]] ?? [] {
                let extensions = (group["extensions"] as? [[String: Any]] ?? []).filter { extensionInfo in
                    filter.isEmpty || ["label", "name", "summary", "help"].contains { (extensionInfo[$0] as? String ?? "").lowercased().contains(filter) }
                }
                guard !extensions.isEmpty else { continue }
                let heading = RowView(title: group["title"] as? String ?? "", description: nil, control: nil)
                heading.titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                heading.titleLabel.textColor = .secondaryLabelColor
                form.add(heading)
                built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
                for extensionInfo in extensions {
                    form.add(self.extensionRow(extensionInfo))
                    built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
                }
            }
            if built.isEmpty {
                form.add(RowView(title: "No extension matches \u{201C}\(filter)\u{201D}.", description: nil, control: nil))
                built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
            }
        }
    }

    private func extensionRow(_ info: [String: Any]) -> NSView {
        let name = info["name"] as? String ?? ""
        let label = info["label"] as? String ?? name
        let selected = info["selected"] as? Bool ?? false
        var lines = [info["summary"] as? String ?? ""]
        if let loadedBy = info["loadedBy"] as? String { lines.append("Loaded by \(loadedBy).") }
        if let other = info["conflictsWith"] as? String { lines.append("Can not run together with \(other), the server refuses to start.") }
        let toggle = NSSwitch()
        toggle.state = selected || info["loadedBy"] is String ? .on : .off
        // an extension another one loads is on while that one is
        toggle.isEnabled = !(info["loadedBy"] is String)
        toggle.setAccessibilityLabel(label)
        let help = NSButton(image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: "About \(label)") ?? NSImage(), target: nil, action: nil)
        help.isBordered = false
        help.toolTip = info["help"] as? String
        if let link = info["url"] as? String, let url = URL(string: link) {
            help.onClick { NSWorkspace.shared.open(url) }
        }
        toggle.target = self
        toggle.action = #selector(toggleExtension(_:))
        toggle.identifier = NSUserInterfaceItemIdentifier(name)
        let controls = NSStackView(views: [help, toggle])
        controls.spacing = 10
        let title = info["rfc"] as? String != nil ? "\(label)  \u{00B7}  RFC \(info["rfc"] as! String)" : label
        let row = RowView(title: title, description: lines.joined(separator: " "), control: controls)
        if info["conflictsWith"] is String { row.descriptionLabel?.textColor = .systemRed }
        return row
    }

    @objc private func toggleExtension(_ sender: NSSwitch) {
        guard let name = sender.identifier?.rawValue else { return }
        var names = plugins.filter { $0 != name }
        if sender.state == .on { names.append(name) }
        app.edit("plugins", names)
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
                        copyToClipboard(value)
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
func copyToClipboard(_ text: String) {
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
