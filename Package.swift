// swift-tools-version:6.0
import PackageDescription

// BridgeCore     HTTP, MCP, module protocol, settings, control API (no Apple-service deps)
// EventKitModules Calendar + Reminders modules (EventKit)
// DriveModule    iCloud Drive files (FileManager, NSFileCoordinator)
// PhotosModule   Photos library (PhotoKit)
// bridge-agent   the MCP server, run by launchd from inside the app bundle
// iCloudBridge   the SwiftUI menu-bar app that installs and manages the agent
let package = Package(
    name: "icloud-mcp-bridge",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "BridgeCore",
            linkerSettings: [.linkedFramework("Network")]
        ),
        .target(
            name: "EventKitModules",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("EventKit")]
        ),
        .target(
            name: "DriveModule",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("PDFKit"), .linkedFramework("AppKit")]
        ),
        .target(
            name: "PhotosModule",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("Photos"), .linkedFramework("CoreLocation"), .linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "bridge-agent",
            dependencies: ["BridgeCore", "EventKitModules", "DriveModule", "PhotosModule"]
        ),
        .executableTarget(
            name: "iCloudBridge",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
