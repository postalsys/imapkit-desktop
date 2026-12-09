// The sheets of fields go away when they end: the closures of their buttons hold the buttons and the sheet, so they
// are let go of when the sheet ends, by Cancel or by the primary button
import AppKit
import Testing

@testable import ImapKitDesktopKit

@MainActor private func endedSheetIsFreed(_ end: (NSWindow) -> Void) async -> Bool {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    weak var sheet: NSWindow?
    var began = false
    autoreleasepool {
        window.editSheet(title: "Test", fields: [("Name", "name", nil, false)], values: ["name": "a"], check: { _ in nil }) { _, finish in finish(nil) }
        sheet = window.attachedSheet ?? window.sheets.first
        if let sheet {
            began = true
            end(sheet)
        }
    }
    // the closures go after the click that ended the sheet returned
    for _ in 0..<50 where sheet != nil {
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(began)
    return began && sheet == nil
}

/// The button of the sheet with this title
@MainActor private func button(_ title: String, in view: NSView?) -> NSButton? {
    guard let view else { return nil }
    if let button = view as? NSButton, button.title == title { return button }
    for subview in view.subviews {
        if let found = button(title, in: subview) { return found }
    }
    return nil
}

@MainActor @Test func aCancelledSheetGoesAway() async {
    #expect(await endedSheetIsFreed { sheet in button(Words.cancel, in: sheet.contentView)?.performClick(nil) })
}

@MainActor @Test func aSubmittedSheetGoesAway() async {
    #expect(await endedSheetIsFreed { sheet in button("OK", in: sheet.contentView)?.performClick(nil) })
}
