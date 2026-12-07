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

    private func changed() {
        for observer in observers {
            observer()
        }
    }

    /// The answer of `hello`
    func hello(_ hello: [String: Any]) {
        version = hello["version"] as? String ?? ""
        config = hello["config"] as? [String: Any] ?? [:]
        preferences = hello["preferences"] as? [String: Any] ?? [:]
        if let status = hello["status"] as? [String: Any] {
            apply(status: status)
        } else {
            changed()
        }
    }

    func apply(status: [String: Any]) {
        self.status = status
        if let error = status["error"] as? String {
            server = .failed(error)
        } else {
            server = (status["running"] as? Bool ?? false) ? .running : .stopped
        }
        changed()
    }

    func starting() {
        server = .starting
        changed()
    }

    func apply(preferences: [String: Any]) {
        self.preferences = preferences
        changed()
    }

    func apply(openSessions: Int) {
        guard openSessions != self.openSessions else { return }
        self.openSessions = openSessions
        changed()
    }

    func apply(outboxUnread: Int) {
        guard outboxUnread != self.outboxUnread else { return }
        self.outboxUnread = outboxUnread
        changed()
    }
}
