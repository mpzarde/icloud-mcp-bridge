import Foundation

public struct ModuleSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// When false, the module's write tools (create/update/delete) are hidden.
    public var allowWrites: Bool
    /// When true, the module's export tools are offered. Separate from allowWrites:
    /// neither one turns the other on.
    public var allowExport: Bool

    public init(enabled: Bool, allowWrites: Bool, allowExport: Bool = false) {
        self.enabled = enabled
        self.allowWrites = allowWrites
        self.allowExport = allowExport
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        allowWrites = try c.decode(Bool.self, forKey: .allowWrites)
        // Missing in settings saved before there was an export switch.
        allowExport = try c.decodeIfPresent(Bool.self, forKey: .allowExport) ?? false
    }
}

/// The Cloudflare Tunnel the agent runs (set up from the app's Tunnel pane).
public struct TunnelSettings: Codable, Equatable, Sendable {
    /// Run cloudflared with the service.
    public var enabled = false
    public var name = ""
    /// Tunnel UUID; its credentials are ~/.cloudflared/<id>.json.
    public var id = ""
    /// Public hostname routed to the tunnel, e.g. mcp.example.com.
    public var hostname = ""
    /// cloudflared's local metrics/readiness server (loopback only).
    public var metricsPort: UInt16 = 8763

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        metricsPort = try c.decodeIfPresent(UInt16.self, forKey: .metricsPort) ?? 8763
    }
}

/// The iCloud Mail account. The app-specific password is in the keychain
/// (Secrets, module "mail", name "password"), not here.
public struct MailSettings: Codable, Equatable, Sendable {
    /// Sign-in name and From address, e.g. name@icloud.com.
    public var address = ""
    /// Display name for From; empty means just the address.
    public var name = ""
    /// Sign-in name when it differs from the address (e.g. the Apple Account
    /// or @icloud.com address when sending from a custom domain).
    public var username = ""

    /// iCloud Mail's servers. Only iCloud is supported.
    public static let imapHost = "imap.mail.me.com"
    public static let imapPort = 993
    public static let smtpHost = "smtp.mail.me.com"
    public static let smtpPort = 587

    public init() {}

    public var isConfigured: Bool { !address.trimmingCharacters(in: .whitespaces).isEmpty }

    /// What to sign in to IMAP and SMTP with.
    public var loginName: String { nonEmpty(username)?.trimmingCharacters(in: .whitespaces) ?? address.trimmingCharacters(in: .whitespaces) }

    /// Where iCloud app-specific passwords are made (Sign-In and Security).
    public static let appSpecificPasswordURL = "https://account.apple.com/account/manage/section/security"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MailSettings()
        address = try c.decodeIfPresent(String.self, forKey: .address) ?? d.address
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? d.name
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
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
    public var tunnel = TunnelSettings()
    /// The largest file drive_read returns, in MB. The bytes go inside the MCP
    /// response (base64 adds a third), so the real ceiling is what the client accepts.
    public var driveReadLimitMB = BridgeSettings.defaultDriveReadLimitMB
    public static let defaultDriveReadLimitMB = 50
    public var mail = MailSettings()

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BridgeSettings()
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? defaults.port
        controlPort = try c.decodeIfPresent(UInt16.self, forKey: .controlPort) ?? defaults.controlPort
        publicURL = try c.decodeIfPresent(String.self, forKey: .publicURL) ?? defaults.publicURL
        modules = try c.decodeIfPresent([String: ModuleSettings].self, forKey: .modules) ?? [:]
        tunnel = try c.decodeIfPresent(TunnelSettings.self, forKey: .tunnel) ?? TunnelSettings()
        driveReadLimitMB = max(1, try c.decodeIfPresent(Int.self, forKey: .driveReadLimitMB) ?? defaults.driveReadLimitMB)
        mail = try c.decodeIfPresent(MailSettings.self, forKey: .mail) ?? MailSettings()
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
