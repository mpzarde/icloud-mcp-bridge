// swift-tools-version:6.0
import PackageDescription

// BridgeCore     HTTP, MCP, module protocol, settings, control API (no Apple-service deps)
// EventKitModules Calendar + Reminders modules (EventKit)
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
        .executableTarget(
            name: "bridge-agent",
            dependencies: ["BridgeCore", "EventKitModules"]
        ),
        .executableTarget(
            name: "iCloudBridge",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
