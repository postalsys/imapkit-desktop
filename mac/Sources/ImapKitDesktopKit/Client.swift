// Client (docs/design.md): the plaintext client, like telnet or openssl s_client. The connection line (preset, host,
// port, TLS, Connect or Disconnect), the session (typed lines in the accent color, the server's in the text color, the
// client's own notes quieter, each with its marker so color is not the only sign) and the command line with Send. Up
// and Down recall earlier lines. The sidecar does the connecting (clientConnect, clientSend, clientDisconnect) and
// sends the client events.
import AppKit
import UniformTypeIdentifiers

/// A section that fills the content area instead of a form: Connections, Messages and Client
@MainActor
protocol FullSectionView: AnyObject {
    var view: NSView { get }
    /// The section is no longer shown
    func stop()
    /// Items the window's toolbar shows while the section does, at its trailing end
    var toolbarItems: [NSToolbarItem] { get }
    /// The items go next to the title instead of the trailing end
    var toolbarItemsAfterTitle: Bool { get }
}

extension FullSectionView {
    var toolbarItems: [NSToolbarItem] { [] }
    var toolbarItemsAfterTitle: Bool { false }
}

@MainActor
final class ClientView: NSObject, FullSectionView, NSTextFieldDelegate {
    let view = NSView()
    private unowned let app: AppController
    private let preset = NSPopUpButton()
    private let host = NSTextField(string: "127.0.0.1")
    private let port = NSTextField(string: "")
    private let tls = NSButton(checkboxWithTitle: Words.clientTls, target: nil, action: nil)
    private let connect = NSButton(title: "Connect", target: nil, action: nil)
    private let state = NSTextField(labelWithString: "Not connected")
    private let session = NSTextView()
    private let command = NSTextField()
    private let send = NSButton(title: "Send", target: nil, action: nil)
    private var presets: [[String: Any]] = []
    private var connected = false
    private var history: [String] = []
    private var historyIndex = 0
    private var transcript: [(kind: String, text: String)] = []

    init(app: AppController) {
        self.app = app
        super.init()
        build()
        app.onClientEvent = { [weak self] data in self?.event(data) }
        app.sidecar.send("clientPresets") { [weak self] reply in
            guard let self, case .success(let value) = reply else { return }
            self.presets = value as? [[String: Any]] ?? []
            self.preset.removeAllItems()
            for item in self.presets { self.preset.addItem(withTitle: item["name"] as? String ?? "") }
            self.preset.addItem(withTitle: "Other server")
            self.applyPreset()
        }
    }

    func stop() {
        app.onClientEvent = nil
    }

    private func build() {
        preset.target = self
        preset.action = #selector(applyPreset)
        preset.setAccessibilityLabel("Preset")
        host.placeholderString = "Host"
        host.setAccessibilityLabel("Host")
        host.widthAnchor.constraint(equalToConstant: 180).isActive = true
        port.placeholderString = "Port"
        port.setAccessibilityLabel("Port")
        port.widthAnchor.constraint(equalToConstant: 70).isActive = true
        connect.bezelStyle = .push
        connect.onClick { [weak self] in self?.toggleConnection() }
        state.textColor = .secondaryLabelColor
        state.lineBreakMode = .byTruncatingTail
        let save = NSButton(title: "Save\u{2026}", target: nil, action: nil)
        save.bezelStyle = .push
        save.onClick { [weak self] in self?.saveSession() }
        let clear = NSButton(title: "Clear", target: nil, action: nil)
        clear.bezelStyle = .push
        clear.onClick { [weak self] in
            self?.transcript = []
            self?.showEmpty()
        }
        let top = NSStackView(views: [preset, host, port, tls, connect, NSView(), save, clear])
        top.spacing = 8

        session.isEditable = false
        session.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        session.textContainerInset = NSSize(width: 6, height: 6)
        session.setAccessibilityLabel("Session")
        let scroll = NSTextView.scrollableTextView()
        scroll.documentView = session
        session.isVerticallyResizable = true
        session.autoresizingMask = [.width]

        command.placeholderString = "Type an IMAP or SMTP command"
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        command.delegate = self
        command.target = self
        command.action = #selector(sendLine)
        command.setAccessibilityLabel("Command")
        send.bezelStyle = .push
        send.onClick { [weak self] in self?.sendLine() }
        let bottom = NSStackView(views: [command, send])
        bottom.spacing = 8

        let stack = NSStackView(views: [top, state, scroll, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        updateControls()
        showEmpty()
    }

    /// An empty session says what to do, in a quiet line
    private func showEmpty() {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        session.textStorage?.setAttributedString(NSAttributedString(string: Words.clientEmpty, attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]))
    }

    @objc private func applyPreset() {
        let index = preset.indexOfSelectedItem
        guard index >= 0, index < presets.count else { return }
        let item = presets[index]
        host.stringValue = item["host"] as? String ?? ""
        port.stringValue = (item["port"] as? Int).map(String.init) ?? ""
        tls.state = item["tls"] as? Bool == true ? .on : .off
    }

    private func toggleConnection() {
        if connected {
            app.sidecar.send("clientDisconnect") { [weak self] reply in self?.app.report(reply) }
            return
        }
        guard let number = Int(port.stringValue), (1...65535).contains(number), !host.stringValue.isEmpty else {
            append("info", "Enter a host and a port from 1 to 65535.")
            return
        }
        app.sidecar.send("clientConnect", ["host": host.stringValue, "port": number, "tls": tls.state == .on]) { [weak self] reply in
            if case .failure(let error) = reply { self?.append("error", error.message) }
        }
    }

    @objc private func sendLine() {
        let line = command.stringValue
        guard connected, !line.isEmpty else { return }
        app.sidecar.send("clientSend", ["data": line]) { [weak self] reply in
            if case .failure(let error) = reply { self?.append("error", error.message) }
        }
        if history.last != line { history.append(line) }
        historyIndex = history.count
        command.stringValue = ""
    }

    /// Up and Down recall earlier lines
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.moveUp(_:)), historyIndex > 0 {
            historyIndex -= 1
            command.stringValue = history[historyIndex]
            return true
        }
        if selector == #selector(NSResponder.moveDown(_:)), historyIndex < history.count {
            historyIndex += 1
            command.stringValue = historyIndex < history.count ? history[historyIndex] : ""
            return true
        }
        return false
    }

    private func event(_ data: [String: Any]) {
        let type = data["type"] as? String ?? ""
        if type == "state" {
            connected = data["connected"] as? Bool ?? false
            let connecting = data["connecting"] as? Bool ?? false
            let target = "\(data["host"] as? String ?? ""):\(data["port"].map { "\($0)" } ?? "")"
            state.stringValue = connected
                ? "Connected to \(target)" + (data["secure"] as? Bool == true ? " with TLS" : ", plaintext")
                : connecting ? "Connecting to \(target)\u{2026}" : "Not connected"
            updateControls()
            if connected { view.window?.makeFirstResponder(command) }
            return
        }
        // a chunk can hold several lines
        let text = (data["text"] as? String ?? "").replacingOccurrences(of: "\r\n", with: "\n")
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropLast(text.hasSuffix("\n") ? 1 : 0) {
            append(type, String(line))
        }
    }

    private func updateControls() {
        connect.title = connected ? "Disconnect" : "Connect"
        for control in [preset, host, port, tls] as [NSControl] { control.isEnabled = !connected }
        command.isEnabled = connected
        send.isEnabled = connected
        // Return connects while there is no connection and sends once there is one: the default button is blue
        connect.keyEquivalent = connected ? "" : "\r"
        send.keyEquivalent = connected ? "\r" : ""
    }

    /// A line of the session: sent (C:), data (S:), info or error notes
    private func append(_ kind: String, _ text: String) {
        if transcript.isEmpty { session.string = "" }
        transcript.append((kind, text))
        let font = Self.sessionFont
        let (marker, color): (String, NSColor) = switch kind {
        case "sent": ("C: ", .systemBlue)
        case "data": ("S: ", .labelColor)
        case "error": ("!  ", .systemRed)
        default: ("   ", .secondaryLabelColor)
        }
        let atEnd = session.visibleRect.maxY >= session.bounds.maxY - 20
        // a wrapped line goes on under the text, not under the marker (every marker is three characters wide); a note
        // such as "  SHA-256: ..." of the TLS details goes on under its value
        let paragraph = kind == "info" ? Self.noteParagraph(text) : Self.paragraph
        session.textStorage?.append(NSAttributedString(string: marker, attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: paragraph]))
        session.textStorage?.append(NSAttributedString(string: text + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
        if atEnd { session.scrollToEndOfDocument(nil) }
    }

    private static let sessionFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let paragraph = hangingIndent("C: ", font: sessionFont)

    /// The indent of a note's wrapped lines: its marker, its leading spaces and a "Label: " that starts it
    static func noteParagraph(_ text: String) -> NSParagraphStyle {
        let label = text.range(of: "^ *[^:]{1,40}: ", options: .regularExpression).map { String(text[$0]) } ?? String(text.prefix { $0 == " " })
        return hangingIndent("   " + label, font: sessionFont)
    }

    private func saveSession() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "client-session.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = transcript.map { kind, line in (kind == "sent" ? "C: " : kind == "data" ? "S: " : "   ") + line }.joined(separator: "\n")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// A paragraph whose wrapped lines start where the text after `prefix` starts
func hangingIndent(_ prefix: String, font: NSFont) -> NSParagraphStyle {
    let paragraph = NSMutableParagraphStyle()
    paragraph.headIndent = (prefix as NSString).size(withAttributes: [.font: font]).width
    return paragraph
}
