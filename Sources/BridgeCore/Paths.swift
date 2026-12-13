import Foundation
import Security

public enum BridgeInfo {
    /// Stamped into the app's Info.plist by the Makefile (MARKETING_VERSION).
    public static let version = "0.2.0"
    public static let name = "iCloud MCP Bridge"
}

/// Every file and identifier the app and the agent share. Both run as the same
/// user, unsandboxed, so they resolve the same home directory.
public enum Paths {
    public static let appBundleID = "local.icloudmcpbridge.app"
    public static let agentLabel = "local.icloudmcpbridge.agent"
    /// The launchd plist inside Contents/Library/LaunchAgents, registered with SMAppService.
    public static let agentPlistName = "\(agentLabel).plist"

    public static var home: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    public static var supportDir: URL {
        home.appendingPathComponent("Library/Application Support/icloud-mcp-bridge", isDirectory: true)
    }
    public static var settingsFile: URL { supportDir.appendingPathComponent("settings.json") }
    /// Secret in the public MCP URL (/mcp/<token>).
    public static var tokenFile: URL { supportDir.appendingPathComponent("token") }
    /// Secret for the local control API the app uses. Never leaves this Mac.
    public static var controlTokenFile: URL { supportDir.appendingPathComponent("control-token") }
    public static var logFile: URL { home.appendingPathComponent("Library/Logs/icloud-mcp-bridge.log") }

    // The previous "master-mcp" install, migrated or removed on upgrade.
    public static let legacyLabel = "local.mastermcp.server"
    public static var legacyTokenFile: URL { home.appendingPathComponent(".config/master-mcp/token") }
    public static var legacyPlist: URL { home.appendingPathComponent("Library/LaunchAgents/\(legacyLabel).plist") }
    public static var legacyApp: URL { home.appendingPathComponent("Applications/MasterMCP.app") }

    public static func ensureSupportDir() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
    }
}

public enum Tokens {
    /// 32 random bytes as 64 lowercase hex characters.
    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ token: String) -> Bool {
        token.count >= 32 && token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    public static func read(_ url: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: url.path),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValid(token) ? token : nil
    }

    /// Reads the token, or creates one. A valid token at `migrateFrom` is reused
    /// so an existing connector URL keeps working after the upgrade.
    public static func loadOrCreate(_ url: URL, migrateFrom legacy: URL? = nil) throws -> String {
        if let token = read(url) { return token }
        let token = legacy.flatMap(read) ?? generate()
        try write(token, to: url)
        return token
    }

    @discardableResult
    public static func rotate(_ url: URL) throws -> String {
        let token = generate()
        try write(token, to: url)
        return token
    }

    /// Writes a token (0600), replacing any existing one.
    public static func save(_ token: String, to url: URL) throws {
        guard isValid(token) else { throw ToolError("not a valid token") }
        try write(token, to: url)
    }

    private static func write(_ token: String, to url: URL) throws {
        try Paths.ensureSupportDir()
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: Data((token + "\n").utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ToolError("could not write \(temp.path)")
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }
}
