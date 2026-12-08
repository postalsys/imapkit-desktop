// The logic of the Structure editor that needs no window: the sidecar's messageStructure (docs/protocol.md, The
// Structure view) as values, the Outline rows with their folding and filter, the golden text of the rows
// (shell/fixtures/structure/README.md), and the Wire text from the sidecar's wireLines with the hints and the folded
// parts left out as asked. The sidecar gives the tree, the shares, the labels and the problems' words; nothing here
// parses IMAP. Unit tests cover it (mac/Tests).
import Foundation

/// A problem of a part: the sidecar's `{ id, level, detail?, text }`
struct PartProblem: Equatable {
    let id: String
    let warning: Bool
    /// the words of the problem with its detail, from the sidecar
    let text: String

    init(_ data: [String: Any]) {
        id = data["id"] as? String ?? ""
        warning = data["level"] as? String == "warning"
        text = data["text"] as? String ?? id
    }

    /// "Warning: ..." or "Info: ...", as the problems list says it to VoiceOver
    var spoken: String { "\(warning ? Words.problemWarning : Words.problemInfo): \(text)" }
}

/// A part of the message: one entry of the sidecar's `flat` list
struct StructureNode {
    let index: Int
    let part: String
    let section: String
    let depth: Int
    let type: String
    let id: String?
    let encoding: String?
    let size: Int?
    let lines: Int?
    let disposition: String?
    let filename: String?
    let details: String
    let fetch: [String]
    let command: String?
    let envelope: [(label: String, value: String?)]?
    let problems: [PartProblem]
    let wire: String?
    /// the tree from the sidecar: the part this one is in, its parts, and the index after its last descendant
    let parent: Int?
    let children: [Int]
    let end: Int
    /// the part's size as a share of the whole message, for the size bar
    let share: Double
    /// what VoiceOver reads for the row, problems included
    let label: String

    init(index: Int, _ data: [String: Any]) {
        self.index = index
        part = data["part"] as? String ?? ""
        section = data["section"] as? String ?? part
        depth = data["depth"] as? Int ?? 0
        type = data["type"] as? String ?? ""
        id = data["id"] as? String
        encoding = data["encoding"] as? String
        size = data["size"] as? Int
        lines = data["lines"] as? Int
        disposition = data["disposition"] as? String
        filename = data["filename"] as? String
        details = data["details"] as? String ?? ""
        fetch = data["fetch"] as? [String] ?? []
        command = data["command"] as? String
        envelope = (data["envelope"] as? [[String: Any]]).map { $0.map { ($0["label"] as? String ?? "", $0["value"] as? String) } }
        problems = (data["problems"] as? [[String: Any]] ?? []).map(PartProblem.init)
        wire = data["wire"] as? String
        parent = data["parent"] as? Int
        children = data["children"] as? [Int] ?? []
        end = data["end"] as? Int ?? index + 1
        share = data["share"] as? Double ?? 0
        label = data["label"] as? String ?? type
    }

    var majorType: String { String(type.prefix { $0 != "/" }) }
    /// a part with parts of its own: a multipart, or an embedded message with its body
    var canFold: Bool { !children.isEmpty }

    /// The golden line of the part (shell/fixtures/structure/README.md)
    var goldenLine: String {
        func field(_ value: Any?) -> String {
            switch value {
            case let text as String: text.isEmpty ? "-" : text
            case let number as Int: String(number)
            default: "-"
            }
        }
        return [
            field(part), String(depth), field(type), field(encoding), field(size), field(lines), field(details),
            field(problems.map(\.id).joined(separator: ",")),
        ].joined(separator: " | ")
    }

    /// Whether the filter (type, file name or Content-ID, any case) finds the part
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return [type, filename ?? "", id ?? ""].contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// A row of the Outline: a part, the envelope of an embedded message, or one field of that envelope
enum OutlineRow: Hashable {
    case part(Int)
    case envelope(Int)
    case field(Int, Int)

    var node: Int {
        switch self {
        case .part(let index), .envelope(let index), .field(let index, _): index
        }
    }
}

/// The sidecar's messageStructure of one message
struct StructureDocument {
    let nodes: [StructureNode]
    let bodystructure: String
    let wireLines: [[String: Any]]
    let headers: [(name: String, value: String)]
    let warnings: Int
    let infos: Int

    init(_ data: [String: Any]) {
        nodes = (data["flat"] as? [[String: Any]] ?? []).enumerated().map { StructureNode(index: $0.offset, $0.element) }
        bodystructure = data["bodystructure"] as? String ?? ""
        wireLines = data["wireLines"] as? [[String: Any]] ?? []
        headers = (data["headers"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["value"] as? String ?? "") }
        let counts = data["problemCounts"] as? [String: Any]
        warnings = counts?["warning"] as? Int ?? 0
        infos = counts?["info"] as? Int ?? 0
    }

    /// The parts a part is in, the nearest first, by the sidecar's parents
    func ancestors(of index: Int) -> [Int] {
        var result: [Int] = []
        var current = nodes[index].parent
        while let parent = current {
            result.append(parent)
            current = nodes[parent].parent
        }
        return result
    }

    /// The golden text of the rows: a line each, every line ends with LF
    var goldenText: String { nodes.map { $0.goldenLine + "\n" }.joined() }

    /// Every problem of the message with its part, in tree order
    var problems: [(node: Int, problem: PartProblem)] {
        nodes.flatMap { node in node.problems.map { (node.index, $0) } }
    }

    /// "2 warnings, 1 info" in the table's words, "No problems" without any
    var problemSummary: String {
        func count(_ number: Int, one: String, many: String) -> String? {
            number == 0 ? nil : number == 1 ? one : many.replacingOccurrences(of: "{n}", with: String(number))
        }
        let parts = [
            count(warnings, one: Words.problemsWarningOne, many: Words.problemsWarnings), count(infos, one: Words.problemsInfoOne, many: Words.problemsInfos),
        ]
        return parts.contains { $0 != nil } ? parts.compactMap { $0 }.joined(separator: ", ") : Words.problemsNone
    }

    /// The rows the Outline shows: every part that is in no folded part; an embedded message's envelope as a row of
    /// its own, with its fields while it is open. A filter shows the parts it finds with the parts they are in, and
    /// no envelopes
    func rows(folded: Set<Int>, openEnvelopes: Set<Int>, filter: String = "") -> [OutlineRow] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            var shown = Set<Int>()
            for node in nodes where node.matches(query) {
                shown.insert(node.index)
                shown.formUnion(ancestors(of: node.index))
            }
            return nodes.filter { shown.contains($0.index) }.map { .part($0.index) }
        }
        var rows: [OutlineRow] = []
        var index = 0
        // tree order is flat order: a folded part skips to the end of its descendants
        while index < nodes.count {
            let node = nodes[index]
            rows.append(.part(index))
            if folded.contains(index) {
                index = node.end
                continue
            }
            if let envelope = node.envelope {
                rows.append(.envelope(index))
                if openEnvelopes.contains(index) { rows += envelope.indices.map { .field(index, $0) } }
            }
            index += 1
        }
        return rows
    }

    /// The part of an attachment of the Message view, by its file name and type, for the links between the two
    func node(forAttachment filename: String, type: String) -> Int? {
        nodes.first { $0.filename == filename && $0.type == type.lowercased() }?.index
    }
}

// MARK: - Wire

/// What a piece of the Wire text is, for its color
enum WireKind: Equatable {
    case bracket, string, number, nilValue, hint, ellipsis
    /// a media type token in the color of its family ([colors.structure])
    case type(String)
}

/// The text of Wire from the sidecar's wireLines: the hints when they are on, the lines of a folded part left out
/// (its opening line ends with an ellipsis), a literal's CRLF as a ↵ mark
struct WireDocument {
    private(set) var text = ""
    private(set) var runs: [(range: NSRange, kind: WireKind)] = []
    /// the UTF-16 offsets of each part's own brackets: the first on its opening line, the last on its closing line
    private(set) var brackets: [Int: (open: Int, close: Int)] = [:]
    /// where each shown line starts (UTF-16 offset), its indent in levels and the part it belongs to
    private(set) var lineStarts: [Int] = []
    private(set) var lineIndents: [Int] = []
    private(set) var lineParts: [Int] = []
    /// the part whose opening bracket is on a shown line
    private(set) var opening: [Int: Int] = [:]
    private var length = 0

    init(_ document: StructureDocument, hints: Bool, folded: Set<Int> = []) {
        let lines = document.wireLines
        // the lines that open and close each part, to leave out what a folded part holds
        var opens: [Int: Int] = [:]
        var closes: [Int: Int] = [:]
        for (number, line) in lines.enumerated() {
            guard let part = line["part"] as? Int else { continue }
            if line["opens"] as? Bool == true, opens[part] == nil { opens[part] = number }
            if line["closes"] as? Bool == true { closes[part] = number }
        }
        var hidden = IndexSet()
        for part in folded {
            if let first = opens[part], let last = closes[part], last > first + 1 { hidden.insert(integersIn: (first + 1)..<last) }
        }
        var open: [Int: Int] = [:]
        for (number, line) in lines.enumerated() where !hidden.contains(number) {
            let part = line["part"] as? Int ?? 0
            if !lineStarts.isEmpty { emit("\n", nil) }
            lineStarts.append(length)
            lineIndents.append(line["indent"] as? Int ?? 0)
            lineParts.append(part)
            emit(String(repeating: "  ", count: line["indent"] as? Int ?? 0), nil)
            var firstBracket: Int?
            var lastBracket: Int?
            for piece in line["pieces"] as? [[String: Any]] ?? [] {
                let kind = piece["kind"] as? String ?? ""
                if kind == "hint", !hints { continue }
                let text = (piece["text"] as? String ?? "").replacingOccurrences(of: "\r\n", with: "\u{21B5}")
                if kind == "bracket" {
                    if firstBracket == nil { firstBracket = length }
                    lastBracket = length
                }
                emit(text, Self.kind(kind, family: piece["family"] as? String))
            }
            if line["opens"] as? Bool == true, let firstBracket {
                opening[lineStarts.count - 1] = part
                open[part] = firstBracket
                if folded.contains(part), let last = closes[part], last > number + 1 { emit(" \u{2026} ", .ellipsis) }
            }
            if line["closes"] as? Bool == true, let lastBracket, let start = open[part] { brackets[part] = (start, lastBracket) }
        }
    }

    private static func kind(_ name: String, family: String?) -> WireKind? {
        switch name {
        case "bracket": .bracket
        case "string": .string
        case "number": .number
        case "nil": .nilValue
        case "hint": .hint
        case "type": .type(family ?? "multipart")
        default: nil
        }
    }

    private mutating func emit(_ piece: String, _ kind: WireKind?) {
        let count = (piece as NSString).length
        if let kind { runs.append((NSRange(location: length, length: count), kind)) }
        text += piece
        length += count
    }

    /// The text without the hints and with the literals' CRLF back, as Copy gives it
    func plain(_ range: NSRange) -> String {
        let text = NSMutableString(string: (self.text as NSString).substring(with: range))
        for run in runs.reversed() where run.kind == .hint {
            let cut = NSIntersectionRange(run.range, range)
            guard cut.length > 0 else { continue }
            text.deleteCharacters(in: NSRange(location: cut.location - range.location, length: cut.length))
        }
        return (text as String).replacingOccurrences(of: "\u{21B5}", with: "\r\n")
    }

    /// The part of the line an offset is on
    func part(at offset: Int) -> Int? {
        lineParts.isEmpty ? nil : lineParts[line(of: offset)]
    }

    /// The line an offset is on
    func line(of offset: Int) -> Int {
        var low = 0
        var high = max(0, lineStarts.count - 1)
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }
}
