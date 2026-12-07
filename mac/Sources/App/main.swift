// The Mac app's entry point: everything else is ImapKitDesktopKit, which the UI end-to-end test runs too. --version
// prints the version and exits without a window, the release boot-tests every package with it
import Foundation
import ImapKitDesktopKit

if CommandLine.arguments.contains("--version") {
    print("ImapKit Desktop \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
    exit(0)
}

MainActor.assumeIsolated {
    runApp()
}
