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
        // every section of the table has a page; Connections, Messages and Client fill the area themselves
        guard let page = pages.first(where: { $0.section == section }) else { return }
        for group in page.groups {
            // the search of Extensions takes the heading's place (the section's title says it already)
            let form = FormGroupView(
                title: group.title, description: group.description, accessory: accessory(group), accessoryFills: group.custom == "extensions")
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

    func refresh() {
        rows.forEach { $0.refresh() }
        refreshers.forEach { $0() }
    }

    // MARK: custom groups

    private func accessory(_ group: RowGroup) -> NSView? {
        switch group.custom {
        case "extensions":
            return extensionsAccessory()
        case "rejected_recipients":
            return button(Words.add) { [weak self] in self?.editRejected(nil) }
        case "oauth_clients":
            return button(Words.add) { [weak self] in self?.editClient(nil) }
        case "script":
            let load = button("Load\u{2026}") { [weak self] in self?.loadScript() }
            let clear = button("Clear") { [weak self] in self?.app.edit("script", []) }
            // nothing to clear without rules
            refreshers.append { [weak self, weak clear] in clear?.isEnabled = !(self?.items("script").isEmpty ?? true) }
            let reference = button(Words.ruleReference) { NSWorkspace.shared.open(URL(string: Words.ruleReferenceUrl)!) }
            let stack = NSStackView(views: [reference, clear, load])
            stack.spacing = 8
            return stack
        case "oauth_tokens":
            let expire = button("Expire access tokens") { [weak self] in self?.oauthCall("oauthExpire", [:]) }
            let revoke = button("Revoke all") { [weak self] in self?.oauthCall("oauthRevoke", [:]) }
            let stack = NSStackView(views: [expire, revoke])
            stack.spacing = 8
            return stack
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
        case "client_settings": clientSettingsGroup(form)
        case "extensions": extensionsGroup(form)
        case "quirks": quirksGroup(form)
        case "script": scriptGroup(form)
        case "rejected_recipients": rejectedGroup(form)
        case "oauth_queue": oauthQueueGroup(form)
        case "oauth_clients": oauthClientsGroup(form)
        case "oauth_tokens": oauthTokensGroup(form)
        case "rest_address": restAddressGroup(form)
        case "rest_reference": restReferenceGroup(form)
        default: assertionFailure("shell/settings.toml has a custom group the Mac does not draw: \(custom)")
        }
    }

    // MARK: Lists

    private func button(_ title: String, _ handler: @escaping () -> Void) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .push
        button.onClick(handler)
        return button
    }

    /// A row of a list: its title, a line under it and its buttons
    private func itemRow(_ title: String, _ detail: String?, buttons: [NSButton]) -> RowView {
        let stack = NSStackView(views: buttons)
        stack.spacing = 8
        return RowView(title: title, description: detail, control: buttons.isEmpty ? nil : stack)
    }

    /// A group whose rows are rebuilt from a list when its `signature` (what the rows show) changed; `empty` says what
    /// the list is for when it has none
    private func listGroup(_ form: FormGroupView, empty: String, signature: @escaping () -> Any?, rows: @escaping () -> [RowView]) {
        var built: [NSView] = []
        var shown: String?
        refreshers.append { [weak form] in
            guard let form else { return }
            let now = fingerprint(signature())
            guard now != shown else { return }
            shown = now
            built.forEach { $0.removeFromSuperview() }
            built = []
            var made = rows()
            if made.isEmpty {
                let note = RowView(title: empty, description: nil, control: nil)
                note.titleLabel.textColor = .secondaryLabelColor
                made = [note]
            }
            for row in made {
                form.add(row)
                built.append(contentsOf: form.box.arrangedSubviews.suffix(2))
            }
        }
    }

    /// The draft's list at a key, as dictionaries
    private func items(_ key: String) -> [[String: Any]] { app.state.value(key) as? [[String: Any]] ?? [] }

    private func setItems(_ key: String, _ items: [[String: Any]]) { app.edit(key, items) }

    /// A sheet of fields over the main window (NSWindow.editSheet) whose values apply once it closed
    private func editSheet(
        title: String, primary: String = "OK", fields: [(String, String, [Choice]?, Bool)], values: [String: Any],
        ready: (([String: Any]) -> Bool)? = nil, check: @escaping ([String: Any]) -> String?, done: @escaping ([String: Any]) -> Void
    ) {
        app.mainWindow.window?.editSheet(title: title, primary: primary, fields: fields, values: values, ready: ready, check: check) { values, finish in
            finish(nil)
            done(values)
        }
    }

    // MARK: Faults

    private func quirksGroup(_ form: FormGroupView) {
        listGroup(
            form, empty: "ImapKit has no quirk presets.",
            signature: { [weak self] in self?.app.state.value("quirks") }
        ) { [weak self] in
            guard let self else { return [] }
            let selected = Set(self.app.state.value("quirks") as? [String] ?? [])
            return self.app.state.quirks.map { quirk in
                let name = quirk["name"] as? String ?? ""
                let title = quirk["title"] as? String ?? name
                let toggle = SettingRow.switchControl()
                toggle.state = selected.contains(name) ? .on : .off
                toggle.setAccessibilityName(title)
                toggle.identifier = NSUserInterfaceItemIdentifier(name)
                toggle.target = self
                toggle.action = #selector(self.toggleQuirk(_:))
                let row = RowView(title: title, description: "", control: toggle)
                // the preset's name, as the quirks option of ImapKit takes it, leads its description
                let size = NSFont.smallSystemFontSize
                let text = NSMutableAttributedString(
                    string: name,
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
                text.append(
                    NSAttributedString(
                        string: "  " + (quirk["description"] as? String ?? ""),
                        attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]))
                row.descriptionLabel?.attributedStringValue = text
                return row
            }
        }
    }

    @objc private func toggleQuirk(_ sender: NSSwitch) {
        guard let name = sender.identifier?.rawValue else { return }
        var names = (app.state.value("quirks") as? [String] ?? []).filter { $0 != name }
        if sender.state == .on { names.append(name) }
        app.edit("quirks", names)
    }

    private func scriptGroup(_ form: FormGroupView) {
        listGroup(form, empty: Words.scriptEmpty, signature: { [weak self] in self?.items("script") }) { [weak self] in
            guard let self else { return [] }
            return self.items("script").enumerated().map { index, rule in
                let on = rule["on"] as? String ?? "command"
                let match = rule["match"].map { "\($0)" } ?? "everything"
                let effects = rule.keys.filter { !["on", "match"].contains($0) }.sorted().map { "\($0) \(rule[$0].map { "\($0)" } ?? "")" }
                let remove = self.button(Words.remove) { [weak self] in
                    guard let self else { return }
                    var rules = self.items("script")
                    rules.remove(at: index)
                    self.setItems("script", rules)
                }
                return self.itemRow("On \(on) matching \(match)", effects.joined(separator: ", "), buttons: [remove])
            }
        }
    }

    private func loadScript() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.sidecar.send("readScript", ["file": url.path]) { [weak self] reply in
            switch reply {
            case .success(let rules): self?.app.edit("script", rules as? [Any] ?? [])
            case .failure(let error): self?.app.report(.failure(error))
            }
        }
    }

    // MARK: SMTP

    private func rejectedGroup(_ form: FormGroupView) {
        listGroup(
            form, empty: "No rejected recipients, every address is accepted. Add one to refuse it.",
            signature: { [weak self] in self?.items("smtp.rejectRecipients") }
        ) { [weak self] in
            guard let self else { return [] }
            return self.items("smtp.rejectRecipients").enumerated().map { index, row in
                let address = row["address"] as? String ?? ""
                let code = "\(row["code"].map { "\($0)" } ?? "550")"
                let edit = self.button(Words.edit) { [weak self] in self?.editRejected(index) }
                let remove = self.button(Words.remove) { [weak self] in
                    guard let self else { return }
                    var rows = self.items("smtp.rejectRecipients")
                    rows.remove(at: index)
                    self.setItems("smtp.rejectRecipients", rows)
                }
                return self.itemRow(address, "\(code) \(row["message"] as? String ?? "")", buttons: [edit, remove])
            }
        }
    }

    private func editRejected(_ index: Int?) {
        let rows = items("smtp.rejectRecipients")
        var current = index.map { rows[$0] } ?? ["code": "550", "message": "No such user"]
        current["code"] = current["code"].map { "\($0)" } ?? "550"
        editSheet(
            title: index == nil ? "Reject a recipient" : "Edit rejected recipient", primary: index == nil ? Words.addItem : Words.saveItem,
            fields: [("Address", "address", nil, false), ("Reply code", "code", nil, false), ("Reply text", "message", nil, false)],
            values: current,
            // the address is required: the button waits for it
            ready: { !($0["address"] as? String ?? "").isEmpty },
            check: { values in
                if (values["address"] as? String ?? "").isEmpty { return Words.addressMissing }
                guard let code = Int(values["code"] as? String ?? ""), (400...599).contains(code) else { return Words.replyCode }
                return nil
            }
        ) { [weak self] values in
            guard let self else { return }
            var rows = self.items("smtp.rejectRecipients")
            let row: [String: Any] = [
                "address": values["address"] ?? "", "code": Int(values["code"] as? String ?? "") ?? 550, "message": values["message"] ?? "",
            ]
            if let index { rows[index] = row } else { rows.append(row) }
            self.setItems("smtp.rejectRecipients", rows)
        }
    }

    // MARK: OAuth

    private var oauth: [String: Any]?

    private func oauthCall(_ method: String, _ params: [String: Any]) {
        app.sidecar.send(method, params) { [weak self] reply in
            if case .failure = reply { self?.app.report(reply) }
            self?.reloadOAuth()
        }
    }

    private func reloadOAuth(then: (() -> Void)? = nil) {
        app.sidecar.send("oauthView") { [weak self] reply in
            guard let self else { return }
            guard case .success(let value) = reply else {
                // a form that waits for the answer says why it does not open
                if then != nil { self.app.report(reply) }
                return
            }
            self.oauth = value as? [String: Any]
            self.refreshers.forEach { $0() }
            then?()
        }
    }

    private func oauthQueueGroup(_ form: FormGroupView) {
        reloadOAuth()
        let popup = NSPopUpButton()
        popup.setAccessibilityName("Outcome of the next sign-in")
        let queue = button("Queue") { [weak self, weak popup] in
            guard let self, let popup, let outcomes = self.oauth?["outcomes"] as? [[String: String]], popup.indexOfSelectedItem >= 0 else { return }
            self.oauthCall("oauthQueue", ["decision": outcomes[popup.indexOfSelectedItem]["value"] ?? "deny"])
        }
        let controls = NSStackView(views: [popup, queue])
        controls.spacing = 8
        let head = RowView(title: "Outcome", description: nil, control: controls)
        form.add(head)
        refreshers.append { [weak self] in
            guard let self else { return }
            let running = self.oauth?["running"] as? Bool ?? false
            if popup.numberOfItems == 0, let outcomes = self.oauth?["outcomes"] as? [[String: String]] {
                outcomes.forEach { popup.addItem(withTitle: $0["label"] ?? "") }
            }
            popup.isEnabled = running
            queue.isEnabled = running
            // the title grays out with its controls, as a row that depends on a switch does
            head.titleLabel.textColor = running ? .labelColor : .tertiaryLabelColor
        }
        listGroup(
            form, empty: "Nothing queued, sign-ins go as set above.",
            signature: { [weak self] in [self?.oauth?["running"] ?? false, self?.oauth?["queued"] ?? []] }
        ) { [weak self] in
            guard let self else { return [] }
            if self.oauth?["running"] as? Bool != true {
                let note = RowView(title: Words.oauthQueueOff, description: nil, control: nil)
                note.titleLabel.textColor = .secondaryLabelColor
                return [note]
            }
            let queued = self.oauth?["queued"] as? [String] ?? []
            guard !queued.isEmpty else { return [] }
            let clear = self.button("Clear") { [weak self] in self?.oauthCall("oauthClearQueue", [:]) }
            return queued.enumerated().map { index, label in self.itemRow("\(index + 1). \(label)", nil, buttons: index == 0 ? [clear] : []) }
        }
    }

    private func oauthClientsGroup(_ form: FormGroupView) {
        listGroup(form, empty: "No clients.", signature: { [weak self] in [self?.items("oauth.clients") ?? [], self?.oauth?["consents"] ?? []] }) {
            [weak self] in
            guard let self else { return [] }
            let consents = self.oauth?["consents"] as? [[String: String]] ?? []
            return self.items("oauth.clients").enumerated().map { index, client in
                let consent = client["consent"] as? String ?? "default"
                let label = consents.first { $0["value"] == consent }?["label"] ?? consent
                let uris = client["redirectUris"] as? String ?? ""
                let edit = self.button(Words.edit) { [weak self] in self?.editClient(index) }
                let remove = self.button(Words.remove) { [weak self] in
                    guard let self else { return }
                    var clients = self.items("oauth.clients")
                    clients.remove(at: index)
                    self.setItems("oauth.clients", clients)
                }
                let detail = [client["name"] as? String ?? "", "Sign-in: \(label)", uris.isEmpty ? "" : "Redirects \(uris)"].filter { !$0.isEmpty }.joined(
                    separator: "  \u{00B7}  ")
                return self.itemRow(client["id"] as? String ?? "", detail, buttons: [edit, remove])
            }
        }
    }

    private func editClient(_ index: Int?) {
        // the Sign-in choices come with the OAuth answer: opened before it is in (right after the section shows), the
        // form waits for it, so the choice is never empty
        guard let consentList = oauth?["consents"] as? [[String: String]], !consentList.isEmpty else {
            return reloadOAuth { [weak self] in
                guard let self, (self.oauth?["consents"] as? [[String: String]])?.isEmpty == false else { return }
                self.editClient(index)
            }
        }
        let clients = items("oauth.clients")
        let consents = consentList.map { Choice(value: $0["value"] ?? "", label: $0["label"] ?? "") }
        editSheet(
            title: index == nil ? "Add client" : "Edit client", primary: index == nil ? Words.addItem : Words.saveItem,
            fields: [
                ("Client ID", "id", nil, false), ("Name", "name", nil, false), ("Redirect URIs", "redirectUris", nil, false),
                ("Sign-in", "consent", consents, false),
            ],
            values: index.map { clients[$0] } ?? ["consent": "default"],
            // the client ID is required: the button waits for it
            ready: { !($0["id"] as? String ?? "").isEmpty },
            check: { values in
                let id = values["id"] as? String ?? ""
                if id.isEmpty { return Words.clientIdMissing }
                if clients.enumerated().contains(where: { $0.offset != index && $0.element["id"] as? String == id }) {
                    return Words.clientExists.replacingOccurrences(of: "{id}", with: id)
                }
                return nil
            }
        ) { [weak self] values in
            guard let self else { return }
            var clients = self.items("oauth.clients")
            let client: [String: Any] = [
                "id": values["id"] ?? "", "name": values["name"] ?? "", "redirectUris": values["redirectUris"] ?? "", "consent": values["consent"] ?? "default",
            ]
            if let index { clients[index] = client } else { clients.append(client) }
            self.setItems("oauth.clients", clients)
        }
    }

    private func oauthTokensGroup(_ form: FormGroupView) {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        listGroup(form, empty: Words.tokensEmpty, signature: { [weak self] in self?.oauth?["tokens"] }) { [weak self] in
            guard let self else { return [] }
            return (self.oauth?["tokens"] as? [[String: Any]] ?? []).map { token in
                let state = token["state"] as? String ?? "valid"
                var detail = token["detail"] as? String ?? ""
                if state == "valid", let expires = (token["expiresAt"] as? String).flatMap(parseISODate) {
                    detail += ", valid until \(formatter.string(from: expires))"
                } else if state != "valid" {
                    detail += ", \(state)"
                }
                let revoke = self.button("Revoke") { [weak self] in self?.oauthCall("oauthRevoke", ["token": token["token"] ?? ""]) }
                revoke.isEnabled = state != "revoked"
                return self.itemRow(token["title"] as? String ?? "", detail, buttons: [revoke])
            }
        }
    }

    // MARK: REST API

    private func restAddressGroup(_ form: FormGroupView) {
        listGroup(form, empty: Words.restAddressOff, signature: { [weak self] in self?.restAddress }) { [weak self] in
            guard let self, let address = self.restAddress else { return [] }
            let copy = self.button(Words.copy) { copyToClipboard(address) }
            return [self.itemRow(address, "Requests from other computers need the token.", buttons: [copy])]
        }
    }

    /// The address the REST API listens on (the status has it only then), nil while it does not
    private var restAddress: String? {
        guard let url = app.state.status["restUrl"] as? String, !url.isEmpty else { return nil }
        return url
    }

    /// The reference of the REST API on imapkit.com, and the OpenAPI document of the server while the REST API listens:
    /// a row each with what it opens, or why it can not, under its title
    private func restReferenceGroup(_ form: FormGroupView) {
        func row(_ title: String, _ open: @escaping () -> Void) -> (RowView, NSButton) {
            let button = NSButton(
                image: NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: "Open \(title)") ?? NSImage(),
                target: nil, action: nil)
            button.isBordered = false
            button.imageScaling = .scaleProportionallyUpOrDown
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            button.contentTintColor = .controlAccentColor
            button.toolTip = "Open \(title)"
            button.onClick(open)
            let view = RowView(title: title, description: "", control: button)
            form.add(view)
            return (view, button)
        }
        let (reference, _) = row(Words.apiReference) { NSWorkspace.shared.open(URL(string: Words.apiReferenceUrl)!) }
        reference.descriptionLabel?.stringValue = Words.apiReferenceUrl
        let (openapi, button) = row(Words.openapiDocument) { [weak self] in
            guard let url = self?.openapiURL else { return }
            NSWorkspace.shared.open(url)
        }
        refreshers.append { [weak self, weak openapi] in
            guard let self, let openapi else { return }
            let url = self.openapiURL
            button.isEnabled = url != nil
            button.contentTintColor = url != nil ? .controlAccentColor : .tertiaryLabelColor
            openapi.titleLabel.textColor = url != nil ? .labelColor : .tertiaryLabelColor
            openapi.descriptionLabel?.stringValue = url?.absoluteString ?? Words.openapiOff
        }
    }

    /// The OpenAPI document of the REST API, nil while it does not listen (the status has its URL only then)
    private var openapiURL: URL? {
        guard let base = restAddress else { return nil }
        return URL(string: (base.hasSuffix("/") ? base : base + "/") + "openapi.json")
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
        search.setAccessibilityName("Search extensions")
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.sendsSearchStringImmediately = true
        let presets = NSPopUpButton(frame: .zero, pullsDown: true)
        presets.addItem(withTitle: "Presets")
        presets.target = self
        presets.action = #selector(applyPreset(_:))
        presets.setAccessibilityName("Presets")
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

    /// The extensions in their groups, each group a box of its own under its heading, a switch an extension, with
    /// what loads it and what it conflicts with
    private func extensionsGroup(_ form: FormGroupView) {
        // the group of the table holds the search and the presets; the boxes are the extensions' groups
        form.box.isHidden = true
        let categories = NSStackView()
        categories.orientation = .vertical
        categories.alignment = .leading
        categories.spacing = 26
        form.addArrangedSubview(categories)
        // the hidden box leaves the stack, the boxes start under the heading
        form.setCustomSpacing(18, after: form.arrangedSubviews[0])
        categories.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        // the boxes are built when the filter or the catalog changes; a changed selection updates the switches and
        // the notes of the rows in place
        var requested: [String]?
        var built: String?
        var shown: [String: (row: RowView, toggle: NSSwitch)] = [:]
        refreshers.append { [weak self] in
            guard let self else { return }
            if requested != self.plugins {
                requested = self.plugins
                self.extensionsRequest.run { [weak self] done in
                    guard let self else { return done() }
                    self.app.sidecar.send("extensions", ["plugins": self.plugins]) { [weak self] reply in
                        if let self, case .success(let value) = reply {
                            self.extensionsData = value as? [String: Any]
                            self.refreshers.forEach { $0() }
                        }
                        done()
                    }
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
            let filter = self.extensionsFilter
            let groups = (data["groups"] as? [[String: Any]] ?? []).map { group in
                (
                    title: group["title"] as? String ?? "",
                    extensions: (group["extensions"] as? [[String: Any]] ?? []).filter { info in
                        filter.isEmpty || (info["search"] as? String ?? "").contains(filter)
                    }
                )
            }.filter { !$0.extensions.isEmpty }
            let layout = fingerprint([filter, groups.map { [$0.title] + $0.extensions.map { $0["name"] as? String ?? "" } }])
            if layout != built {
                built = layout
                shown = [:]
                categories.arrangedSubviews.forEach { $0.removeFromSuperview() }
                for group in groups {
                    let box = FormGroupView(title: group.title, description: nil)
                    for info in group.extensions {
                        let made = self.extensionRow(info)
                        shown[info["name"] as? String ?? ""] = made
                        box.add(made.row)
                    }
                    categories.addArrangedSubview(box)
                    box.widthAnchor.constraint(equalTo: categories.widthAnchor).isActive = true
                }
                if groups.isEmpty {
                    let note = NSTextField(wrappingLabelWithString: "No extension matches \u{201C}\(filter)\u{201D}.")
                    note.textColor = .secondaryLabelColor
                    categories.addArrangedSubview(note)
                }
            }
            for info in groups.flatMap(\.extensions) {
                guard let row = shown[info["name"] as? String ?? ""] else { continue }
                self.update(row.row, row.toggle, info)
            }
        }
    }

    private let extensionsRequest = SingleRequest()

    /// A row of an extension: its name and RFC, a help button and its switch; `update` fills in what the selection
    /// changes
    private func extensionRow(_ info: [String: Any]) -> (row: RowView, toggle: NSSwitch) {
        let name = info["name"] as? String ?? ""
        let label = info["label"] as? String ?? name
        let toggle = SettingRow.switchControl()
        toggle.setAccessibilityName(label)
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
        let title = (info["rfc"] as? String).map { "\(label)  \u{00B7}  RFC \($0)" } ?? label
        let row = RowView(title: title, description: "", control: controls)
        update(row, toggle, info)
        return (row, toggle)
    }

    /// The switch and the line under an extension: its summary, then the sidecar's note (what loads it, what it
    /// conflicts with)
    private func update(_ row: RowView, _ toggle: NSSwitch, _ info: [String: Any]) {
        let loaded = info["loadedBy"] is String
        toggle.state = (info["selected"] as? Bool ?? false) || loaded ? .on : .off
        // an extension another one loads is on while that one is
        toggle.isEnabled = !loaded
        row.descriptionLabel?.stringValue = [info["summary"] as? String, info["note"] as? String].compactMap { $0 }.joined(separator: " ")
        row.descriptionLabel?.textColor = info["conflictsWith"] is String ? .systemRed : .secondaryLabelColor
    }

    @objc private func toggleExtension(_ sender: NSSwitch) {
        guard let name = sender.identifier?.rawValue else { return }
        var names = plugins.filter { $0 != name }
        if sender.state == .on { names.append(name) }
        app.edit("plugins", names)
    }

    /// What to enter in an email client: a box for each group under its heading, as System Settings groups its
    /// rows, a row a value with its own Copy button (a note has none). A value the restart changes shows the new one
    /// under the row's title; a group that only comes with the restart says so under its heading
    private func clientSettingsGroup(_ form: FormGroupView) {
        form.box.isHidden = true
        let boxes = NSStackView()
        boxes.orientation = .vertical
        boxes.alignment = .leading
        boxes.spacing = 18
        form.addArrangedSubview(boxes)
        form.setCustomSpacing(14, after: form.arrangedSubviews[form.arrangedSubviews.count - 3])
        boxes.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        var shown: String?
        refreshers.append { [weak app] in
            guard let app else { return }
            let groups = app.overview?["clientSettings"] as? [[String: Any]] ?? []
            let now = fingerprint(groups)
            guard now != shown else { return }
            shown = now
            boxes.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for group in groups {
                let pending = group["pending"] as? Bool == true
                let box = FormGroupView(title: group["title"] as? String ?? "", description: pending ? Words.afterRestartGroup : nil, accessory: nil)
                box.heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                box.heading.textColor = .secondaryLabelColor
                if pending { box.descriptionLabel?.textColor = .secondaryLabelColor }
                for row in group["rows"] as? [[String: Any]] ?? [] {
                    box.add(Self.clientSettingRow(row) { [weak app] section in app?.mainWindow.select(section) })
                }
                boxes.addArrangedSubview(box)
                box.widthAnchor.constraint(equalTo: boxes.widthAnchor).isActive = true
            }
        }
    }

    /// A row of the client settings: its value with Copy; a note (no value to paste) has none, and one that links a
    /// section (the Login rows: the accounts are in Accounts) has the link instead
    private static func clientSettingRow(_ row: [String: Any], open: @escaping (Section) -> Void) -> RowView {
        let label = row["label"] as? String ?? ""
        let value = row["value"] as? String ?? ""
        let text = NSTextField(labelWithString: value)
        text.isSelectable = true
        text.lineBreakMode = .byTruncatingMiddle
        var views: [NSView] = [text]
        if let link = row["link"] as? String, let section = sections.first(where: { $0.name == link }) {
            let button = NSButton(title: Words.showAccounts, target: nil, action: nil)
            button.bezelStyle = .push
            button.controlSize = .small
            button.toolTip = "Open \(section.title)"
            button.onClick { open(section.id) }
            views.append(button)
        } else if row["note"] as? Bool != true {
            let copyButton = NSButton(title: Words.copy, target: nil, action: nil)
            copyButton.bezelStyle = .push
            copyButton.controlSize = .small
            copyButton.setAccessibilityName("\(Words.copy) \(label)")
            copyButton.onClick {
                copyToClipboard(value)
                copyButton.flash(Words.copied, restore: Words.copy)
            }
            views.append(copyButton)
        }
        let control = NSStackView(views: views)
        control.spacing = 10
        let pending = (row["pending"] as? String).map { Words.afterRestart.replacingOccurrences(of: "{value}", with: $0) }
        return RowView(title: label, description: pending, control: control)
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
        // Discard and Restart keep to the trailing end, the text takes the room before them
        let stack = NSStackView()
        stack.setViews([icon, text], in: .leading)
        stack.setViews([discard, restart], in: .trailing)
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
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
        setAccessibilityName(Words.restartBar)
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

extension NSView {
    /// Names the view for VoiceOver. A control is read through its cell, which does not take a label set on the
    /// control, so both get it
    func setAccessibilityName(_ name: String?) {
        setAccessibilityLabel(name)
        (self as? NSControl)?.cell?.setAccessibilityLabel(name)
    }
}

/// The target of a control's or a menu item's closure, kept alive by its owner
final class ClosureTarget: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }

    private static var key: UInt8 = 0

    /// A target for the closure that lives as long as `owner`
    static func attached(to owner: AnyObject, _ handler: @escaping () -> Void) -> ClosureTarget {
        let target = ClosureTarget(handler)
        objc_setAssociatedObject(owner, &key, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return target
    }

    /// Lets go of the closure attached to `owner`
    static func detach(from owner: AnyObject) {
        objc_setAssociatedObject(owner, &key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

extension NSButton {
    /// Runs a closure when the button is clicked; the closure lives as long as the button
    func onClick(_ handler: @escaping () -> Void) {
        target = ClosureTarget.attached(to: self, handler)
        action = #selector(ClosureTarget.run)
    }

    /// Lets go of the closure of onClick, which may hold the button and its window
    func removeClick() {
        target = nil
        action = nil
        ClosureTarget.detach(from: self)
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

@MainActor private var keptSheets: Set<NSWindow> = []

extension NSWindow {
    /// A sheet of fields over the window: `fields` are (label, key, choices or nil, secret); `primary` is its button,
    /// enabled while `ready` holds for the values as typed; `check` answers the words of what is wrong, or nil to
    /// accept; `submit` applies the values and calls its function with nil to close the sheet, or with the words of
    /// what went wrong (the sidecar's) to keep it open with them
    func editSheet(
        title: String, primary: String = "OK", fields: [(String, String, [Choice]?, Bool)], values: [String: Any],
        ready: (([String: Any]) -> Bool)? = nil, check: @escaping ([String: Any]) -> String?,
        submit: @escaping ([String: Any], @escaping (String?) -> Void) -> Void
    ) {
        let window = self
        let button = NSButton(title: primary, target: nil, action: nil)
        let cancel = NSButton(title: Words.cancel, target: nil, action: nil)
        var controls: [(String, NSControl, [Choice]?)] = []
        let grid = NSGridView(numberOfColumns: 2, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for (label, key, choices, secret) in fields {
            let control: NSControl
            if let choices {
                let popup = NSPopUpButton()
                choices.forEach { popup.addItem(withTitle: $0.label) }
                popup.selectItem(at: choices.firstIndex { $0.value == values[key] as? String } ?? 0)
                control = popup
            } else {
                let field = secret ? NSSecureTextField() : NSTextField()
                field.stringValue = values[key].map { "\($0)" } ?? ""
                field.widthAnchor.constraint(equalToConstant: 240).isActive = true
                control = field
            }
            control.setAccessibilityName(label)
            grid.addRow(with: [NSTextField(labelWithString: label + ":"), control])
            controls.append((key, control, choices))
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        let error = NSTextField(wrappingLabelWithString: "")
        error.textColor = .systemRed
        error.isHidden = true
        error.preferredMaxLayoutWidth = grid.fittingSize.width
        // the width of the fields and the margins, so the fields keep the right margin
        let sheet = dialogSheet(title: title, views: [grid, error], cancel: cancel, primary: button, width: max(360, grid.fittingSize.width + 48))
        sheet.initialFirstResponder = controls.first?.1
        func read() -> [String: Any] {
            var result = values
            for (key, control, choices) in controls {
                if let popup = control as? NSPopUpButton, let choices {
                    // no choice selected (none to choose from) leaves the value as it was
                    if choices.indices.contains(popup.indexOfSelectedItem) { result[key] = choices[popup.indexOfSelectedItem].value }
                } else {
                    result[key] = (control as? NSTextField)?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
                }
            }
            return result
        }
        // the button follows the typing: off while `ready` says no, and off while the reason a click got shows, until
        // the values change; the observer goes when the sheet ends
        let update = {
            button.isEnabled = (ready?(read()) ?? true) && error.isHidden
        }
        update()
        let observer = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: nil, queue: .main) { note in
            guard let field = note.object as? NSTextField else { return }
            MainActor.assumeIsolated {
                guard controls.contains(where: { $0.1 === field }) else { return }
                error.isHidden = true
                update()
            }
        }
        // the primary button checks the values first and keeps the sheet open with the reason when they do not do
        func show(_ problem: String) {
            error.stringValue = problem
            error.isHidden = false
            update()
            sheet.setContentSize(sheet.contentView?.fittingSize ?? sheet.frame.size)
        }
        cancel.onClick { window.endSheet(sheet) }
        button.onClick {
            let result = read()
            if let problem = check(result) { return show(problem) }
            button.isEnabled = false
            submit(result) { problem in
                if let problem {
                    show(problem)
                } else {
                    window.endSheet(sheet)
                }
            }
        }
        // the buttons' closures hold the buttons and the sheet: let go of them when it ends, after the click that
        // ended it returned, so the sheet goes away
        beginKept(sheet) {
            NotificationCenter.default.removeObserver(observer)
            DispatchQueue.main.async {
                button.removeClick()
                cancel.removeClick()
            }
        }
    }

    /// A sheet in the layout of a Mac dialog: the title at the top left, the views under it, then Cancel and the
    /// default button at the bottom right, Escape and Return their keys; `width` fixes the width, else it fits
    func dialogSheet(title: String, views: [NSView], cancel: NSButton, primary: NSButton, width: CGFloat? = nil) -> NSWindow {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width ?? 400, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        let heading = NSTextField(labelWithString: title)
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        for button in [cancel, primary] { button.bezelStyle = .push }
        cancel.keyEquivalent = "\u{1b}"
        primary.keyEquivalent = "\r"
        // the space before the buttons takes the rest of the row
        let buttons = NSStackView(views: [NSView(), cancel, primary])
        buttons.spacing = 12
        let stack = NSStackView(views: [heading] + views + [buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        if let last = views.last { stack.setCustomSpacing(20, after: last) }
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
        ])
        if let width { stack.widthAnchor.constraint(equalToConstant: width).isActive = true }
        sheet.contentView = content
        sheet.setContentSize(content.fittingSize)
        return sheet
    }

    /// Begins a sheet and holds it until it ends: AppKit does not hold a sheet that waits behind another one, and a
    /// released one crashes the window when its turn comes
    func beginKept(_ sheet: NSWindow, done: (() -> Void)? = nil) {
        keptSheets.insert(sheet)
        beginSheet(sheet) { _ in
            keptSheets.remove(sheet)
            done?()
        }
    }

    /// Asks for one value in a sheet; `done` gets it trimmed, never empty
    func prompt(title: String, text: String? = nil, label: String, value: String, action: String, width: CGFloat = 260, done: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        if let text { alert.informativeText = text }
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: Words.cancel)
        let field = NSTextField(string: value)
        field.placeholderString = label
        field.setAccessibilityName(label)
        field.frame = NSRect(x: 0, y: 0, width: width, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: self) { response in
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !text.isEmpty else { return }
            done(text)
        }
    }

    /// Asks before something that can not be undone, in a sheet with the action as its destructive button
    func confirm(title: String, text: String, action: String, done: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: Words.cancel)
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: self) { response in
            if response == .alertFirstButtonReturn { done() }
        }
    }
}

/// One request at a time: asked again while one is out, it runs once more when that comes back, with what is current
/// then. `start` gets the function to call when its request is done
@MainActor
final class SingleRequest {
    private var busy = false
    private var again = false

    func run(_ start: @escaping (@escaping () -> Void) -> Void) {
        guard !busy else {
            again = true
            return
        }
        busy = true
        start { [weak self] in
            guard let self else { return }
            self.busy = false
            if self.again {
                self.again = false
                self.run(start)
            }
        }
    }
}

/// A text that is the same for the same JSON value, to tell whether what a group shows changed
func fingerprint(_ value: Any?) -> String {
    guard let value, JSONSerialization.isValidJSONObject([value]),
        let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
    else { return "\(String(describing: value))" }
    return String(decoding: data, as: UTF8.self)
}
