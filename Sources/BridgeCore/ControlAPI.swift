import Foundation

/// The local API the app uses to manage the agent. It listens on its own
/// loopback port (not the one the tunnel forwards to) and needs the control
/// token, which never leaves this Mac.
///
///   GET  /status                      AgentStatus
///   GET  /activity?limit=200          ActivitySnapshot
///   POST /reload                      re-read settings.json
///   POST /modules/<id>/authorize      ask macOS for the module's permission (Mail: test the sign-in)
///   POST /secrets/<module>/<name>     {"value": "..."} store a secret in the keychain ("" deletes it)
///   POST /stop                        exit cleanly (launchd won't restart it)
public final class ControlAPI: @unchecked Sendable {
    private let token: String
    private let registry: ModuleRegistry
    private let activity: ActivityLog
    private let startedAt = Date()
    private let host: String
    private let port: UInt16
    private let reload: @Sendable () -> BridgeSettings
    private let tunnel: TunnelSupervisor?

    public init(token: String, registry: ModuleRegistry, activity: ActivityLog, host: String, port: UInt16,
                tunnel: TunnelSupervisor? = nil, reload: @escaping @Sendable () -> BridgeSettings) {
        self.tunnel = tunnel
        self.token = token
        self.registry = registry
        self.activity = activity
        self.host = host
        self.port = port
        self.reload = reload
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // Defense in depth: a request that came through Cloudflare is never a control request.
        if request.headers["cf-connecting-ip"] != nil || request.headers["cf-ray"] != nil {
            return .text("Not found", status: 404)
        }
        guard let auth = request.headers["authorization"], auth.lowercased().hasPrefix("bearer "),
              constantTimeEquals(String(auth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces), token)
        else { return .text("Unauthorized", status: 401) }

        let parts = request.path.split(separator: "/").map(String.init)
        switch (request.method, parts) {
        case ("GET", ["status"]):
            return .encoded(await status())

        case ("GET", ["activity"]):
            let limit = min(max(Int(request.query["limit"] ?? "") ?? 200, 1), 500)
            return .encoded(activity.snapshot(limit: limit))

        case ("POST", ["reload"]):
            let wasEnabled = Set(registry.modules.filter { registry.settings(for: $0).enabled }.map(\.id))
            let settings = reload()
            registry.update(settings)
            tunnel?.apply(settings)
            // A service just switched on asks macOS for its permission now (the
            // prompt waits for the user, so don't hold up this response).
            let switchedOn = registry.modules.filter { registry.settings(for: $0).enabled && !wasEnabled.contains($0.id) }
            let registry = self.registry
            Task.detached {
                for module in switchedOn {
                    let health = await module.requestAccess()
                    registry.record(health, for: module)
                    log("\(module.id) turned on: \(health.summary)")
                }
            }
            await registry.refreshHealth()
            log("settings reloaded: \(registry.modules.map { "\($0.id)=\(registry.settings(for: $0).enabled ? "on" : "off")" }.joined(separator: " "))")
            return .encoded(await status())

        case ("POST", let p) where p.count == 3 && p[0] == "modules" && p[2] == "authorize":
            guard let module = registry.module(id: p[1]) else { return .text("No module \(p[1])", status: 404) }
            log("requesting access for \(module.id)")
            let health = await module.requestAccess()
            registry.record(health, for: module)
            log("\(module.id): \(health.summary)")
            return .encoded(health)

        case ("POST", let p) where p.count == 3 && p[0] == "secrets":
            guard registry.module(id: p[1]) != nil, p[2].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                return .text("Unknown secret", status: 404)
            }
            struct Body: Decodable { var value: String? }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                return .text("Expected {\"value\": \"...\"}", status: 400)
            }
            do {
                try Secrets.set(body.value, module: p[1], name: p[2])
            } catch {
                return .text("\(error)", status: 500)
            }
            log("\(p[1]) \(p[2]) \(nonEmpty(body.value) == nil ? "removed" : "saved") in the keychain")
            return .json(["ok": true])

        case ("POST", ["stop"]):
            log("stop requested from the app")
            let tunnel = self.tunnel
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                tunnel?.stop()
                exit(0)
            }
            return .text("stopping", status: 200)

        default:
            return .text("Not found", status: 404)
        }
    }

    private func status() async -> AgentStatus {
        var modules: [ModuleStatus] = []
        for module in registry.modules {
            let s = registry.settings(for: module)
            let health = await module.health()
            if s.enabled { registry.record(health, for: module) }
            modules.append(ModuleStatus(
                id: module.id, displayName: module.displayName, summary: module.summary, symbolName: module.symbolName,
                isCore: module.isCore, enabled: s.enabled, allowWrites: s.allowWrites,
                tools: module.tools.map(\.name), writeTools: module.tools.filter { $0.isWrite && !module.exportTools.contains($0.name) }.map(\.name),
                exportTools: module.exportTools.sorted(), allowExport: s.allowExport,
                privacySettingsURL: module.privacySettingsURL, health: health
            ))
        }
        return AgentStatus(version: BridgeInfo.version, pid: ProcessInfo.processInfo.processIdentifier,
                           startedAt: startedAt, host: host, port: port, modules: modules,
                           totals: activity.currentTotals, tunnel: await tunnel?.status())
    }
}
