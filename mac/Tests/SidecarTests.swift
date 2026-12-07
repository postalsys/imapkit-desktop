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
