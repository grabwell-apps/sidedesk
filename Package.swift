// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Sidedesk",
    platforms: [.macOS("14.4")],
    products: [
        .executable(name: "SidedeskApp", targets: ["SidedeskApp"]),
        .executable(name: "sidedesk", targets: ["sidedesk"]),
    ],
    targets: [
        // Declarations of CoreGraphics' virtual display classes (no public header).
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay", linkerSettings: [.linkedFramework("CoreGraphics")]),
        // What the app and its command line say to each other (Foundation only).
        .target(name: "ControlProtocol"),
        // The desk itself: screen mode (a virtual screen, apps driven through Accessibility) and account mode
        // (an account of its own, reached through this Mac's Screen Sharing; own pointer, keyboard and clipboard).
        .target(name: "DeskCore", dependencies: ["CVirtualDisplay"],
                linkerSettings: [.linkedFramework("ApplicationServices"), .linkedFramework("Vision"),
                                 .linkedFramework("ScreenCaptureKit"), .linkedFramework("AppKit")]),
        // Settings, commands and the local control socket, shared by the app's window and the command line.
        .target(name: "DeskModel", dependencies: ["DeskCore", "ControlProtocol"]),
        .executableTarget(name: "SidedeskApp", dependencies: ["DeskModel", "DeskCore"],
                          linkerSettings: [.linkedFramework("ServiceManagement")]),
        // The command-line tool, MCP server and the helper inside the agent account.
        .executableTarget(name: "sidedesk", dependencies: ["ControlProtocol", "DeskCore"],
                          linkerSettings: [.linkedFramework("ScreenCaptureKit")]),
        .testTarget(name: "SidedeskTests", dependencies: ["DeskModel", "DeskCore"]),
    ]
)
