// The logic of the Structure editor that needs no window: the sidecar's parts (messageStructure) as values, the
// Outline rows with their folding and filter, the golden text of the rows (shell/fixtures/structure/README.md), the
// Wire document laid out from `list`, and the words VoiceOver reads. Unit tests cover them (mac/Tests).
import Foundation

/// A problem of a part: the sidecar's `{ id, level, detail? }`, the words from the table (structureProblems)
struct PartProblem: Equatable {
    let id: String
    let warning: Bool
    let detail: String?

    init(_ data: [String: Any]) {
        id = data["id"] as? String ?? ""
        warning = data["level"] as? String == "warning"
        detail = data["detail"] as? String
    }

    /// "Unknown Content-Transfer-Encoding: x-uuencode"
    var text: String {
        let words = structureProblems.first { $0.id == id }?.text ?? id
        return detail.map { "\(words): \($0)" } ?? words
    }

    /// "Warning: ..." or "Info: ...", as the inspector and VoiceOver say it
    var spoken: String { "\(warning ? Words.problemWarning : Words.problemInfo): \(text)" }
}

/// A part of the message: one entry of the sidecar's `flat` list (docs/protocol.md, The Structure view)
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
    let listPath: [Int]
    let wire: String?
    /// the part this one is in (from the depths of the flat list), nil for the top
    var parent: Int?
    var children: [Int] = []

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
        listPath = data["listPath"] as? [Int] ?? []
        wire = data["wire"] as? String
    }

    var majorType: String { String(type.prefix { $0 != "/" }) }
    var isMultipart: Bool { majorType == "multipart" }
    /// a part with parts of its own: a multipart, or an embedded message with its body
    var canFold: Bool { !children.isEmpty }
    /// a part a reader sees as a file: an attachment, an image, or a part with a file name
    var isFileLike: Bool { disposition == "attachment" || majorType == "image" || filename != nil }

    /// The golden line of the part (shell/fixtures/structure/README.md)
    var goldenLine: String {
        func field(_ value: Any?) -> String {
            switch value {
            case let text as String: text.isEmpty ? "-" : text
            case let number as Int: String(number)
            default: "-"
            }
        }
        return [field(part), String(depth), field(type), field(encoding), field(size), field(lines), field(details),
                field(problems.map(\.id).joined(separator: ","))].joined(separator: " | ")
    }

    /// What VoiceOver reads for the row: "1.2.2, image/png, inline, logo.png, 96 bytes, base64", then the problems
    var spoken: String {
        let size = self.size.map(sizeText)
        let fields: [String?] = [part.isEmpty ? nil : part, type, disposition, filename, size, encoding]
        return (fields.compactMap { $0 } + problems.map(\.spoken)).joined(separator: ", ")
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
    let list: Any?
    let bodystructure: String
    let headers: [(name: String, value: String)]
    /// the sizes of the parts the message is made of (the sized parts that are in no sized part), for the size bars
    let totalSize: Int

    init(_ data: [String: Any]) {
        var nodes = (data["flat"] as? [[String: Any]] ?? []).enumerated().map { StructureNode(index: $0.offset, $0.element) }
        // the parent of a part is the last part before it one level up
        var stack: [Int] = []
        for index in nodes.indices {
            while let last = stack.last, nodes[last].depth >= nodes[index].depth { stack.removeLast() }
            if let parent = stack.last {
                nodes[index].parent = parent
                nodes[parent].children.append(index)
            }
            stack.append(index)
        }
        self.nodes = nodes
        list = data["list"]
        bodystructure = data["bodystructure"] as? String ?? ""
        headers = (data["headers"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["value"] as? String ?? "") }
        totalSize = max(1, nodes.filter { node in
            node.size != nil && !Self.ancestors(of: node.index, in: nodes).contains { nodes[$0].size != nil }
        }.compactMap(\.size).reduce(0, +))
    }

    private static func ancestors(of index: Int, in nodes: [StructureNode]) -> [Int] {
        var result: [Int] = []
        var current = nodes[index].parent
        while let parent = current {
            result.append(parent)
            current = nodes[parent].parent
        }
        return result
    }

    func ancestors(of index: Int) -> [Int] { Self.ancestors(of: index, in: nodes) }

    /// The golden text of the rows: a line each, every line ends with LF
    var goldenText: String { nodes.map { $0.goldenLine + "\n" }.joined() }

    /// Every problem of the message with its part, in tree order
    var problems: [(node: Int, problem: PartProblem)] {
        nodes.flatMap { node in node.problems.map { (node.index, $0) } }
    }

    /// "2 warnings, 1 info" in the table's words, "No problems" without any
    var problemSummary: String {
        let warnings = problems.filter(\.problem.warning).count
        let infos = problems.count - warnings
        func count(_ number: Int, one: String, many: String) -> String? {
            number == 0 ? nil : number == 1 ? one : many.replacingOccurrences(of: "{n}", with: String(number))
        }
        let parts = [count(warnings, one: Words.problemsWarningOne, many: Words.problemsWarnings), count(infos, one: Words.problemsInfoOne, many: Words.problemsInfos)]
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
        func add(_ index: Int) {
            rows.append(.part(index))
            let node = nodes[index]
            guard !folded.contains(index) else { return }
            if let envelope = node.envelope {
                rows.append(.envelope(index))
                if openEnvelopes.contains(index) { rows += envelope.indices.map { .field(index, $0) } }
            }
            node.children.forEach(add)
        }
        if !nodes.isEmpty { add(0) }
        return rows
    }

    /// The part of an attachment of the Message view, by its file name and type, for the links between the two
    func node(forAttachment filename: String, type: String, skipping used: Set<Int> = []) -> Int? {
        nodes.first { $0.filename == filename && $0.type == type.lowercased() && !used.contains($0.index) }?.index
    }
}

// MARK: - Wire

/// What a piece of the Wire text is, for its color
enum WireKind: Equatable {
    case bracket, string, number, nilValue, hint, ellipsis
    /// a media type token in the color of its major type
    case type(String)
}

/// The BODYSTRUCTURE laid out for reading: one part per block, the nested parts indented, the closing fields of a
/// multipart on a line of their own; with the hints, the positional fields have their names before them
struct WireDocument {
    private(set) var text = ""
    private(set) var runs: [(range: NSRange, kind: WireKind)] = []
    /// the UTF-16 offsets of the brackets that open and close each part (by node index)
    private(set) var brackets: [Int: (open: Int, close: Int)] = [:]
    /// the first and the last line of each part
    private(set) var lines: [Int: (first: Int, last: Int)] = [:]
    /// where each line starts (UTF-16 offset) and its indent in levels
    private(set) var lineStarts: [Int] = [0]
    private(set) var lineIndents: [Int] = [0]
    /// the part whose opening bracket is on a line
    private(set) var opening: [Int: Int] = [:]

    private var length = 0
    private let nodes: [StructureNode]
    private let byPath: [[Int]: Int]
    private let hints: Bool
    private let folded: Set<Int>

    init(_ document: StructureDocument, hints: Bool, folded: Set<Int> = []) {
        nodes = document.nodes
        byPath = Dictionary(document.nodes.map { ($0.listPath, $0.index) }, uniquingKeysWith: { first, _ in first })
        self.hints = hints
        self.folded = folded
        if let list = document.list { writePart(list, path: [], indent: 0) }
    }

    /// The text without the hints, as Copy gives it
    func plain(_ range: NSRange) -> String {
        let text = NSMutableString(string: (self.text as NSString).substring(with: range))
        for run in runs.reversed() where run.kind == .hint {
            let cut = NSIntersectionRange(run.range, range)
            guard cut.length > 0 else { continue }
            text.deleteCharacters(in: NSRange(location: cut.location - range.location, length: cut.length))
        }
        return text as String
    }

    /// The innermost part whose brackets hold the offset
    func part(at offset: Int) -> Int? {
        brackets.filter { $0.value.open <= offset && offset <= $0.value.close }.max { nodes[$0.key].depth < nodes[$1.key].depth }?.key
    }

    /// The line an offset is on
    func line(of offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private mutating func emit(_ piece: String, _ kind: WireKind?) {
        let count = (piece as NSString).length
        if let kind { runs.append((NSRange(location: length, length: count), kind)) }
        text += piece
        length += count
    }

    private mutating func newline(_ indent: Int) {
        emit("\n", nil)
        lineStarts.append(length)
        lineIndents.append(indent)
        emit(String(repeating: "  ", count: indent), nil)
    }

    private mutating func hint(_ name: String) {
        if hints { emit(name + ": ", .hint) }
    }

    private mutating func value(_ value: Any?, kind: WireKind? = nil) {
        switch value {
        case let list as [Any]:
            emit("(", .bracket)
            for (index, item) in list.enumerated() {
                if index > 0 { emit(" ", nil) }
                self.value(item)
            }
            emit(")", .bracket)
        case let text as String:
            let quoted = "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n") + "\""
            emit(quoted, kind ?? .string)
        case let number as NSNumber:
            emit(number.stringValue, .number)
        default:
            emit("NIL", .nilValue)
        }
    }

    private mutating func writePart(_ item: Any, path: [Int], indent: Int) {
        guard let list = item as? [Any] else { return value(item) }
        let node = byPath[path]
        let open = length
        if let node { opening[lineStarts.count - 1] = node }
        if list.first is [Any] {
            writeMultipart(list, path: path, indent: indent, node: node)
        } else {
            writeLeaf(list, path: path, indent: indent, node: node)
        }
        if let node {
            brackets[node] = (open, length - 1)
            lines[node] = (line(of: open), lineStarts.count - 1)
        }
    }

    /// A multipart: its parts one level in, then its subtype and extension fields closing it at its own level
    private mutating func writeMultipart(_ list: [Any], path: [Int], indent: Int, node: Int?) {
        let count = list.prefix { $0 is [Any] }.count
        let rest = Array(list.dropFirst(count))
        emit("(", .bracket)
        if let node, folded.contains(node) {
            emit("\u{2026} ", .ellipsis)
        } else {
            for index in 0..<count {
                newline(indent + 1)
                writePart(list[index], path: path + [index], indent: indent + 1)
            }
            newline(indent)
        }
        // subtype, parameters (named when NIL, so every positional NIL is), then disposition, language and location
        let names = [nil, StructureHints.params, StructureHints.disposition, StructureHints.language, StructureHints.location]
        for (index, field) in rest.enumerated() {
            if index > 0 { emit(" ", nil) }
            if index < names.count, let name = names[index], index > 1 || field is NSNull { hint(name) }
            value(field, kind: index == 0 ? .type("multipart") : nil)
        }
        emit(")", .bracket)
    }

    /// A leaf part on one line, an embedded message with its body in a block of its own
    private mutating func writeLeaf(_ list: [Any], path: [Int], indent: Int, node: Int?) {
        let major = (list.first as? String ?? "").lowercased()
        let subtype = (list.count > 1 ? list[1] as? String ?? "" : "").uppercased()
        let message = major == "message" && (subtype == "RFC822" || subtype == "GLOBAL") && list.count > 8 && list[8] is [Any]
        var names: [String?] = [StructureHints.type, StructureHints.subtype, StructureHints.params, StructureHints.id, StructureHints.description,
                                StructureHints.encoding, StructureHints.size]
        if message { names += [StructureHints.envelope, StructureHints.body, StructureHints.lines] } else if major == "text" { names.append(StructureHints.lines) }
        names += [StructureHints.md5, StructureHints.disposition, StructureHints.language, StructureHints.location]
        emit("(", .bracket)
        let foldedMessage = message && node.map(folded.contains) == true
        for (index, field) in list.enumerated() {
            if foldedMessage, index > 1 {
                emit(" \u{2026}", .ellipsis)
                break
            }
            // the body of a message starts a block of its own (under its hint), what follows it a line
            if index > 0, !(message && (index == 8 || index == 9)) { emit(" ", nil) }
            if message, index == 8 {
                if hints {
                    emit(" ", nil)
                    emit(StructureHints.body + ":", .hint)
                }
                newline(indent + 1)
                writePart(field, path: path + [8], indent: indent + 1)
                newline(indent + 1)
                continue
            }
            // the type and subtype and a list of parameters speak for themselves, a NIL is named
            if index > 2 || (index == 2 && field is NSNull), index < names.count, let name = names[index] { hint(name) }
            value(field, kind: index < 2 ? .type(major) : nil)
        }
        emit(")", .bracket)
    }
}
