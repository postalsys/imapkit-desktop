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
    public private(set) var preferences: [String: Any] = [:]
    public private(set) var version = ""
    /// The sidecar's counts for the sidebar (the counts event), by their name in the table
    public private(set) var counts: [String: Any] = [:]
    private var observers: [() -> Void] = []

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
        preferences = hello["preferences"] as? [String: Any] ?? [:]
        counts = hello["counts"] as? [String: Any] ?? [:]
        apply(status: hello["status"] as? [String: Any] ?? [:])
    }

    func apply(status: [String: Any]) {
        self.status = status
        server = ServerState(status["state"] as? String)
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
