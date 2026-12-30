import Foundation

/// Always-on tools about the Mac and the bridge itself.
public final class SystemModule: BridgeModule, @unchecked Sendable {
    public let id = "system"
    public let displayName = "System"
    public let summary = "Current time on the Mac, and which services the bridge can reach"
    public let symbolName = "desktopcomputer"
    public let isCore = true
    public let defaultAllowWrites = false
    public let instructions = "Call get_current_time first when the user uses relative dates. Call bridge_status if a tool fails or to see which services are connected."

    /// Set by the agent after the registry exists (the registry holds this module).
    public weak var registry: ModuleRegistry?

    public init() {}

    public let tools = ToolSpec.parse(#"""
    [
      {
        "name": "get_current_time",
        "description": "Current date, time, weekday and time zone of the Mac. Call this before interpreting relative dates like 'tomorrow' or 'next Friday'.",
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": {"title": "Current time", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "bridge_status",
        "description": "Which services (Calendar, Reminders, ...) this bridge exposes, whether each has permission and is connected to iCloud on the Mac, and whether changes are allowed.",
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": {"title": "Bridge status", "readOnlyHint": true, "openWorldHint": false}
      }
    ]
    """#)

    public func call(_ tool: String, _ args: Args) async throws -> [String: Any] {
        switch tool {
        case "get_current_time": return Self.currentTime()
        case "bridge_status": return await bridgeStatus()
        default: throw ToolError("Unknown tool: \(tool)")
        }
    }

    public func health() async -> ModuleHealth {
        ModuleHealth(state: .ok, summary: "Running · \(TimeZone.current.identifier)")
    }

    private func bridgeStatus() async -> [String: Any] {
        guard let registry else { return [:] }
        var services: [[String: Any]] = []
        for module in registry.modules where module.id != id {
            let s = registry.settings(for: module)
            var entry: [String: Any] = ["id": module.id, "name": module.displayName, "enabled": s.enabled,
                                        "changes_allowed": s.allowWrites]
            if !module.exportTools.isEmpty { entry["export_allowed"] = s.allowExport }
            if s.enabled {
                let health = await module.health()
                entry["state"] = health.state.rawValue
                entry["summary"] = health.summary
                if health.blocking {
                    entry["available"] = false
                    entry["fix"] = health.details
                }
                if let connected = health.iCloudConnected { entry["icloud_connected"] = connected }
            }
            services.append(entry)
        }
        return ["bridge_version": BridgeInfo.version, "services": services]
    }

    private static func currentTime() -> [String: Any] {
        let now = Date()
        let zone = TimeZone.current
        let weekday = DateFormatter()
        weekday.locale = Locale(identifier: "en_US_POSIX")
        weekday.dateFormat = "EEEE"
        return [
            "now": DateUtil.iso(now),
            "date": DateUtil.dateOnly(now),
            "weekday": weekday.string(from: now),
            "timezone": zone.identifier,
            "utc_offset_minutes": zone.secondsFromGMT(for: now) / 60,
        ]
    }
}
