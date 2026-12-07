// The logic of the Messages section that needs no window: the sidecar's mailboxes and message summaries as values,
// the folder tree, the search and the order of the list, the texts of the dates, sizes and the SMTP envelope, and the
// content rules of the preview's web view. Unit tests cover them (mac/Tests).
import Foundation

/// The path the sidecar takes for the Outbox in the methods that take a mailbox path (OUTBOX in sidecar/src/outbox.js)
let outboxPath = "\\Outbox"

/// A mailbox of the sidecar's `mailboxes` method
struct MailboxInfo: Equatable {
    var path: String
    var name: String
    var parent: String?
    var delimiter: String
    var messages: Int
    var unseen: Int
    var specialUse: String?
    var selectable: Bool
    var canRename: Bool
    var canDelete: Bool

    init?(_ data: [String: Any]) {
        guard let path = data["path"] as? String else { return nil }
        self.path = path
        name = data["name"] as? String ?? path
        parent = data["parent"] as? String
        delimiter = data["delimiter"] as? String ?? "/"
        messages = data["messages"] as? Int ?? 0
        unseen = data["unseen"] as? Int ?? 0
        specialUse = data["specialUse"] as? String
        selectable = data["selectable"] as? Bool ?? true
        canRename = data["canRename"] as? Bool ?? false
        canDelete = data["canDelete"] as? Bool ?? false
    }

    /// The icon of shell/icons for the mailbox: by its special use, the Inbox by its path
    var icon: String {
        if path.uppercased() == "INBOX" { return "mail_inbox" }
        switch specialUse {
        case "\\Sent": return "send"
        case "\\Drafts": return "drafts"
        case "\\Trash": return "delete"
        case "\\Junk": return "mail_prohibited"
        case "\\Archive", "\\All": return "archive"
        default: return "folder"
        }
    }
}

/// A mailbox with the mailboxes in it, for the folder list
final class MailboxNode {
    let info: MailboxInfo
    var children: [MailboxNode] = []

    init(_ info: MailboxInfo) {
        self.info = info
    }
}

/// The mailboxes as a tree, in the sidecar's order; a mailbox whose parent is missing goes to the top
func mailboxTree(_ mailboxes: [MailboxInfo]) -> [MailboxNode] {
    let nodes = mailboxes.map(MailboxNode.init)
    let byPath = Dictionary(nodes.map { ($0.info.path, $0) }, uniquingKeysWith: { first, _ in first })
    var roots: [MailboxNode] = []
    for node in nodes {
        if let parent = node.info.parent, let parentNode = byPath[parent], parentNode !== node {
            parentNode.children.append(node)
        } else {
            roots.append(node)
        }
    }
    return roots
}

/// A message of the sidecar's `messages` method, a row of the list
struct MessageSummary: Equatable {
    var uid: Int
    var flags: [String]
    var size: Int
    var from: String
    var fromName: String
    var to: String
    var subject: String
    var received: Date?
    var hasAttachments: Bool

    init?(_ data: [String: Any]) {
        guard let uid = data["uid"] as? Int else { return nil }
        self.uid = uid
        flags = data["flags"] as? [String] ?? []
        size = data["size"] as? Int ?? 0
        from = data["from"] as? String ?? ""
        fromName = data["fromName"] as? String ?? ""
        to = data["to"] as? String ?? ""
        subject = data["subject"] as? String ?? ""
        received = (data["received"] as? String).flatMap(parseISODate)
        hasAttachments = data["hasAttachments"] as? Bool ?? false
    }

    var seen: Bool { flags.contains("\\Seen") }
    var flagged: Bool { flags.contains("\\Flagged") }

    /// What the From column shows: the sender's name, or the address when it has none
    var sender: String { fromName.isEmpty ? from : fromName }
}

/// An ISO 8601 date of the sidecar, with or without fractions of a second
func parseISODate(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
}

/// The messages that match the search field: every word in the sender, the subject or the recipients, ignoring case
/// and accents
func filterMessages(_ messages: [MessageSummary], _ query: String) -> [MessageSummary] {
    let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return messages }
    return messages.filter { message in
        let haystack = [message.fromName, message.from, message.subject, message.to].joined(separator: "\n")
        return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// The columns the list sorts by
enum MessageSort: String {
    case date, sender, subject, size, flagged, unread
}

/// The messages in the order of a column; ties go by date, newest first, then by UID
func sortMessages(_ messages: [MessageSummary], by key: MessageSort = .date, ascending: Bool = false) -> [MessageSummary] {
    func newer(_ a: MessageSummary, _ b: MessageSummary) -> Bool {
        let first = a.received ?? .distantPast
        let second = b.received ?? .distantPast
        return first != second ? first > second : a.uid > b.uid
    }
    func compare(_ a: MessageSummary, _ b: MessageSummary) -> ComparisonResult {
        switch key {
        case .date:
            let first = a.received ?? .distantPast
            let second = b.received ?? .distantPast
            if first != second { return first < second ? .orderedAscending : .orderedDescending }
            return a.uid == b.uid ? .orderedSame : a.uid < b.uid ? .orderedAscending : .orderedDescending
        case .sender: return a.sender.localizedStandardCompare(b.sender)
        case .subject: return a.subject.localizedStandardCompare(b.subject)
        case .size: return a.size == b.size ? .orderedSame : a.size < b.size ? .orderedAscending : .orderedDescending
        case .flagged: return a.flagged == b.flagged ? .orderedSame : a.flagged ? .orderedDescending : .orderedAscending
        case .unread: return a.seen == b.seen ? .orderedSame : a.seen ? .orderedAscending : .orderedDescending
        }
    }
    return messages.sorted { a, b in
        let order = compare(a, b)
        if order == .orderedSame { return newer(a, b) }
        return ascending ? order == .orderedAscending : order == .orderedDescending
    }
}

/// The date of a row: the time for today, then Yesterday, then the short date of the locale
func listDateText(_ date: Date?, now: Date = Date(), locale: Locale = .current, timeZone: TimeZone = .current) -> String {
    guard let date else { return "" }
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = locale
    calendar.timeZone = timeZone
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    if calendar.isDate(date, inSameDayAs: now) {
        formatter.dateStyle = .none
        formatter.timeStyle = .short
    } else {
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
    }
    return formatter.string(from: date)
}

/// The date of the reading pane's header, with the time
func headerDateText(_ date: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
    guard let date else { return "" }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.dateStyle = .long
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

/// A size as Finder writes it: 452 bytes, 12 KB, 1.2 MB
func sizeText(_ bytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: Int64(bytes))
}

/// The SMTP envelope of an Outbox message as the header shows it: MAIL FROM and RCPT TO, where the recipients of a
/// Bcc are the only trace of them. Nil without an envelope (a message of a mailbox)
func envelopeLines(_ envelope: [String: Any]?) -> (mailFrom: String, rcptTo: String)? {
    guard let envelope else { return nil }
    let from = envelope["from"] as? String ?? ""
    let to = envelope["to"] as? [String] ?? []
    return (from.isEmpty ? "<>" : from, to.isEmpty ? "none" : to.joined(separator: ", "))
}

/// The address a test account writes from: its user name when that is an address, else the name at imapkit.local,
/// the domain of the welcome message
func accountAddress(_ user: String) -> String {
    user.contains("@") ? user : "\(user)@imapkit.local"
}

/// The initials of a sender for the reading pane: the first letters of the first two words of the name, or the first
/// letter of the address
func senderInitials(_ from: String) -> String {
    let (name, address) = splitAddress(from)
    let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" }).filter { $0.first?.isLetter == true }
    if words.isEmpty {
        return address.first.map { String($0).uppercased() } ?? "?"
    }
    return words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
}

/// A file name for a message saved as .eml: its subject without the characters a file name can not have
func emlFileName(_ subject: String) -> String {
    let cleaned = subject.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)).joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    let name = cleaned.isEmpty ? "message" : String(cleaned.prefix(120))
    return name + ".eml"
}

/// The content rules of the preview's web view (WKContentRuleList): every load is blocked but the document itself
/// (about:blank of loadHTMLString) and embedded data: URLs. With remote pictures allowed, http and https images load
/// too. The document's own Content-Security-Policy says the same; the rules hold even if a message got past it
enum PreviewRules {
    static let blocked = "imapkit-preview-blocked-v1"
    static let remoteImages = "imapkit-preview-remote-images-v1"

    static func rules(remoteImages: Bool) -> [[String: Any]] {
        var rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
            ["trigger": ["url-filter": "^data:"], "action": ["type": "ignore-previous-rules"]],
            ["trigger": ["url-filter": "^about:"], "action": ["type": "ignore-previous-rules"]],
        ]
        if remoteImages {
            rules.append(["trigger": ["url-filter": "^https?://", "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]])
        }
        return rules
    }

    /// The rules as the JSON WebKit compiles
    static func json(remoteImages: Bool) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: rules(remoteImages: remoteImages), options: [.sortedKeys])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Whether a link of a message opens in the default browser or mail app: http, https and mailto only
func opensExternally(_ url: URL?) -> Bool {
    guard let scheme = url?.scheme?.lowercased() else { return false }
    return ["http", "https", "mailto"].contains(scheme)
}

/// A sender or recipient split into its display name and address: `"Name" <a@b>` is (Name, a@b), a bare address has
/// no name
func splitAddress(_ text: String) -> (name: String, address: String) {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close else {
        return ("", trimmed)
    }
    let name = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespaces))
    return (name, String(trimmed[trimmed.index(after: open)..<close]))
}

/// The reader's default look for a document of the sidecar: the system font and margins like the header's, put right
/// after the Content-Security-Policy, so the message's own styles come later and win. A document without the policy
/// is returned as it is (the policy has to stay the first thing in the head)
func readerDocument(_ html: String) -> String {
    let style = "<style>html{font-family:-apple-system,\"Helvetica Neue\",Helvetica,sans-serif;font-size:14px}body{margin:12px 14px}</style>"
    guard let policy = html.range(of: "http-equiv=\"Content-Security-Policy\""), let end = html.range(of: ">", range: policy.upperBound..<html.endIndex) else {
        return html
    }
    return html.replacingCharacters(in: end.upperBound..<end.upperBound, with: style)
}
