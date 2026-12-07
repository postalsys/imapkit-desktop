// What the windows show of the sidecar: the server's state, the settings, the preferences and the counts in the
// sidebar. The sidecar's events update it, and every change tells the observers.
import Foundation

public enum ServerState: Equatable, Sendable {
    case notStarted, starting, running, stopped, failed(String)

    public var label: String {
        switch self {
        case .notStarted, .stopped: Words.stateStopped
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
    public private(set) var server: ServerState = .notStarted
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
    public private(set) var openSessions = 0
    public private(set) var outboxUnread = 0
    private var observers: [() -> Void] = []

    public init() {}

    public var appearance: Appearance {
        Appearance(rawValue: preferences["appearance"] as? String ?? "") ?? .system
    }

    public var messagesAsSent: Bool { preferences["messagesAsSent"] as? Bool ?? false }

    /// Calls `observer` now and after every change
    public func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
        observer()
    }

    private func notify() {
        for observer in observers {
            observer()
        }
    }

    /// The answer of `hello`
    func hello(_ hello: [String: Any]) {
        version = hello["version"] as? String ?? ""
        config = hello["config"] as? [String: Any] ?? [:]
        draft = config
        defaults = hello["defaults"] as? [String: Any] ?? [:]
        quirks = hello["quirks"] as? [[String: Any]] ?? []
        preferences = hello["preferences"] as? [String: Any] ?? [:]
        if let status = hello["status"] as? [String: Any] {
            apply(status: status)
        } else {
            notify()
        }
    }

    func apply(status: [String: Any]) {
        self.status = status
        if let error = status["error"] as? String {
            server = .failed(error)
        } else {
            server = (status["running"] as? Bool ?? false) ? .running : .stopped
        }
        notify()
    }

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

    func apply(openSessions: Int) {
        guard openSessions != self.openSessions else { return }
        self.openSessions = openSessions
        notify()
    }

    func apply(outboxUnread: Int) {
        guard outboxUnread != self.outboxUnread else { return }
        self.outboxUnread = outboxUnread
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
