// The sidecar: node running sidecar/src/index.js, spoken to with JSON lines over stdio (docs/protocol.md). Replies and
// events reach the main thread through run-loop blocks in the common modes, so they keep coming while a modal window
// or a menu runs (the main dispatch queue stops then).
import Foundation

/// An error answer of the sidecar, or the sidecar gone
public struct SidecarError: Error, CustomStringConvertible {
    public let message: String
    public let code: String?
    public var description: String { message }
}

/// Runs a block on the main thread in the run loop's common modes
func onMain(_ block: @escaping @MainActor () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
        MainActor.assumeIsolated(block)
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Splits bytes into lines: what is complete comes out, the rest waits for more
struct LineBuffer {
    private var pending = Data()

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(pending.subdata(in: pending.startIndex..<newline))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
}

@MainActor
public final class Sidecar {
    public typealias Reply = Result<Any, SidecarError>

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var lines = LineBuffer()
    private var nextId = 0
    private var pending: [Int: (Reply) -> Void] = [:]
    private var exited = false

    /// An event of the sidecar: its name and data
    public var onEvent: ((String, [String: Any]) -> Void)?
    /// The sidecar ended, with its exit code
    public var onExit: ((Int32) -> Void)?

    /// - Parameters: node, the node binary; script, sidecar/src/index.js; dataDir, where it keeps the settings and
    ///   mailboxes
    public init(node: URL, script: URL, dataDir: URL, arguments: [String] = []) {
        process.executableURL = node
        process.arguments = [script.path, "--data-dir", dataDir.path] + arguments
        process.standardInput = input
        process.standardOutput = output
        // its log goes where the app's goes
        process.standardError = FileHandle.standardError
    }

    public func start() throws {
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            onMain { self?.receive(data) }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            onMain { self?.ended(status) }
        }
        try process.run()
    }

    /// Calls a method of the sidecar and waits for its answer
    public func call(_ method: String, _ params: [String: Any] = [:]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            send(method, params) { continuation.resume(with: $0) }
        }
    }

    /// Calls a method of the sidecar, the answer goes to `reply`
    public func send(_ method: String, _ params: [String: Any] = [:], reply: @escaping (Reply) -> Void) {
        guard !exited else {
            reply(.failure(SidecarError(message: "The sidecar is not running", code: nil)))
            return
        }
        nextId += 1
        pending[nextId] = reply
        let request: [String: Any] = ["id": nextId, "method": method, "params": params]
        guard var data = try? JSONSerialization.data(withJSONObject: request) else {
            pending.removeValue(forKey: nextId)?(.failure(SidecarError(message: "Could not encode \(method)", code: nil)))
            return
        }
        data.append(0x0A)
        input.fileHandleForWriting.write(data)
    }

    /// Ends the sidecar the way it expects: closing its input stops the servers and saves the mailboxes
    public func close() {
        guard !exited else { return }
        try? input.fileHandleForWriting.close()
    }

    /// Waits until the sidecar has ended, at most `timeout` seconds; true when it did
    public func waitForExit(timeout: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !exited && Date() < end {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return exited
    }

    private func receive(_ data: Data) {
        for line in lines.append(data) {
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let event = message["event"] as? String {
                onEvent?(event, message["data"] as? [String: Any] ?? [:])
            } else if let id = message["id"] as? Int, let reply = pending.removeValue(forKey: id) {
                if let error = message["error"] as? [String: Any] {
                    reply(.failure(SidecarError(message: error["message"] as? String ?? "Error", code: error["code"] as? String)))
                } else {
                    reply(.success(message["result"] ?? NSNull()))
                }
            }
        }
    }

    private func ended(_ status: Int32) {
        exited = true
        output.fileHandleForReading.readabilityHandler = nil
        let waiting = pending
        pending.removeAll()
        for reply in waiting.values {
            reply(.failure(SidecarError(message: "The sidecar ended", code: nil)))
        }
        onExit?(status)
    }
}
