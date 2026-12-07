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
            // the search of Extensions takes the heading's place (the section's title says it already)
            let form = FormGroupView(title: group.title, description: group.description, accessory: accessory(group), accessoryFills: group.custom == "extensions")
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
        case "accounts":
            return button(Words.add) { [weak self] in self?.editAccount(nil) }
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
        case "accounts": accountsGroup(form)
        case "quirks": quirksGroup(form)
        case "script": scriptGroup(form)
        case "rejected_recipients": rejectedGroup(form)
        case "oauth_queue": oauthQueueGroup(form)
        case "oauth_clients": oauthClientsGroup(form)
        case "oauth_tokens": oauthTokensGroup(form)
        case "rest_address": restAddressGroup(form)
        case "rest_reference": restReferenceGroup(form)
        default: form.add(RowView(title: Words.comingSoon, description: nil, control: nil))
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

    /// A group whose rows are rebuilt from a list on every refresh; `empty` says what the list is for when it has none
    private func listGroup(_ form: FormGroupView, empty: String, rows: @escaping () -> [RowView]) {
        var built: [NSView] = []
        refreshers.append { [weak form] in
            guard let form else { return }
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

    /// A sheet of fields over the main window: `fields` are (label, key, choices or nil, secret); `primary` is its
    /// button, enabled while `ready` holds for the values as typed; `check` answers the words of what is wrong, or nil
    /// to accept
    private func editSheet(title: String, primary: String = "OK", fields: [(String, String, [Choice]?, Bool)], values: [String: Any],
                           ready: (([String: Any]) -> Bool)? = nil, check: @escaping ([String: Any]) -> String?, done: @escaping ([String: Any]) -> Void) {
        guard let window = app.mainWindow.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: primary)
        alert.addButton(withTitle: "Cancel")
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
            control.setAccessibilityLabel(label)
            grid.addRow(with: [NSTextField(labelWithString: label + ":"), control])
            controls.append((key, control, choices))
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        let error = NSTextField(wrappingLabelWithString: "")
        error.textColor = .systemRed
        error.isHidden = true
        let stack = NSStackView(views: [grid, error])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = controls.first?.1
        func read() -> [String: Any] {
            var result = values
            for (key, control, choices) in controls {
                if let popup = control as? NSPopUpButton, let choices {
                    result[key] = choices[popup.indexOfSelectedItem].value
                } else {
                    result[key] = (control as? NSTextField)?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
                }
            }
            return result
        }
        if let ready {
            // the button follows the typing; the observer goes with the sheet
            let update = { alert.buttons[0].isEnabled = ready(read()) }
            update()
            let observer = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: nil, queue: .main) { note in
                guard let field = note.object as? NSTextField else { return }
                MainActor.assumeIsolated {
                    if controls.contains(where: { $0.1 === field }) { update() }
                }
            }
            objc_setAssociatedObject(alert.window, &sheetObserverKey, SheetObserver(observer), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        // the primary button checks the values first and keeps the sheet open with the reason when they do not do
        alert.buttons[0].onClick {
            let result = read()
            if let problem = check(result) {
                error.stringValue = problem
                error.isHidden = false
                stack.frame.size = stack.fittingSize
                alert.layout()
                return
            }
            window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
            done(result)
        }
        alert.beginSheetModal(for: window) { _ in }
    }

    // MARK: Accounts

    private var accountCounts: [String: [String: Any]] = [:]

    private func accountsGroup(_ form: FormGroupView) {
        var asked = false
        listGroup(form, empty: "No test accounts. Add one, clients need it to log in.") { [weak self] in
            guard let self else { return [] }
            if !asked {
                asked = true
                self.app.sidecar.send("accounts") { [weak self] reply in
                    guard let self, case .success(let value) = reply else { return }
                    for account in value as? [[String: Any]] ?? [] {
                        if let user = account["user"] as? String { self.accountCounts[user] = account }
                    }
                    self.refreshers.forEach { $0() }
                }
            }
            let users = self.items("users")
            return users.enumerated().map { index, user in
                let name = user["username"] as? String ?? ""
                var detail = "Password \(user["password"] as? String ?? "")"
                if let counts = self.accountCounts[name] {
                    let messages = counts["messages"] as? Int ?? 0
                    let sessions = counts["sessions"] as? Int ?? 0
                    detail += "  \u{00B7}  \(messages) message\(messages == 1 ? "" : "s")  \u{00B7}  \(sessions) session\(sessions == 1 ? "" : "s")"
                }
                let edit = self.button(Words.edit) { [weak self] in self?.editAccount(index) }
                let remove = self.button(Words.remove) { [weak self] in
                    guard let self else { return }
                    var users = self.items("users")
                    users.remove(at: index)
                    self.setItems("users", users)
                }
                remove.isEnabled = users.count > 1
                // a disabled button shows its tip too, it says why it can not be clicked
                remove.toolTip = users.count > 1 ? nil : Words.lastAccount
                edit.setAccessibilityLabel("\(Words.edit) \(name)")
                remove.setAccessibilityLabel("\(Words.remove) \(name)")
                // the first account gets the mail that names none, said last on its line
                if index == 0 { detail += "  \u{00B7}  \(Words.defaultAccount)" }
                return self.itemRow(name, detail, buttons: [edit, remove])
            }
        }
    }

    private func editAccount(_ index: Int?) {
        let users = items("users")
        let current = index.map { users[$0] } ?? [:]
        let validName = { (values: [String: Any]) -> Bool in
            let name = values["username"] as? String ?? ""
            return !name.isEmpty && !name.contains(where: \.isWhitespace)
        }
        editSheet(title: index == nil ? "Add test account" : "Edit test account",
                  primary: index == nil ? "Add" : "OK",
                  fields: [("User name", "username", nil, false), ("Password", "password", nil, false)],
                  values: current,
                  ready: validName,
                  check: { values in
                      let name = values["username"] as? String ?? ""
                      if !validName(values) { return "A user name has no spaces, like alice@example.com." }
                      if users.enumerated().contains(where: { $0.offset != index && $0.element["username"] as? String == name }) {
                          return Words.accountExists.replacingOccurrences(of: "{name}", with: name)
                      }
                      if (values["password"] as? String ?? "").isEmpty { return "The account needs a password." }
                      return nil
                  }) { [weak self] values in
            guard let self else { return }
            var users = self.items("users")
            let user: [String: Any] = ["username": values["username"] ?? "", "password": values["password"] ?? ""]
            if let index { users[index] = user } else { users.append(user) }
            self.setItems("users", users)
        }
    }

    // MARK: Faults

    private func quirksGroup(_ form: FormGroupView) {
        listGroup(form, empty: "ImapKit has no quirk presets.") { [weak self] in
            guard let self else { return [] }
            let selected = Set(self.app.state.value("quirks") as? [String] ?? [])
            return self.app.state.quirks.map { quirk in
                let name = quirk["name"] as? String ?? ""
                let title = quirk["title"] as? String ?? name
                let toggle = SettingRow.switchControl()
                toggle.state = selected.contains(name) ? .on : .off
                toggle.setAccessibilityLabel(title)
                toggle.identifier = NSUserInterfaceItemIdentifier(name)
                toggle.target = self
                toggle.action = #selector(self.toggleQuirk(_:))
                let row = RowView(title: title, description: "", control: toggle)
                // the preset's name, as the quirks option of ImapKit takes it, leads its description
                let size = NSFont.smallSystemFontSize
                let text = NSMutableAttributedString(string: name, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
                text.append(NSAttributedString(string: "  " + (quirk["description"] as? String ?? ""), attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]))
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
        listGroup(form, empty: Words.scriptEmpty) { [weak self] in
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
        listGroup(form, empty: "No rejected recipients, every address is accepted. Add one to refuse it.") { [weak self] in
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
        editSheet(title: index == nil ? "Reject a recipient" : "Edit rejected recipient",
                  fields: [("Address", "address", nil, false), ("Reply code", "code", nil, false), ("Reply text", "message", nil, false)],
                  values: current,
                  check: { values in
                      if (values["address"] as? String ?? "").isEmpty { return "Enter an address, * matches anything." }
                      guard let code = Int(values["code"] as? String ?? ""), (400...599).contains(code) else { return "The reply code is a 4xx or 5xx code." }
                      return nil
                  }) { [weak self] values in
            guard let self else { return }
            var rows = self.items("smtp.rejectRecipients")
            let row: [String: Any] = ["address": values["address"] ?? "", "code": Int(values["code"] as? String ?? "") ?? 550, "message": values["message"] ?? ""]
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

    private func reloadOAuth() {
        app.sidecar.send("oauthView") { [weak self] reply in
            guard let self, case .success(let value) = reply else { return }
            self.oauth = value as? [String: Any]
            self.refreshers.forEach { $0() }
        }
    }

    private func oauthQueueGroup(_ form: FormGroupView) {
        reloadOAuth()
        let popup = NSPopUpButton()
        popup.setAccessibilityLabel("Outcome of the next sign-in")
        let queue = button("Queue") { [weak self, weak popup] in
            guard let self, let popup, let outcomes = self.oauth?["outcomes"] as? [[String: String]], popup.indexOfSelectedItem >= 0 else { return }
            self.oauthCall("oauthQueue", ["decision": outcomes[popup.indexOfSelectedItem]["value"] ?? "deny"])
        }
        let controls = NSStackView(views: [popup, queue])
        controls.spacing = 8
        let head = RowView(title: "Outcome", description: nil, control: controls)
        form.add(head)
        listGroup(form, empty: "Nothing queued, sign-ins go as set above.") { [weak self] in
            guard let self else { return [] }
            let running = self.oauth?["running"] as? Bool ?? false
            if popup.numberOfItems == 0, let outcomes = self.oauth?["outcomes"] as? [[String: String]] {
                outcomes.forEach { popup.addItem(withTitle: $0["label"] ?? "") }
            }
            popup.isEnabled = running
            queue.isEnabled = running
            // the title grays out with its controls, as a row that depends on a switch does
            head.titleLabel.textColor = running ? .labelColor : .tertiaryLabelColor
            if !running {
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
        listGroup(form, empty: "No clients.") { [weak self] in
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
                let detail = [client["name"] as? String ?? "", "Sign-in: \(label)", uris.isEmpty ? "" : "Redirects \(uris)"].filter { !$0.isEmpty }.joined(separator: "  \u{00B7}  ")
                return self.itemRow(client["id"] as? String ?? "", detail, buttons: [edit, remove])
            }
        }
    }

    private func editClient(_ index: Int?) {
        let clients = items("oauth.clients")
        let consents = (oauth?["consents"] as? [[String: String]] ?? []).map { Choice(value: $0["value"] ?? "", label: $0["label"] ?? "") }
        editSheet(title: index == nil ? "Add client" : "Edit client",
                  fields: [("Client ID", "id", nil, false), ("Name", "name", nil, false), ("Redirect URIs", "redirectUris", nil, false), ("Sign-in", "consent", consents, false)],
                  values: index.map { clients[$0] } ?? ["consent": "default"],
                  check: { values in
                      let id = values["id"] as? String ?? ""
                      if id.isEmpty { return "Enter the client ID of your app." }
                      if clients.enumerated().contains(where: { $0.offset != index && $0.element["id"] as? String == id }) { return "There is already a client \(id)." }
                      return nil
                  }) { [weak self] values in
            guard let self else { return }
            var clients = self.items("oauth.clients")
            let client: [String: Any] = ["id": values["id"] ?? "", "name": values["name"] ?? "", "redirectUris": values["redirectUris"] ?? "", "consent": values["consent"] ?? "default"]
            if let index { clients[index] = client } else { clients.append(client) }
            self.setItems("oauth.clients", clients)
        }
    }

    private func oauthTokensGroup(_ form: FormGroupView) {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        listGroup(form, empty: "No tokens yet. They show up here when a client signs in.") { [weak self] in
            guard let self else { return [] }
            return (self.oauth?["tokens"] as? [[String: Any]] ?? []).map { token in
                let state = token["state"] as? String ?? "valid"
                var detail = token["detail"] as? String ?? ""
                if state == "valid", let expires = (token["expiresAt"] as? String).flatMap(iso.date(from:)) {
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
        listGroup(form, empty: "Enable the REST API and restart the server to get its address.") { [weak self] in
            guard let self else { return [] }
            guard let address = self.restAddress else { return [] }
            let copy = self.button(Words.copy) { copyToClipboard(address) }
            return [self.itemRow(address, "Requests from other computers need the token.", buttons: [copy])]
        }
    }

    /// The address the REST API listens on, nil while it does not
    private var restAddress: String? {
        let services = app.overview?["services"] as? [[String: Any]] ?? []
        return services.first { $0["id"] as? String == "rest" }?["address"] as? String
    }

    /// The reference of the REST API on imapkit.com, and the OpenAPI document of the server while the REST API listens:
    /// a row each with what it opens, or why it can not, under its title
    private func restReferenceGroup(_ form: FormGroupView) {
        func row(_ title: String, _ open: @escaping () -> Void) -> (RowView, NSButton) {
            let button = NSButton(image: NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: "Open \(title)") ?? NSImage(),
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
        guard app.state.server == .running, let base = app.state.status["restUrl"] as? String, !base.isEmpty else { return nil }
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
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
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
        var requested: [String]?
        refreshers.append { [weak self] in
            guard let self else { return }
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
            categories.arrangedSubviews.forEach { $0.removeFromSuperview() }
            let filter = self.extensionsFilter
            for group in data["groups"] as? [[String: Any]] ?? [] {
                let extensions = (group["extensions"] as? [[String: Any]] ?? []).filter { extensionInfo in
                    filter.isEmpty || ["label", "name", "summary", "help"].contains { (extensionInfo[$0] as? String ?? "").lowercased().contains(filter) }
                }
                guard !extensions.isEmpty else { continue }
                let box = FormGroupView(title: group["title"] as? String ?? "", description: nil)
                extensions.forEach { box.add(self.extensionRow($0)) }
                categories.addArrangedSubview(box)
                box.widthAnchor.constraint(equalTo: categories.widthAnchor).isActive = true
            }
            if categories.arrangedSubviews.isEmpty {
                let note = NSTextField(wrappingLabelWithString: "No extension matches \u{201C}\(filter)\u{201D}.")
                note.textColor = .secondaryLabelColor
                categories.addArrangedSubview(note)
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
        let toggle = SettingRow.switchControl()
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
                // a group that only comes with the restart says so, quieter
                let pendingGroup = group["pending"] as? Bool == true
                let heading = RowView(title: group["title"] as? String ?? "", description: pendingGroup ? Words.afterRestartGroup : nil, control: nil)
                heading.titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                heading.titleLabel.textColor = .secondaryLabelColor
                heading.descriptionLabel?.textColor = .tertiaryLabelColor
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
                    // the value the server listens on now, and under the title the one the restart brings
                    let pending = row["pending"].map { Words.afterRestart.replacingOccurrences(of: "{value}", with: $0) }
                    form.add(RowView(title: row["label"] ?? "", description: pending, control: control))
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

/// Removes a notification observer when the sheet that keeps it goes away
private final class SheetObserver {
    let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

private var sheetObserverKey: UInt8 = 0
