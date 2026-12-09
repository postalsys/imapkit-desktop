// What the windows show of the sidecar: the server's state, the settings, the preferences and the counts in the
// sidebar. The sidecar's events update it, and every change tells the observers.
import Foundation

public enum ServerState: Equatable, Sendable {
    case starting, running, stopped, failed

    /// The state of the sidecar's status (starting, running, stopped or failed)
    init(_ name: String?) {
        switch name {
        case "running": self = .running
        case "failed": self = .failed
        case "stopped": self = .stopped
        default: self = .starting
        }
    }

    public var label: String {
        switch self {
        case .stopped: Words.stateStopped
        case .starting: Words.stateStarting
        case .running: Words.stateRunning
        case .failed: Words.stateFailed
        }
    }
}

public enum Appearance: String, CaseIterable, Sendable {
    case system, light, dark
}

@MainActor
public final class AppState {
    public private(set) var server: ServerState = .starting
    public private(set) var status: [String: Any] = [:]
    public private(set) var config: [String: Any] = [:]
    /// The settings as the user has changed them, applied with a restart (the restart bar)
    public private(set) var draft: [String: Any] = [:]
    /// The default settings of the sidecar, for Restore defaults
    public private(set) var defaults: [String: Any] = [:]
    /// The quirk presets of ImapKit, `[{ name, description }]`
    public private(set) var quirks: [[String: Any]] = []
    public private(set) var preferences: [String: Any] = [:]
    public private(set) var version = ""
    /// The sidecar's counts for the sidebar (the counts event), by their name in the table
    public private(set) var counts: [String: Any] = [:]
    /// The content rules of the preview's web view as WebKit compiles them, by blocked and with remote images
    public private(set) var previewRules: [String: Any] = [:]
    private var observers: [(Observation, () -> Void)] = []

    /// What `observe` gives back, to stop observing with `unobserve`
    public final class Observation {}

    public init() {}

    public var appearance: Appearance {
        Appearance(rawValue: preferences["appearance"] as? String ?? "") ?? .system
    }

    public var messagesAsSent: Bool { preferences["messagesAsSent"] as? Bool ?? false }

    /// The line under the state: where IMAP listens, why the start failed, or that it does not listen
    public var detail: String { status["detail"] as? String ?? "" }

    /// A count of the sidebar by its name in the table (openSessions, outboxUnread)
    public func count(_ name: String) -> Int { counts[name] as? Int ?? 0 }

    public var openSessions: Int { count("openSessions") }

    /// Calls `observer` now and after every change, until `unobserve` with what it returns
    @discardableResult
    public func observe(_ observer: @escaping () -> Void) -> Observation {
        let token = Observation()
        observers.append((token, observer))
        observer()
        return token
    }

    public func unobserve(_ token: Observation) {
        observers.removeAll { $0.0 === token }
    }

    private func notify() {
        for (_, observer) in observers {
            observer()
        }
    }

    /// The answer of `hello`
    func hello(_ hello: [String: Any]) {
        version = hello["version"] as? String ?? ""
        config = (hello["config"] as? [String: Any] ?? [:]).filter { !Self.liveKeys.contains($0.key) }
        draft = config
        defaults = hello["defaults"] as? [String: Any] ?? [:]
        quirks = hello["quirks"] as? [[String: Any]] ?? []
        preferences = hello["preferences"] as? [String: Any] ?? [:]
        counts = hello["counts"] as? [String: Any] ?? [:]
        previewRules = hello["previewRules"] as? [String: Any] ?? [:]
        apply(status: hello["status"] as? [String: Any] ?? [:])
    }

    func apply(status: [String: Any]) {
        self.status = status
        server = ServerState(status["state"] as? String)
        notify()
    }

    /// The settings that apply at once and never wait for a restart: the accounts (the Accounts section changes them
    /// through the sidecar, which saves them), left out of the settings here so the restart bar never compares them
    /// and `start` never gets a copy that went stale
    static let liveKeys: Set<String> = ["users", "defaultAccount"]

    /// Whether the draft differs from the saved settings
    public var changed: Bool { !NSDictionary(dictionary: draft).isEqual(to: config) }

    public func value(_ key: String) -> Any? { draft.value(at: key) }

    func set(_ key: String, _ value: Any?) {
        draft.setValue(value, at: key)
        notify()
    }

    /// The draft became the saved settings (the server started with it)
    func applied() {
        config = draft
        notify()
    }

    func discard() {
        draft = config
        notify()
    }

    func starting() {
        server = .starting
        notify()
    }

    func apply(preferences: [String: Any]) {
        self.preferences = preferences
        notify()
    }

    func apply(counts: [String: Any]) {
        guard !NSDictionary(dictionary: counts).isEqual(to: self.counts) else { return }
        self.counts = counts
        notify()
    }
}

extension Dictionary where Key == String, Value == Any {
    /// The value at a dotted path, `limits.appendLimit`; nil when it is missing or JSON null
    func value(at path: String) -> Any? {
        let parts = path.split(separator: ".").map(String.init)
        var current: Any? = self
        for part in parts {
            current = (current as? [String: Any])?[part]
        }
        return current is NSNull ? nil : current
    }

    /// Sets the value at a dotted path, making the levels on the way; nil stores JSON null
    mutating func setValue(_ value: Any?, at path: String) {
        let parts = path.split(separator: ".").map(String.init)
        guard let first = parts.first else { return }
        if parts.count == 1 {
            self[first] = value ?? NSNull()
            return
        }
        var inner = self[first] as? [String: Any] ?? [:]
        inner.setValue(value, at: parts.dropFirst().joined(separator: "."))
        self[first] = inner
    }
}
