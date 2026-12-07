// The UI end-to-end test (scripts/mac-ui-e2e.sh): runs the app in this process with a throwaway data directory,
// drives its windows from inside and takes screenshots of them, light and dark, into the folder of --out. It needs no
// accessibility or screen recording permission. Each step checks what the user sees; a failure prints the step and
// exits non-zero.
import AppKit

@MainActor
final class UITest {
    let app: AppController
    let out: URL
    private var failures = 0

    init(app: AppController, out: URL) {
        self.app = app
        self.out = out
    }

    func say(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    func check(_ ok: Bool, _ what: String) {
        say((ok ? "ok   " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    /// Waits until `condition` holds, at most `timeout` seconds (generous: a busy runner is slow)
    func wait(_ what: String, timeout: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end {
            await pause(0.1)
        }
        check(condition(), what)
    }

    /// A picture of a window as it is drawn, into `<out>/<name>.png`: the window server's picture of the window
    /// (screencapture -l), since the sidebar's glass and the controls AppKit draws in layers are composed there and a
    /// cached drawing of the views leaves them out
    func shot(_ window: NSWindow?, _ name: String) async {
        guard let window else {
            check(false, "a window for \(name)")
            return
        }
        window.orderFrontRegardless()
        window.displayIfNeeded()
        await pause(0.6)
        let file = out.appendingPathComponent("\(name).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file.path]
        do {
            try capture.run()
            while capture.isRunning { await pause(0.05) }
        } catch {}
        check(capture.terminationStatus == 0 && FileManager.default.fileExists(atPath: file.path), "a picture of \(name)")
    }

    func text(in view: NSView) -> [String] {
        var texts: [String] = []
        if let field = view as? NSTextField { texts.append(field.stringValue) }
        if let button = view as? NSButton { texts.append(button.title) }
        for sub in view.subviews { texts += text(in: sub) }
        return texts
    }

    func run() async {
        let window = app.mainWindow.window!
        NSApp.activate()
        // the same size on every run, whatever an earlier run saved
        window.setContentSize(NSSize(width: 1040, height: 700))
        window.makeKeyAndOrderFront(nil)
        await wait("the sidecar answers") { app.state.version != "" }
        check(sections.count == 11, "the sidebar lists 11 sections")
        await wait("the server runs with the saved settings") { app.state.server == .running }
        check(text(in: app.mainWindow.sidebar.status).contains(Words.stateRunning), "the sidebar says Running")

        // a client logged in through the pictures, so Connections shows its count
        let port = app.state.status["imapPort"] as? Int ?? 0
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["127.0.0.1", String(port)]
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = FileHandle.nullDevice
        try? client.run()
        input.fileHandleForWriting.write(Data("a LOGIN testuser testpass\r\n".utf8))
        await wait("Connections counts the open session") { app.state.openSessions == 1 }

        for appearance in [Appearance.light, .dark] {
            app.setPreferences(["appearance": appearance.rawValue])
            await wait("the appearance is \(appearance.rawValue)") { app.state.appearance == appearance }
            await wait("the window is \(appearance.rawValue)") {
                (window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == (appearance == .dark)
            }
            for section in Section.allCases {
                app.mainWindow.select(section)
                check(window.title == sections.first { $0.id == section }!.title, "\(section) is shown")
                await shot(window, "mac-\(appearance.rawValue)-\(section)")
            }
            app.mainWindow.select(.overview)
        }
        app.setPreferences(["appearance": "system"])
        client.terminate()
        await wait("the count goes when the client leaves") { app.state.openSessions == 0 }

        app.run(.stopServer)
        await wait("Stop stops the server") { app.state.server == .stopped }
        check(text(in: app.mainWindow.sidebar.status).contains(Words.stateStopped), "the sidebar says Stopped")
        await shot(window, "mac-light-stopped")
        app.run(.startServer)
        await wait("Start starts it again") { app.state.server == .running }

        app.run(.messagesAsSent)
        await wait("Show messages as sent is saved") { app.state.messagesAsSent }
        app.run(.settings)
        await pause(0.3)
        await shot(NSApp.windows.first { $0.title == "Settings" }, "mac-light-settings")

        say(failures == 0 ? "PASS" : "\(failures) checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}

/// Runs the app with the UI end-to-end test, the entry point of the test's executable
@MainActor
public func runUITest() {
    let arguments = CommandLine.arguments
    let outIndex = arguments.firstIndex(of: "--out")
    let out = URL(fileURLWithPath: outIndex.map { arguments[$0 + 1] } ?? "build/ui-e2e-mac")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.regular)
    let test = UITest(app: controller, out: out)
    controller.onReady = { Task { await test.run() } }
    withExtendedLifetime((controller, test)) { app.run() }
}
