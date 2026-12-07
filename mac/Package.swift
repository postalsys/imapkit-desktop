// swift-tools-version: 6.2
// The Mac version of ImapKit Desktop: AppKit windows on the Node.js sidecar (sidecar/, docs/protocol.md), which runs
// in a process of its own with the node binary of the bundle. The windows are a library, so the app and its UI
// end-to-end test (which runs the app in its own process and drives its windows) are built from the same code.
// scripts/mac-build.sh builds this package and assembles the bundle.
import PackageDescription

let package = Package(
    name: "ImapKitDesktop",
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "ImapKitDesktopKit",
            path: "Sources/ImapKitDesktopKit",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("WebKit")]
        ),
        .executableTarget(
            name: "ImapKitDesktop",
            dependencies: ["ImapKitDesktopKit"],
            path: "Sources/App",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "ImapKitDesktopUITest",
            dependencies: ["ImapKitDesktopKit"],
            path: "Sources/UITest",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "ImapKitDesktopKitTests",
            dependencies: ["ImapKitDesktopKit"],
            path: "Tests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
