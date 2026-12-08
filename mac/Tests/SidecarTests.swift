// Unit tests of the parts of the Mac app that have logic of their own
import Foundation
import Testing

@testable import ImapKitDesktopKit

@Test func linesComeOutWhole() {
    var buffer = LineBuffer()
    #expect(buffer.append(Data("{\"a\":1}\n{\"b\"".utf8)) == [Data("{\"a\":1}".utf8)])
    #expect(buffer.append(Data(":2}\n\n".utf8)) == [Data("{\"b\":2}".utf8), Data()])
    #expect(buffer.append(Data("x".utf8)).isEmpty)
}

@Test func preferencesReadAsTheTableWritesThem() {
    #expect(preferenceText(true) == "true")
    #expect(preferenceText(false) == "false")
    #expect(preferenceText("dark") == "dark")
    #expect(preferenceText(nil) == "")
}

@Test func everySectionHasAGroupAndTheKeysOfVersionZeroFive() {
    #expect(sections.map(\.id) == Section.allCases)
    let keyed = sections.filter { $0.key != nil }.map(\.id)
    #expect(keyed == [.overview, .connections, .messages, .client])
}

@Test func settingsAreReadAndWrittenByTheirPath() {
    var config: [String: Any] = ["imapPort": 1143, "limits": ["appendLimit": NSNull()], "id": ["values": ["name": "x"]]]
    #expect(config.value(at: "imapPort") as? Int == 1143)
    #expect(config.value(at: "limits.appendLimit") == nil)
    #expect(config.value(at: "id.values.name") as? String == "x")
    #expect(config.value(at: "nowhere.deep") == nil)
    config.setValue(5000, at: "limits.appendLimit")
    config.setValue("y", at: "id.values.version")
    config.setValue(nil, at: "smtp.maxSize")
    #expect(config.value(at: "limits.appendLimit") as? Int == 5000)
    #expect(config.value(at: "id.values.name") as? String == "x")
    #expect(config.value(at: "id.values.version") as? String == "y")
    #expect((config["smtp"] as? [String: Any])?["maxSize"] is NSNull)
}

@MainActor @Test func traceTextIsSplitIntoLines() async {
    let store = ConnectionsStore()
    store.trace(["id": "imap-1", "direction": "in", "text": "a LOGIN x y\r\nb SELECT INBOX\r\n", "time": "2026-12-07T10:00:00.000Z"])
    store.trace(["id": "imap-1", "direction": "out", "text": "* 1 EXISTS\n", "time": "2026-12-07T10:00:00.001Z"])
    #expect(store.lines.map(\.text) == ["a LOGIN x y", "b SELECT INBOX", "* 1 EXISTS"])
    #expect(logText(store.lines, dataOnly: true) == "a LOGIN x y\nb SELECT INBOX\n* 1 EXISTS")
    #expect(logText(Array(store.lines.prefix(1)), dataOnly: false).hasSuffix(" C: a LOGIN x y"))
}

@MainActor @Test func openSessionsComeFirst() {
    let store = ConnectionsStore()
    store.session(["id": "imap-1", "kind": "imap", "number": 1, "type": "open"])
    store.session(["id": "imap-2", "kind": "imap", "number": 2, "type": "open"])
    store.session(["id": "imap-1", "type": "close"])
    #expect(store.ordered.map(\.id) == ["imap-2", "imap-1"])
    #expect(store.ordered.last?.closed == true)
    store.clearClosed()
    #expect(store.ordered.map(\.id) == ["imap-2"])
}

@MainActor @Test func sessionsAndLinesKeepTheSidecarsTitle() {
    let store = ConnectionsStore()
    store.session(["id": "imap-3", "title": "IMAP 3", "kind": "imap", "type": "open"])
    store.session(["id": "imap-3", "type": "update"])
    #expect(store.sessions.first?.title == "IMAP 3")
    store.trace(["id": "imap-3", "title": "IMAP 3", "direction": "in", "text": "A LOGIN\r\n"])
    store.trace(["id": "app", "direction": "ui", "text": "Started"])
    #expect(store.lines.map(\.title) == ["IMAP 3", "app"])
    #expect(store.lines.first?.lower == "a login")
}

@MainActor @Test func theLogIsTrimmedInBatches() {
    let store = ConnectionsStore()
    let text = (0..<ConnectionsStore.maxLines).map { "line \($0)" }.joined(separator: "\n")
    store.trace(["id": "imap-1", "text": text])
    #expect(store.lines.count == ConnectionsStore.maxLines)
    #expect(store.resetGeneration == 0)
    store.trace(["id": "imap-1", "text": "one more"])
    #expect(store.lines.count == ConnectionsStore.keptLines)
    #expect(store.resetGeneration == 1)
    #expect(store.lines.last?.text == "one more")
    #expect(store.lines.last?.seq == ConnectionsStore.maxLines)
}
