// The accounts table's logic that needs no window: the sort (natural order, the not opened accounts before 0), the
// count words and the counters that update rows in place
import Foundation
import Testing

@testable import ImapKitDesktopKit

private func row(_ user: String, messages: Int? = nil, sessions: Int = 0, password: String = "pw") -> AccountRow {
    var data: [String: Any] = ["user": user, "password": password, "sessions": sessions, "default": false]
    if let messages { data["messages"] = messages }
    return AccountRow(data)!
}

@Test func accountsSortInNaturalOrder() {
    let rows = [row("user10"), row("user2"), row("alice")]
    #expect(AccountSort().sorted(rows).map(\.user) == ["alice", "user2", "user10"])
    #expect(AccountSort(key: "user", ascending: false).sorted(rows).map(\.user) == ["user10", "user2", "alice"])
}

@Test func countsSortWithTiesByName() {
    let rows = [row("b", messages: 3, sessions: 1), row("a", messages: nil, sessions: 1), row("c", messages: 0, sessions: 2)]
    // an account not opened yet comes before one with no messages
    #expect(AccountSort(key: "messages").sorted(rows).map(\.user) == ["a", "c", "b"])
    // ties by name from A in either direction
    #expect(AccountSort(key: "sessions", ascending: false).sorted(rows).map(\.user) == ["c", "a", "b"])
}

@Test func theCountSaysHowManyShow() {
    #expect(accountsCountText(shown: 1, total: 1, filtering: false) == "1 account")
    #expect(accountsCountText(shown: 1000, total: 1000, filtering: false) == Words.accountsCount.replacingOccurrences(of: "{n}", with: 1000.formatted()))
    #expect(accountsCountText(shown: 12, total: 1000, filtering: true).hasPrefix("12 of "))
}

@MainActor @Test func countersUpdateTheRowsOfTheirVersion() {
    let store = AccountsStore()
    var seen = Set<String>()
    store.observe(store, list: {}, counters: { seen = $0 })
    // no list yet (version nil): counters of a version are for the list of that version only
    store.counters(["version": 3, "accounts": [["user": "a", "messages": 5, "sessions": 1]]])
    #expect(seen.isEmpty)
}
