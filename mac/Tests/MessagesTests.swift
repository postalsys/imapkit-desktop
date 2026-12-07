// Unit tests of the logic of the Messages section (MessagesModel.swift)
import Foundation
import Testing
@testable import ImapKitDesktopKit

private func summary(_ uid: Int, from: String = "", subject: String = "", to: String = "", received: String? = nil, size: Int = 0,
                     flags: [String] = []) -> MessageSummary {
    var data: [String: Any] = ["uid": uid, "fromName": from, "from": from, "subject": subject, "to": to, "size": size, "flags": flags]
    if let received { data["received"] = received }
    return MessageSummary(data)!
}

@Test func previewRulesBlockEverythingButDataAndTheDocument() throws {
    let blocked = try #require(JSONSerialization.jsonObject(with: Data(PreviewRules.json(remoteImages: false).utf8)) as? [[String: Any]])
    #expect(blocked.count == 3)
    #expect((blocked[0]["trigger"] as? [String: Any])?["url-filter"] as? String == ".*")
    #expect((blocked[0]["action"] as? [String: Any])?["type"] as? String == "block")
    let allowed = blocked.dropFirst().map { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
    #expect(allowed == ["^data:", "^about:"])
    #expect(blocked.dropFirst().allSatisfy { ($0["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" })
    // WebKit's url-filter has no alternation, every pattern is a rule of its own
    #expect(!PreviewRules.json(remoteImages: false).contains("|"))
}

@Test func remotePicturesAllowHttpImagesOnly() throws {
    let rules = try #require(JSONSerialization.jsonObject(with: Data(PreviewRules.json(remoteImages: true).utf8)) as? [[String: Any]])
    #expect(rules.count == 4)
    let last = try #require(rules.last?["trigger"] as? [String: Any])
    #expect(last["url-filter"] as? String == "^https?://")
    #expect(last["resource-type"] as? [String] == ["image"])
    #expect((rules.last?["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules")
    #expect(PreviewRules.blocked != PreviewRules.remoteImages)
}

@Test func onlyWebAndMailLinksOpenOutside() {
    #expect(opensExternally(URL(string: "https://example.com/a")))
    #expect(opensExternally(URL(string: "HTTP://example.com")))
    #expect(opensExternally(URL(string: "mailto:a@example.com")))
    #expect(!opensExternally(URL(string: "file:///etc/passwd")))
    #expect(!opensExternally(URL(string: "javascript:alert(1)")))
    #expect(!opensExternally(URL(string: "about:blank#top")))
    #expect(!opensExternally(nil))
}

@Test func theReaderFontGoesAfterThePolicy() {
    let document = "<!doctype html><html><head><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"><style>x{}</style></head><body>Hi</body></html>"
    let shown = readerDocument(document)
    #expect(shown.contains("content=\"default-src 'none'\"><style>html{font-family:-apple-system"))
    #expect(shown.range(of: "Content-Security-Policy")!.lowerBound < shown.range(of: "font-family")!.lowerBound)
    #expect(shown.range(of: "font-family")!.lowerBound < shown.range(of: "<style>x{}")!.lowerBound)
    // without the policy nothing is added: the policy has to stay first
    #expect(readerDocument("<p>plain</p>") == "<p>plain</p>")
    #expect(readerDocument("") == "")
}

@Test func searchMatchesSenderSubjectAndRecipients() {
    let messages = [
        summary(1, from: "Alice Ärm", subject: "Quarterly report", to: "team@example.com"),
        summary(2, from: "Bob", subject: "Lunch", to: "carol@example.com"),
    ]
    #expect(filterMessages(messages, "").map(\.uid) == [1, 2])
    #expect(filterMessages(messages, "  ").map(\.uid) == [1, 2])
    #expect(filterMessages(messages, "alice").map(\.uid) == [1])
    #expect(filterMessages(messages, "arm").map(\.uid) == [1])
    #expect(filterMessages(messages, "LUNCH").map(\.uid) == [2])
    #expect(filterMessages(messages, "carol").map(\.uid) == [2])
    #expect(filterMessages(messages, "bob lunch").map(\.uid) == [2])
    #expect(filterMessages(messages, "bob report").isEmpty)
}

@Test func theListSortsNewestFirst() {
    let messages = [
        summary(1, from: "b", subject: "Beta", received: "2026-12-01T10:00:00.000Z", size: 300),
        summary(2, from: "a", subject: "alpha", received: "2026-12-03T10:00:00Z", size: 100, flags: ["\\Flagged"]),
        summary(3, from: "c", subject: "Gamma", received: "2026-12-02T10:00:00.000Z", size: 200, flags: ["\\Seen"]),
        summary(4, from: "d", subject: "Delta"),
    ]
    #expect(sortMessages(messages).map(\.uid) == [2, 3, 1, 4])
    #expect(sortMessages(messages, ascending: true).map(\.uid) == [4, 1, 3, 2])
    #expect(sortMessages(messages, by: .subject, ascending: true).map(\.uid) == [2, 1, 4, 3])
    #expect(sortMessages(messages, by: .sender, ascending: true).map(\.uid) == [2, 1, 3, 4])
    #expect(sortMessages(messages, by: .size).map(\.uid) == [1, 3, 2, 4])
    // flagged first, then the rest newest first
    #expect(sortMessages(messages, by: .flagged).map(\.uid) == [2, 3, 1, 4])
    // unread first
    #expect(sortMessages(messages, by: .unread).first?.uid == 2)
    #expect(sortMessages(messages, by: .unread).last?.uid == 3)
}

@Test func summariesReadTheSidecarsShape() {
    let message = MessageSummary(["uid": 7, "flags": ["\\Seen"], "size": 452, "from": "A <a@example.com>", "fromName": "", "to": "b@example.com",
                                  "subject": "Hi", "received": "2026-12-07T04:20:42.000Z", "hasAttachments": true])
    #expect(message?.seen == true)
    #expect(message?.flagged == false)
    #expect(message?.sender == "A <a@example.com>")
    #expect(message?.received == Date(timeIntervalSince1970: 1_796_617_242))
    #expect(MessageSummary(["subject": "no uid"]) == nil)
}

@Test func datesFollowTheLocale() {
    let locale = Locale(identifier: "en_US")
    let utc = TimeZone(identifier: "UTC")!
    let now = parseISODate("2026-12-07T15:00:00Z")!
    #expect(listDateText(parseISODate("2026-12-07T09:05:00Z"), now: now, locale: locale, timeZone: utc) == "9:05\u{202F}AM")
    #expect(listDateText(parseISODate("2026-12-06T09:05:00Z"), now: now, locale: locale, timeZone: utc) == "Yesterday")
    #expect(listDateText(parseISODate("2026-11-20T09:05:00Z"), now: now, locale: locale, timeZone: utc) == "11/20/26")
    #expect(listDateText(nil) == "")
    #expect(headerDateText(parseISODate("2026-11-20T09:05:00Z"), locale: locale, timeZone: utc) == "November 20, 2026 at 9:05\u{202F}AM")
}

@Test func theOutboxShowsItsEnvelope() {
    #expect(envelopeLines(nil) == nil)
    let lines = envelopeLines(["from": "a@example.com", "to": ["b@example.com", "hidden@example.com"]])
    #expect(lines?.mailFrom == "a@example.com")
    #expect(lines?.rcptTo == "b@example.com, hidden@example.com")
    let empty = envelopeLines(["from": "", "to": [String]()])
    #expect(empty?.mailFrom == "<>")
    #expect(empty?.rcptTo == "none")
}

@Test func addressesAndNames() {
    #expect(accountAddress("testuser") == "testuser@imapkit.local")
    #expect(accountAddress("alice@example.com") == "alice@example.com")
    #expect(splitAddress("\"ImapKit Desktop\" <mock@imapkit.local>") == ("ImapKit Desktop", "mock@imapkit.local"))
    #expect(splitAddress("plain@example.com") == ("", "plain@example.com"))
    #expect(splitAddress("") == ("", ""))
    #expect(senderInitials("\"ImapKit Desktop\" <mock@imapkit.local>") == "ID")
    #expect(senderInitials("Alice <a@example.com>") == "A")
    #expect(senderInitials("bob@example.com") == "B")
    #expect(senderInitials("") == "?")
    #expect(emlFileName("Re: a/b?") == "Re  a b.eml")
    #expect(emlFileName("   ") == "message.eml")
    #expect(sizeText(452) == "452 bytes")
}

@Test func mailboxesBecomeATree() {
    let list = [
        ["path": "INBOX", "name": "Inbox"], ["path": "Work", "name": "Work"], ["path": "Work/2026", "name": "2026", "parent": "Work"],
        ["path": "Lost/Child", "name": "Child", "parent": "Lost"], ["path": "Trash", "name": "Trash", "specialUse": "\\Trash"],
    ].compactMap { MailboxInfo($0) }
    let roots = mailboxTree(list)
    #expect(roots.map(\.info.path) == ["INBOX", "Work", "Lost/Child", "Trash"])
    #expect(roots[1].children.map(\.info.path) == ["Work/2026"])
    #expect(roots[0].info.icon == "mail_inbox")
    #expect(roots[3].info.icon == "delete")
    #expect(roots[1].info.icon == "folder")
    #expect(MailboxInfo(["name": "no path"]) == nil)
}
