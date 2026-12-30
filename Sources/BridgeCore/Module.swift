import Foundation

/// One MCP tool: its schema as the MCP spec writes it, plus the name.
public struct ToolSpec: @unchecked Sendable {
    public let name: String
    public let definition: [String: Any]

    /// A tool is a write tool unless its annotations say readOnlyHint: true.
    public var isWrite: Bool {
        let annotations = definition["annotations"] as? [String: Any]
        return (annotations?["readOnlyHint"] as? Bool) != true
    }

    /// Parses a JSON array of MCP tool definitions. Crashes on bad JSON: it's a
    /// programming error caught the first time the module loads.
    public static func parse(_ json: String) -> [ToolSpec] {
        guard let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else {
            fatalError("tool definitions JSON failed to parse")
        }
        return array.map { definition in
            guard let name = definition["name"] as? String else { fatalError("tool definition without a name") }
            return ToolSpec(name: name, definition: definition)
        }
    }
}

/// What a module reports about itself: permission, whether the Mac service it
/// uses is signed in / connected to iCloud, and anything the user should fix.
public struct ModuleHealth: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case ok, warning, error }

    public var state: State
    /// One line, e.g. "Full access · 9 calendars in 5 accounts · iCloud connected".
    public var summary: String
    /// The macOS permission state, e.g. "full access", "denied", "not determined".
    public var permission: String?
    /// True when asking (requestAccess) can still change the permission.
    public var canRequestAccess: Bool
    /// Whether an iCloud account was seen through this service. nil = not applicable / unknown.
    public var iCloudConnected: Bool?
    /// True when the module can't work correctly until the user fixes something:
    /// its tools are then withheld from Claude (the user's on/off setting is kept).
    public var blocking: Bool
    public var details: [String]
    /// When the fix is somewhere other than the module's privacy pane: a settings
    /// URL and its button title, e.g. iCloud settings when iCloud Drive is off.
    public var fixURL: String?
    public var fixLabel: String?

    public init(state: State, summary: String, permission: String? = nil, canRequestAccess: Bool = false,
                iCloudConnected: Bool? = nil, blocking: Bool = false, details: [String] = [],
                fixURL: String? = nil, fixLabel: String? = nil) {
        self.fixURL = fixURL
        self.fixLabel = fixLabel
        self.state = state
        self.blocking = blocking
        self.summary = summary
        self.permission = permission
        self.canRequestAccess = canRequestAccess
        self.iCloudConnected = iCloudConnected
        self.details = details
    }
}

/// A service the bridge exposes (Calendar, Reminders, later Drive, Photos...).
/// To add one: implement this in its own target, then list it in the agent's
/// main.swift. Tool names must be unique across modules.
public protocol BridgeModule: AnyObject, Sendable {
    /// Stable key used in settings.json, e.g. "calendar".
    var id: String { get }
    var displayName: String { get }
    /// One line for the app's Modules list.
    var summary: String { get }
    /// SF Symbol for the app.
    var symbolName: String { get }
    /// Core modules can't be turned off.
    var isCore: Bool { get }
    var defaultEnabled: Bool { get }
    var defaultAllowWrites: Bool { get }
    var tools: [ToolSpec] { get }
    /// Names of tools that only save new files outside the service, e.g. photos_export.
    /// They follow the "Allow export" switch (off by default) instead of "Allow changes".
    var exportTools: Set<String> { get }
    /// Added to the MCP initialize instructions when the module is enabled.
    var instructions: String { get }
    /// x-apple.systempreferences: URL of the privacy pane that controls this module, if any.
    var privacySettingsURL: String? { get }

    func call(_ tool: String, _ args: Args) async throws -> [String: Any]
    func health() async -> ModuleHealth
    /// Asks macOS for the module's permission (may show a prompt), then reports health.
    func requestAccess() async -> ModuleHealth
}

public extension BridgeModule {
    var isCore: Bool { false }
    var defaultEnabled: Bool { true }
    var defaultAllowWrites: Bool { true }
    var exportTools: Set<String> { [] }
    var instructions: String { "" }
    var privacySettingsURL: String? { nil }
    func requestAccess() async -> ModuleHealth { await health() }
}

/// Holds the modules and the current settings; answers which tools are exposed.
public final class ModuleRegistry: @unchecked Sendable {
    public let modules: [BridgeModule]
    private var settings: BridgeSettings
    /// Module id -> why it's blocked (from its last health check).
    private var blocked: [String: String] = [:]
    private let lock = NSLock()

    public init(modules: [BridgeModule], settings: BridgeSettings) {
        var seenIDs = Set<String>(), seenTools = Set<String>()
        for module in modules {
            precondition(seenIDs.insert(module.id).inserted, "duplicate module id \(module.id)")
            for tool in module.tools {
                precondition(seenTools.insert(tool.name).inserted, "duplicate tool \(tool.name) in \(module.id)")
            }
        }
        self.modules = modules
        self.settings = settings
    }

    public func update(_ settings: BridgeSettings) {
        lock.lock()
        self.settings = settings
        lock.unlock()
    }

    public var currentSettings: BridgeSettings {
        lock.lock()
        defer { lock.unlock() }
        return settings
    }

    public func settings(for module: BridgeModule) -> ModuleSettings {
        let stored = currentSettings.modules[module.id]
        let enabled = module.isCore || (stored?.enabled ?? module.defaultEnabled)
        return ModuleSettings(enabled: enabled, allowWrites: stored?.allowWrites ?? module.defaultAllowWrites,
                              allowExport: stored?.allowExport ?? false)
    }

    public func module(id: String) -> BridgeModule? { modules.first { $0.id == id } }

    public func blockedReason(_ module: BridgeModule) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return blocked[module.id]
    }

    /// Records a module's latest health; a blocking result withholds its tools.
    public func record(_ health: ModuleHealth, for module: BridgeModule) {
        let reason = health.blocking ? ([health.summary + "."] + health.details).joined(separator: " ") : nil
        lock.lock()
        let changed = blocked[module.id] != reason
        blocked[module.id] = reason
        lock.unlock()
        if changed {
            log(reason.map { "\(module.id) blocked: \($0)" } ?? "\(module.id) unblocked")
        }
    }

    /// Runs every enabled module's health check and records the results.
    public func refreshHealth() async {
        for module in modules where settings(for: module).enabled {
            record(await module.health(), for: module)
        }
    }

    private func isExposed(_ tool: ToolSpec, in module: BridgeModule) -> Bool {
        let s = settings(for: module)
        guard s.enabled && blockedReason(module) == nil else { return false }
        if module.exportTools.contains(tool.name) { return s.allowExport }
        return s.allowWrites || !tool.isWrite
    }

    public func toolDefinitions() -> [[String: Any]] {
        modules.flatMap { module in module.tools.filter { isExposed($0, in: module) }.map(\.definition) }
    }

    public enum Resolution {
        case found(BridgeModule, ToolSpec)
        /// The tool exists but settings hide it; the string says why.
        case unavailable(String)
        case unknown
    }

    public func resolve(_ name: String) -> Resolution {
        for module in modules {
            guard let tool = module.tools.first(where: { $0.name == name }) else { continue }
            if isExposed(tool, in: module) { return .found(module, tool) }
            let s = settings(for: module)
            if s.enabled, let reason = blockedReason(module) {
                return .unavailable("\(module.displayName) is unavailable until this is fixed on the Mac: \(reason)")
            }
            if s.enabled && module.exportTools.contains(name) {
                return .unavailable("Export is turned off. To use \(name), turn on Allow export for \(module.displayName) in \(BridgeInfo.name).")
            }
            return .unavailable(s.enabled
                ? "\(name) changes data, and changes are turned off for \(module.displayName) in \(BridgeInfo.name)."
                : "The \(module.displayName) module is turned off in \(BridgeInfo.name).")
        }
        return .unknown
    }

    public func instructions() -> String {
        let parts = modules.filter { settings(for: $0).enabled && blockedReason($0) == nil }.map(\.instructions).filter { !$0.isEmpty }
        return (["Bridge to the owner's Mac and the iCloud data synced to it. Times without an offset are in the Mac's time zone."] + parts)
            .joined(separator: " ")
    }
}

/// Extra MCP content blocks (e.g. images) a tool can return alongside its JSON.
/// Put an array of blocks under `MCPContent.key` in the tool's output; the
/// server sends them as content and leaves them out of structuredContent.
public enum MCPContent {
    public static let key = "_mcp_content"

    public static func image(base64: String, mimeType: String) -> [String: Any] {
        ["type": "image", "data": base64, "mimeType": mimeType]
    }

    /// An embedded resource: `contents` holds uri, mimeType and either text or blob (base64).
    public static func resource(_ contents: [String: Any]) -> [String: Any] {
        ["type": "resource", "resource": contents]
    }
}
