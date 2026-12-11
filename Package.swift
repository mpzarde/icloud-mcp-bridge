// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "master-mcp",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "master-mcp",
            path: "Sources/MasterMCP",
            linkerSettings: [
                .linkedFramework("EventKit"),
                .linkedFramework("Network"),
            ]
        )
    ]
)
