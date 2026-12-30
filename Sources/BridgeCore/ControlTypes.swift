import Foundation

/// What GET /status on the control API returns. Shared by agent and app.
public struct AgentStatus: Codable, Sendable {
    public var version: String
    public var pid: Int32
    public var startedAt: Date
    public var host: String
    public var port: UInt16
    public var modules: [ModuleStatus]
    public var totals: ActivityTotals
    public var tunnel: TunnelStatusInfo?

    public init(version: String, pid: Int32, startedAt: Date, host: String, port: UInt16,
                modules: [ModuleStatus], totals: ActivityTotals, tunnel: TunnelStatusInfo? = nil) {
        self.tunnel = tunnel
        self.version = version
        self.pid = pid
        self.startedAt = startedAt
        self.host = host
        self.port = port
        self.modules = modules
        self.totals = totals
    }
}

public struct ModuleStatus: Codable, Sendable, Identifiable {
    public var id: String
    public var displayName: String
    public var summary: String
    public var symbolName: String
    public var isCore: Bool
    public var enabled: Bool
    public var allowWrites: Bool
    public var tools: [String]
    public var writeTools: [String]
    /// Export tools and their switch. Optional: an older agent doesn't report them.
    public var exportTools: [String]?
    public var allowExport: Bool?
    public var privacySettingsURL: String?
    public var health: ModuleHealth
}

public enum ControlJSON {
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
