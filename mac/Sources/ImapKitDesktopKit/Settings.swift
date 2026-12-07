// The Settings window of the Mac: the preferences of the app (docs/design.md, Appearance). The server's settings
// are the sections of the main window.
import AppKit

@MainActor
final class SettingsWindowController: NSWindowController {
    private unowned let app: AppController
    let appearance = NSPopUpButton()
    let asSent = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    init(app: AppController) {
        self.app = app
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 160), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Settings"
        window.autorecalculatesKeyViewLoop = true
        super.init(window: window)

        for value in Appearance.allCases {
            appearance.addItem(withTitle: Self.title(value))
            appearance.lastItem?.representedObject = value.rawValue
        }
        appearance.setAccessibilityName(Words.appearance)
        appearance.target = self
        appearance.action = #selector(changeAppearance)
        asSent.title = commands.first { $0.id == .messagesAsSent }?.label ?? ""
        asSent.target = self
        asSent.action = #selector(changeAsSent)
        let note = NSTextField(wrappingLabelWithString: Words.messagesAsSentNote)
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        // the note sits under the checkbox's label, where its text starts, 4 points under it
        let indented = NSView()
        note.translatesAutoresizingMaskIntoConstraints = false
        indented.addSubview(note)
        let textStart = asSent.cell.map { $0.titleRect(forBounds: NSRect(origin: .zero, size: asSent.intrinsicContentSize)).minX } ?? 20
        NSLayoutConstraint.activate([
            note.leadingAnchor.constraint(equalTo: indented.leadingAnchor, constant: textStart),
            note.trailingAnchor.constraint(equalTo: indented.trailingAnchor),
            note.topAnchor.constraint(equalTo: indented.topAnchor),
            note.bottomAnchor.constraint(equalTo: indented.bottomAnchor),
        ])
        // the checkbox and its note in one cell, the note 4 points under the label
        let asSentWithNote = NSStackView(views: [asSent, indented])
        asSentWithNote.orientation = .vertical
        asSentWithNote.alignment = .leading
        asSentWithNote.spacing = 4
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: Words.appearance + ":"), appearance],
            [NSGridCell.emptyContentView, asSentWithNote],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 30),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -30),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            note.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
        window.contentView = content
        window.center()
        app.state.observe { [weak self] in self?.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func title(_ appearance: Appearance) -> String {
        switch appearance {
        case .system: Words.appearanceSystem
        case .light: Words.appearanceLight
        case .dark: Words.appearanceDark
        }
    }

    private func refresh() {
        appearance.selectItem(at: Appearance.allCases.firstIndex(of: app.state.appearance) ?? 0)
        asSent.state = app.state.messagesAsSent ? .on : .off
    }

    @objc private func changeAppearance() {
        guard let value = appearance.selectedItem?.representedObject as? String else { return }
        app.setPreferences(["appearance": value])
    }

    @objc private func changeAsSent() {
        app.setPreferences(["messagesAsSent": asSent.state == .on])
    }
}
