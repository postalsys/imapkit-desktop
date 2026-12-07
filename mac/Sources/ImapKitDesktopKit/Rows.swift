// The settings forms (docs/design.md, Rows): each group a heading over a rounded box of rows, each row its title, a
// line of description under it and its control on the right, as System Settings shows settings. The rows come from
// the table (Generated/UI.swift, `pages`) and are built in one exhaustive switch over their kind.
import AppKit

/// A group: its heading, a line under it, and its rows in a rounded box, filled like the groups of System Settings
/// (the quaternary system fill, 10 point corners, no outline)
@MainActor
final class FormGroupView: NSStackView {
    let box = NSStackView()

    let heading: NSTextField
    private(set) var descriptionLabel: NSTextField?

    /// `accessoryFills` puts the accessory in the heading's place, across the group (the search of Extensions)
    init(title: String, description: String?, accessory: NSView? = nil, accessoryFills: Bool = false) {
        heading = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6

        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        heading.setAccessibilityRole(.staticText)
        let top = NSStackView(views: [heading])
        top.orientation = .horizontal
        if let accessory, accessoryFills {
            top.setViews([accessory], in: .leading)
            accessory.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true
        } else if let accessory {
            // the accessory keeps to its content at the trailing end (a stack of buttons would stretch and keep them
            // at its leading edge)
            (accessory as? NSStackView)?.setHuggingPriority(.defaultHigh, for: .horizontal)
            top.addView(accessory, in: .trailing)
        }
        addArrangedSubview(top)
        if let description {
            let line = NSTextField(wrappingLabelWithString: description)
            descriptionLabel = line
            line.textColor = .secondaryLabelColor
            line.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            addArrangedSubview(line)
            line.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor).isActive = true
        }

        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 0
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.cornerCurve = .continuous
        addArrangedSubview(box)
        setCustomSpacing(8, after: arrangedSubviews[arrangedSubviews.count - 2])
        top.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        box.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    /// Adds a row, with a line between it and the one before
    func add(_ row: NSView) {
        if !box.arrangedSubviews.isEmpty {
            let line = SeparatorLine()
            box.addArrangedSubview(line)
            line.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12).isActive = true
            line.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12).isActive = true
        }
        box.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
    }

    override func updateLayer() {
        super.updateLayer()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            box.layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A hairline between rows: one pixel of the separator color, whatever the screen's scale
@MainActor
final class SeparatorLine: NSView {
    init() {
        super.init(frame: .zero)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 1 / (window?.backingScaleFactor ?? 2))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateIntrinsicContentSize()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

/// A row: its title and description on the left, its control on the right
@MainActor
final class RowView: NSView {
    let titleLabel: NSTextField
    let descriptionLabel: NSTextField?

    init(title: String, description: String?, control: NSView?) {
        titleLabel = NSTextField(labelWithString: title)
        descriptionLabel = description.map { NSTextField(wrappingLabelWithString: $0) }
        super.init(frame: .zero)
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        let texts = NSStackView(views: [titleLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        if let descriptionLabel {
            descriptionLabel.textColor = .secondaryLabelColor
            descriptionLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            texts.addArrangedSubview(descriptionLabel)
        }
        texts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(texts)
        // the title (with its description) is centered on the row's height, as the control is
        var constraints = [
            texts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            texts.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 9),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -9),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ]
        if let control {
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
            constraints += [
                control.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                control.centerYAnchor.constraint(equalTo: centerYAnchor),
                control.leadingAnchor.constraint(greaterThanOrEqualTo: texts.trailingAnchor, constant: 16),
                control.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            ]
            texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            control.setContentHuggingPriority(.required, for: .horizontal)
        } else {
            constraints.append(texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12))
        }
        // the row is as high as its texts or its control need, at least 40 points
        let snug = heightAnchor.constraint(equalToConstant: 40)
        snug.priority = .defaultLow
        constraints.append(snug)
        NSLayoutConstraint.activate(constraints)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// A row of the table bound to its setting in the draft: it shows the draft's value and writes changes back
@MainActor
final class SettingRow {
    let row: Row
    let view: RowView
    private unowned let state: AppState
    private let write: (String, Any?) -> Void
    private var control: NSControl!
    private var toggle: NSSwitch?
    private var field: NSTextField?
    private var popup: NSPopUpButton?
    /// the port an optional port goes back to when switched on again
    private var lastPort: Int

    init(_ row: Row, state: AppState, write: @escaping (String, Any?) -> Void) {
        self.row = row
        self.state = state
        self.write = write
        lastPort = row.defaultValue
        let control = Self.control(for: row)
        view = RowView(title: row.title, description: row.description, control: control)
        bind(control)
    }

    /// The control of a row's kind: every kind in one switch, so a new kind fails the build until it is drawn
    private static func control(for row: Row) -> NSView {
        func numberField(width: CGFloat) -> NSTextField {
            let field = NSTextField()
            field.alignment = .right
            // an empty nullable field means the default where the table names one, else no limit
            field.placeholderString = row.nullable ? row.empty ?? Words.noLimit : nil
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            return field
        }
        /// A number field of one width with a fixed column after it, left-aligned, for its unit or its switch: the
        /// fields of a group line up on both edges
        func withColumn(_ field: NSView, _ after: NSView?) -> NSView {
            let column = NSView()
            column.widthAnchor.constraint(equalToConstant: Self.unitColumn).isActive = true
            if let after {
                after.translatesAutoresizingMaskIntoConstraints = false
                column.addSubview(after)
                NSLayoutConstraint.activate([
                    after.leadingAnchor.constraint(equalTo: column.leadingAnchor),
                    after.centerYAnchor.constraint(equalTo: column.centerYAnchor),
                    after.topAnchor.constraint(greaterThanOrEqualTo: column.topAnchor),
                ])
            }
            let stack = NSStackView(views: [field, column])
            stack.spacing = 6
            return stack
        }
        func unit() -> NSView? {
            row.unit.map { unit in
                let label = NSTextField(labelWithString: unit)
                label.textColor = .secondaryLabelColor
                return label
            }
        }
        switch row.kind {
        case .toggle:
            return Self.switchControl()
        case .port:
            return withColumn(numberField(width: Self.numberWidth), nil)
        case .optionalPort:
            return withColumn(numberField(width: Self.numberWidth), Self.switchControl())
        case .number:
            return withColumn(numberField(width: Self.numberWidth), unit())
        case .text:
            let field = row.secret ? NSSecureTextField() : NSTextField()
            field.widthAnchor.constraint(equalToConstant: 220).isActive = true
            return field
        case .choice:
            let popup = NSPopUpButton()
            for choice in row.choices {
                popup.addItem(withTitle: choice.label)
                popup.lastItem?.representedObject = choice.value
            }
            return popup
        }
    }

    /// every number field is this wide, and the column after it for the unit or a switch
    static let numberWidth: CGFloat = 120
    static let unitColumn: CGFloat = 64

    /// A switch of a row, the mini size System Settings uses
    static func switchControl() -> NSSwitch {
        let toggle = NSSwitch()
        toggle.controlSize = .mini
        return toggle
    }

    private func bind(_ view: NSView) {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let views = all(view)
        toggle = views.compactMap { $0 as? NSSwitch }.first
        field = views.compactMap { $0 as? NSTextField }.first { $0.isEditable }
        popup = views.compactMap { $0 as? NSPopUpButton }.first
        for control in [toggle as NSControl?, field, popup].compactMap({ $0 }) {
            control.target = self
            control.action = #selector(changed(_:))
            control.setAccessibilityLabel(row.title)
        }
        field?.delegate = FieldDelegate.shared
        refresh()
    }

    /// Shows the draft's value, unless the user is typing in the field
    func refresh() {
        let value = state.value(row.key)
        let enabled = row.enabledBy.map { state.value($0) as? Bool ?? false } ?? true
        switch row.kind {
        case .toggle:
            toggle?.state = (value as? Bool ?? false) ? .on : .off
        case .port, .number:
            if !editing { field?.stringValue = (value as? Int).map(String.init) ?? "" }
        case .optionalPort:
            let port = value as? Int ?? 0
            if port > 0 { lastPort = port }
            toggle?.state = port > 0 ? .on : .off
            if !editing { field?.stringValue = String(port > 0 ? port : lastPort) }
            field?.isEnabled = enabled && port > 0
        case .text:
            if !editing { field?.stringValue = value as? String ?? "" }
        case .choice:
            let index = row.choices.firstIndex { $0.value == value as? String } ?? 0
            popup?.selectItem(at: index)
        }
        for control in [toggle as NSControl?, popup].compactMap({ $0 }) {
            control.isEnabled = enabled
        }
        if row.kind != .optionalPort { field?.isEnabled = enabled }
        view.titleLabel.textColor = enabled ? .labelColor : .tertiaryLabelColor
        // a row that waits for its switch grays out as a whole, its description too
        view.descriptionLabel?.textColor = enabled ? .secondaryLabelColor : .tertiaryLabelColor
    }

    private var editing: Bool {
        guard let field, let editor = field.currentEditor() else { return false }
        return field.window?.firstResponder === editor
    }

    @objc private func changed(_ sender: NSControl) {
        switch row.kind {
        case .toggle:
            write(row.key, toggle?.state == .on)
        case .choice:
            write(row.key, popup?.selectedItem?.representedObject as? String)
        case .text:
            write(row.key, field?.stringValue ?? "")
        case .port:
            if let port = Self.number(field?.stringValue, min: 1, max: 65535) { write(row.key, port) }
        case .optionalPort:
            if sender === toggle {
                write(row.key, toggle?.state == .on ? lastPort : 0)
            } else if let port = Self.number(field?.stringValue, min: 1, max: 65535) {
                write(row.key, port)
            }
        case .number:
            let text = field?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
            if text.isEmpty && row.nullable {
                write(row.key, nil)
            } else if let value = Self.number(text, min: row.min, max: row.max) {
                write(row.key, value)
            }
        }
        refresh()
    }

    /// A whole number from min to max, nil for anything else
    static func number(_ text: String?, min: Int, max: Int) -> Int? {
        guard let text, let value = Int(text.trimmingCharacters(in: .whitespaces)), value >= min, value <= max else { return nil }
        return value
    }
}

/// Fields send their action as the text changes, so the restart bar shows at once
@MainActor
final class FieldDelegate: NSObject, NSTextFieldDelegate {
    static let shared = FieldDelegate()

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let action = field.action else { return }
        NSApp.sendAction(action, to: field.target, from: field)
    }
}
