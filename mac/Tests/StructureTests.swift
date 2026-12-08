// The Structure editor's rows and Wire text from the sidecar's data: every fixture of shell/fixtures/structure gives
// its golden Outline text. The data is the sidecar's messageStructure of each fixture, which scripts/structure-json.mjs
// writes into the folder STRUCTURE_JSON names (CI runs it first); without the variable the test runs the script
// itself (node on the PATH, sidecar/ with its npm packages).
import Foundation
import Testing

@testable import ImapKitDesktopKit

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let fixtures = root.appendingPathComponent("shell/fixtures/structure")

/// node from the PATH, as npm finds it
private func nodeBinary() -> URL? {
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
    return paths.map { URL(fileURLWithPath: $0).appendingPathComponent("node") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

/// The folder of the fixtures' structures: STRUCTURE_JSON, or one the script writes now
private let structureFolder: URL? = {
    if let folder = ProcessInfo.processInfo.environment["STRUCTURE_JSON"] { return URL(fileURLWithPath: folder) }
    guard let node = nodeBinary() else { return nil }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("imapkit-structure-json-\(ProcessInfo.processInfo.processIdentifier)")
    let script = Process()
    script.executableURL = node
    script.arguments = [root.appendingPathComponent("scripts/structure-json.mjs").path, folder.path]
    guard (try? script.run()) != nil else { return nil }
    script.waitUntilExit()
    return script.terminationStatus == 0 ? folder : nil
}()

/// The messageStructure of every fixture, by name
private func fixtureStructures() throws -> [(name: String, data: [String: Any])] {
    let folder = try #require(structureFolder, "no structures: set STRUCTURE_JSON (node scripts/structure-json.mjs <folder>)")
    let names = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".eml") }.sorted().map { String($0.dropLast(4)) }
    return try names.map { name in
        let data = try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
        return (name, try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]))
    }
}

@Test func everyFixtureGivesItsGoldenOutline() throws {
    let structures = try fixtureStructures()
    #expect(structures.count >= 13)
    for (name, data) in structures {
        let golden = try String(contentsOf: fixtures.appendingPathComponent(name + ".outline.txt"), encoding: .utf8)
        #expect(StructureDocument(data).goldenText == golden, "\(name)")
    }
    // the Wire text without its hints is the BODYSTRUCTURE pretty-printed: the same tokens in the same order
    for (name, data) in structures {
        let document = StructureDocument(data)
        let wire = WireDocument(document, hints: true)
        let plain = wire.plain(NSRange(location: 0, length: (wire.text as NSString).length))
        let squeeze = { (text: String) in text.filter { !$0.isWhitespace && $0 != "\"" && $0 != "\\" } }
        #expect(squeeze(plain) == squeeze(document.bodystructure), "\(name)")
        // every part with a number opens on a line of its own and closes after it opens
        for node in document.nodes where node.wire != nil {
            let brackets = try #require(wire.brackets[node.index], "\(name) \(node.part)")
            #expect(brackets.open < brackets.close)
        }
    }
}

@Test func theRowsFoldFilterAndSpeak() throws {
    let structures = try fixtureStructures()
    let invoice = StructureDocument(try #require(structures.first { $0.name == "mixed-alternative-related" }?.data))
    let related = try #require(invoice.nodes.first { $0.part == "1.2" }?.index)
    #expect(invoice.rows(folded: [], openEnvelopes: []).count == 7)
    #expect(invoice.rows(folded: [related], openEnvelopes: []).count == 5)
    // the filter finds a file name with the parts it is in
    #expect(invoice.rows(folded: [related], openEnvelopes: [], filter: "LOGO").map(\.node).map { invoice.nodes[$0].part } == ["", "1", "1.2", "1.2.2"])
    #expect(invoice.nodes.first { $0.part == "1.2.2" }?.label == "1.2.2, image/png, inline, logo.png, 96 bytes, base64")
    #expect(invoice.problemSummary == Words.problemsNone)
    let cid = StructureDocument(try #require(structures.first { $0.name == "unmatched-cid" }?.data))
    #expect(cid.problemSummary == "2 warnings, 1 info")
    #expect(cid.nodes[1].problems.first?.text == "cid: reference that no part matches: missing@example.com")
    // an embedded message has its envelope as a row, its fields while it is open
    let forward = StructureDocument(try #require(structures.first { $0.name == "forward-chain" }?.data))
    let message = try #require(forward.nodes.first { $0.part == "2" }?.index)
    #expect(forward.rows(folded: [], openEnvelopes: []).contains(.envelope(message)))
    #expect(forward.rows(folded: [], openEnvelopes: [message]).filter { if case .field(message, _) = $0 { true } else { false } }.count == 10)
    // Wire folds a part to an ellipsis, and the hints go
    let folded = WireDocument(invoice, hints: false, folded: [related])
    // the folded part keeps its opening and closing lines, an ellipsis between
    #expect(folded.text.contains("( \u{2026} \n") && folded.text.contains("\"RELATED\""))
    #expect(!folded.text.contains("\"HTML\""))
    #expect(!folded.text.contains("size:"))
}
