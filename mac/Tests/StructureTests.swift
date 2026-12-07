// The Structure editor's rows and Wire text from the sidecar's data: every fixture of shell/fixtures/structure gives
// its golden Outline text, read from a sidecar started from this checkout (sidecar/ needs its npm packages)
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

/// The messageStructure of every fixture, by name, from a sidecar that imported the samples into the INBOX
@MainActor private func fixtureStructures() async throws -> [(name: String, data: [String: Any])] {
    let node = try #require(nodeBinary(), "node is not on the PATH")
    let data = FileManager.default.temporaryDirectory.appendingPathComponent("imapkit-structure-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: data) }
    let sidecar = Sidecar(node: node, script: root.appendingPathComponent("sidecar/src/index.js"), dataDir: data, arguments: ["--no-autostart"])
    try sidecar.start()
    defer { sidecar.close() }
    let uids = try #require(try await sidecar.call("importSamples", ["path": "INBOX"]) as? [Int])
    let names = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".eml") }.sorted().map { String($0.dropLast(4)) }
    #expect(names.count == uids.count)
    var result: [(String, [String: Any])] = []
    for (name, uid) in zip(names, uids) {
        result.append((name, try #require(try await sidecar.call("messageStructure", ["path": "INBOX", "uid": uid]) as? [String: Any])))
    }
    return result
}

@MainActor @Test func everyFixtureGivesItsGoldenOutline() async throws {
    let structures = try await fixtureStructures()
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
        #expect(squeeze(plain) == squeeze(document.bodystructure.replacingOccurrences(of: "\\{\\d+\\}\r\n", with: "", options: .regularExpression)), "\(name)")
        // every part with a number opens on a line of its own and closes after it opens
        for node in document.nodes where node.wire != nil {
            let brackets = try #require(wire.brackets[node.index], "\(name) \(node.part)")
            #expect(brackets.open < brackets.close)
        }
    }
}

@MainActor @Test func theRowsFoldFilterAndSpeak() async throws {
    let structures = try await fixtureStructures()
    let invoice = StructureDocument(try #require(structures.first { $0.name == "mixed-alternative-related" }?.data))
    let related = try #require(invoice.nodes.first { $0.part == "1.2" }?.index)
    #expect(invoice.rows(folded: [], openEnvelopes: []).count == 7)
    #expect(invoice.rows(folded: [related], openEnvelopes: []).count == 5)
    // the filter finds a file name with the parts it is in
    #expect(invoice.rows(folded: [related], openEnvelopes: [], filter: "LOGO").map(\.node).map { invoice.nodes[$0].part } == ["", "1", "1.2", "1.2.2"])
    #expect(invoice.nodes.first { $0.part == "1.2.2" }?.spoken == "1.2.2, image/png, inline, logo.png, 96 bytes, base64")
    #expect(invoice.problemSummary == Words.problemsNone)
    let cid = StructureDocument(try #require(structures.first { $0.name == "unmatched-cid" }?.data))
    #expect(cid.problemSummary == "2 warnings, 1 info")
    #expect(cid.nodes[1].spoken.contains(", Warning: cid: reference that no part matches"))
    // an embedded message has its envelope as a row, its fields while it is open
    let forward = StructureDocument(try #require(structures.first { $0.name == "forward-chain" }?.data))
    let message = try #require(forward.nodes.first { $0.part == "2" }?.index)
    #expect(forward.rows(folded: [], openEnvelopes: []).contains(.envelope(message)))
    #expect(forward.rows(folded: [], openEnvelopes: [message]).filter { if case .field(message, _) = $0 { true } else { false } }.count == 10)
    // Wire folds a part to an ellipsis, and the hints go
    let folded = WireDocument(invoice, hints: false, folded: [related])
    #expect(folded.text.contains("(\u{2026} \"RELATED\""))
    #expect(!folded.text.contains("size:"))
}
