// The Mac app's entry point: everything else is ImapKitDesktopKit, which the UI end-to-end test runs too
import ImapKitDesktopKit

MainActor.assumeIsolated {
    runApp()
}
