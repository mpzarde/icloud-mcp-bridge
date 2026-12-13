import BridgeCore
import Foundation
import ServiceManagement

/// Installs, removes, starts and stops the agent.
///
/// Install/remove register the LaunchAgent bundled in
/// Contents/Library/LaunchAgents with SMAppService (it then also starts at
/// login). Start/stop talk to launchd directly: the plist's KeepAlive only
/// restarts after a failed exit, and the agent exits 0 on SIGTERM, so a stopped
/// agent stays stopped until Start (or the next login).
struct ServiceController {
    struct JobState: Equatable {
        var loaded = false
        var pid: Int?
        var lastExit: String?
    }

    let service = SMAppService.agent(plistName: Paths.agentPlistName)
    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(Paths.agentLabel)" }

    var status: SMAppService.Status { service.status }

    func install() throws {
        try service.register()
    }

    func remove() async throws {
        try await service.unregister()
    }

    func start() throws {
        try launchctl(["kickstart", target])
    }

    func restart() throws {
        try launchctl(["kickstart", "-k", target])
    }

    func stop() throws {
        try launchctl(["kill", "SIGTERM", target])
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func jobState() -> JobState {
        guard let output = try? run("/bin/launchctl", ["print", target]) else { return JobState() }
        var state = JobState(loaded: true)
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = ") { state.pid = Int(trimmed.dropFirst(6)) }
            if trimmed.hasPrefix("last exit code = ") { state.lastExit = String(trimmed.dropFirst(17)) }
        }
        return state
    }

    // MARK: - Old master-mcp install

    var legacyInstalled: Bool {
        FileManager.default.fileExists(atPath: Paths.legacyPlist.path)
            || FileManager.default.fileExists(atPath: Paths.legacyApp.path)
    }

    /// Stops and removes the old "master-mcp" LaunchAgent and ~/Applications/MasterMCP.app.
    /// Its token was already copied over, so the connector URL keeps working.
    func removeLegacy() throws {
        _ = try? run("/bin/launchctl", ["bootout", "\(domain)/\(Paths.legacyLabel)"])
        let fm = FileManager.default
        if fm.fileExists(atPath: Paths.legacyPlist.path) { try fm.removeItem(at: Paths.legacyPlist) }
        if fm.fileExists(atPath: Paths.legacyApp.path) { try fm.removeItem(at: Paths.legacyApp) }
    }

    // MARK: - Process helpers

    private func launchctl(_ args: [String]) throws {
        _ = try run("/bin/launchctl", args)
    }

    @discardableResult
    private func run(_ tool: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw ToolError("launchctl \(args.joined(separator: " ")) failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return output
    }
}

extension SMAppService.Status {
    var label: String {
        switch self {
        case .notRegistered: return "Not installed"
        case .enabled: return "Installed"
        case .requiresApproval: return "Waiting for approval in Login Items"
        case .notFound: return "Not installed"
        @unknown default: return "Unknown"
        }
    }
}
