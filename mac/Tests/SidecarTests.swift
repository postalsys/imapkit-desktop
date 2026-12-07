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
