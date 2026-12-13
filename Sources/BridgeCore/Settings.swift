import Foundation

public struct ModuleSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// When false, the module's write tools (create/update/delete) are hidden.
    public var allowWrites: Bool

    public init(enabled: Bool, allowWrites: Bool) {
        self.enabled = enabled
        self.allowWrites = allowWrites
    }
}

/// ~/Library/Application Support/icloud-mcp-bridge/settings.json. Written by the
/// app, read by the agent at start and on POST /reload.
public struct BridgeSettings: Codable, Equatable, Sendable {
    public var host = "127.0.0.1"
    public var port: UInt16 = 8765
    /// Local control API for the app. Keep it off the tunnel.
    public var controlPort: UInt16 = 8764
    /// Public base URL of the tunnel, e.g. https://mcp.example.com (optional; for display and checks).
    public var publicURL = ""
    /// Per-module overrides, keyed by module id. A missing entry means the module's defaults.
    public var modules: [String: ModuleSettings] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BridgeSettings()
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? defaults.port
        controlPort = try c.decodeIfPresent(UInt16.self, forKey: .controlPort) ?? defaults.controlPort
        publicURL = try c.decodeIfPresent(String.self, forKey: .publicURL) ?? defaults.publicURL
        modules = try c.decodeIfPresent([String: ModuleSettings].self, forKey: .modules) ?? [:]
    }

    public static func load(from url: URL = Paths.settingsFile) -> BridgeSettings {
        guard let data = FileManager.default.contents(atPath: url.path) else { return BridgeSettings() }
        do {
            return try JSONDecoder().decode(BridgeSettings.self, from: data)
        } catch {
            log("warning: \(url.path) is unreadable (\(error)); using defaults")
            return BridgeSettings()
        }
    }

    public func save(to url: URL = Paths.settingsFile) throws {
        try Paths.ensureSupportDir()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// The tunnel URL without a trailing slash, or nil.
    public var publicBase: String? {
        var base = publicURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base.isEmpty ? nil : base
    }
}
