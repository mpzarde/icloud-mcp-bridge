import AppKit
import BridgeCore
import Foundation
import ServiceManagement

struct TunnelStatus: Equatable {
    /// nil = no public URL configured or not checked yet.
    var publicReachable: Bool?
    var checkedAt: Date?
    var detail = ""
    /// What to do about a failed check, when the cause is recognisable.
    var hint: String?
}

enum ServiceSummary {
    case notInstalled, needsApproval, running, starting, stopped

    var label: String {
        switch self {
        case .notInstalled: return "Not installed"
        case .needsApproval: return "Needs approval"
        case .running: return "Running"
        case .starting: return "Starting…"
        case .stopped: return "Stopped"
        }
    }
}

@MainActor
final class BridgeModel: ObservableObject {
    @Published var serviceStatus: SMAppService.Status = .notRegistered
    @Published var job = ServiceController.JobState()
    @Published var agent: AgentStatus?
    @Published var agentError: String?
    @Published var activity = ActivitySnapshot()
    @Published var settings = BridgeSettings.load()
    @Published var tunnel = TunnelStatus()
    @Published var logText = ""
    @Published var legacyInstalled = false
    @Published var message: String?
    @Published var errorMessage: String?
    @Published var busy = false
    @Published var authorizing: Set<String> = []
    @Published var pane: Pane? = .overview
    private(set) var tunnelSetup: TunnelSetup!

    var logsVisible = false
    let service = ServiceController()
    private var pollTask: Task<Void, Never>?
    private var tick = 0

    init() {
        tunnelSetup = TunnelSetup(model: self)
        // `--pane tunnel` opens the window on that pane.
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--pane"), index + 1 < args.count, let pane = Pane(rawValue: args[index + 1]) {
            self.pane = pane
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Derived state

    var summary: ServiceSummary {
        switch serviceStatus {
        case .requiresApproval: return .needsApproval
        case .enabled:
            if agent != nil { return .running }
            return job.pid != nil ? .starting : .stopped
        default:
            // A dev build run by hand still shows up as running.
            return agent != nil ? .running : .notInstalled
        }
    }

    var isInstalled: Bool { serviceStatus == .enabled || serviceStatus == .requiresApproval }
    var isRunning: Bool { agent != nil }

    var token: String? { Tokens.read(Paths.tokenFile) }

    var localEndpoint: String? {
        token.map { "http://\(settings.host):\(settings.port)/mcp/\($0)" }
    }

    var connectorURL: String? {
        guard let base = settings.publicBase, let token else { return nil }
        return "\(base)/mcp/\(token)"
    }

    // MARK: - Polling

    func refresh() async {
        serviceStatus = service.status
        job = service.jobState()
        legacyInstalled = service.legacyInstalled
        let client = ControlClient(port: settings.controlPort)
        do {
            agent = try await client.status()
            activity = try await client.activity()
            agentError = nil
        } catch {
            agent = nil
            agentError = error.localizedDescription
        }
        if tick % 10 == 0 { await refreshTunnel() }
        tick += 1
        if logsVisible { loadLogs() }
    }

    func refreshTunnel() async {
        var status = TunnelStatus(checkedAt: Date())
        if let base = settings.publicBase, let url = URL(string: "\(base)/healthz") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let host = url.host ?? base
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                status.publicReachable = code == 200 && String(data: data, encoding: .utf8) == "ok"
                status.detail = status.publicReachable == true ? "\(base) answers" : "\(base) returned HTTP \(code)"
                if status.publicReachable != true { status.hint = Self.hint(httpStatus: code, host: host) }
            } catch {
                status.publicReachable = false
                status.detail = "\(base): \(error.localizedDescription)"
                status.hint = await Self.hint(error: error, host: host)
            }
        } else {
            status.detail = "No public hostname yet: set one up in the Tunnel pane."
        }
        tunnel = status
    }

    private static func hint(httpStatus code: Int, host: String) -> String? {
        switch code {
        case 403:
            return "Cloudflare refused the request. Bot Fight Mode or a WAF rule is probably blocking it: add a skip rule for \(host) (Security > WAF), or turn Bot Fight Mode off."
        case 530, 502, 1033:
            return "Cloudflare has the name but can't reach a running tunnel for it. Check that step 5 shows Connected, and that the hostname in step 4 belongs to this tunnel."
        case 404:
            return "Something answered, but not the bridge. The DNS record may point at a different tunnel or service; reconnect the hostname in step 4."
        default:
            return nil
        }
    }

    private static func hint(error: Error, host: String) async -> String? {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return nil }
        switch ns.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            if await publicDNSHasRecord(host) {
                return "Public DNS already has \(host), but this Mac cached an earlier \"not found\" answer (it clears by itself within about 30 minutes). To clear it now, run in Terminal: sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder"
            }
            return "\(host) isn't in public DNS yet. New records usually appear within a minute; if it stays missing, reconnect the hostname in step 4."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorClientCertificateRejected, -1200:
            return certificateHint(host)
        case NSURLErrorTimedOut:
            return "No answer in time. Check that step 5 shows Connected."
        default:
            return nil
        }
    }

    /// Cloudflare's free Universal SSL covers example.com and *.example.com, one level deep.
    static func certificateHint(_ host: String) -> String {
        "Cloudflare has no HTTPS certificate for \(host). Its free certificate covers yourdomain.com and *.yourdomain.com only, one level deep, so a name like mcp.home.yourdomain.com fails. Use a name one level down (e.g. mcp.yourdomain.com) in step 4, or add Advanced Certificate Manager in Cloudflare (SSL/TLS > Edge Certificates)."
    }

    /// Asks Cloudflare's public DNS-over-HTTPS resolver, bypassing this Mac's cache.
    private static func publicDNSHasRecord(_ host: String) async -> Bool {
        var components = URLComponents(string: "https://cloudflare-dns.com/dns-query")!
        components.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        var request = URLRequest(url: components.url!)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 5
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = json["Answer"] as? [[String: Any]] else { return false }
        return !answers.isEmpty
    }

    // MARK: - Service actions

    func install() {
        perform("Installed. The agent starts now and at every login.") {
            // Creates the token before first start, so the endpoint can be shown right away.
            _ = try Tokens.loadOrCreate(Paths.tokenFile, migrateFrom: Paths.legacyTokenFile)
            if self.service.legacyInstalled { try self.service.removeLegacy() }
            try self.service.install()
            if self.service.status == .requiresApproval {
                self.service.openLoginItems()
                throw ToolError("macOS needs you to allow iCloud MCP Bridge in System Settings > General > Login Items.")
            }
        }
    }

    func remove() {
        perform("Removed. The agent is stopped and won't start at login.") {
            try await self.service.remove()
        }
    }

    func start() { perform("Started.") { try self.service.start() } }
    func stop() { perform("Stopped. It starts again at next login, or with Start.") { try self.service.stop() } }
    func restart() { perform("Restarted.") { try self.service.restart() } }

    func removeLegacy() {
        perform("Removed the old master-mcp install.") { try self.service.removeLegacy() }
    }

    // MARK: - Modules

    func moduleSettings(_ module: ModuleStatus) -> ModuleSettings {
        settings.modules[module.id] ?? ModuleSettings(enabled: module.enabled, allowWrites: module.allowWrites, allowExport: module.allowExport ?? false)
    }

    func setModule(_ module: ModuleStatus, enabled: Bool? = nil, allowWrites: Bool? = nil, allowExport: Bool? = nil) {
        var value = moduleSettings(module)
        if let enabled { value.enabled = enabled }
        if let allowWrites { value.allowWrites = allowWrites }
        if let allowExport { value.allowExport = allowExport }
        settings.modules[module.id] = value
        saveSettings(restart: false)
    }

    func setDriveReadLimit(megabytes: Int) {
        let value = max(1, megabytes)
        guard value != settings.driveReadLimitMB else { return }
        settings.driveReadLimitMB = value
        saveSettings(restart: false)
    }

    /// Saves the Mail account; a non-empty password goes to the agent's keychain.
    /// Then signs in once, so the pane shows whether it works.
    func saveMail(_ mail: MailSettings, password: String) {
        settings.mail = mail
        perform(nil) {
            try self.settings.save()
            guard self.isRunning else {
                self.message = "Saved. Start the service to store the password and sign in."
                return
            }
            let client = ControlClient(port: self.settings.controlPort)
            _ = try await client.reload()
            if !password.isEmpty {
                try await client.setSecret(module: "mail", name: "password", value: password)
            }
            self.authorizing.insert("mail")
            defer { self.authorizing.remove("mail") }
            let health = try await client.authorize("mail")
            self.message = "Mail: \(health.summary)"
            await self.refresh()
        }
    }

    func authorize(_ module: ModuleStatus) {
        authorizing.insert(module.id)
        Task {
            defer { authorizing.remove(module.id) }
            do {
                let health = try await ControlClient(port: settings.controlPort).authorize(module.id)
                message = "\(module.displayName): \(health.summary)"
                await refresh()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func openPrivacySettings(_ module: ModuleStatus) {
        if let string = module.privacySettingsURL, let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    func openFixSettings(_ module: ModuleStatus) {
        if let string = module.health.fixURL, let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Settings

    /// Saves settings.json and tells the agent. Port changes need a restart.
    func saveSettings(restart: Bool) {
        perform(restart ? "Saved. Restarting the agent…" : nil) {
            try self.settings.save()
            if restart {
                if self.isInstalled { try self.service.restart() }
            } else if self.isRunning {
                _ = try await ControlClient(port: self.settings.controlPort).reload()
            }
        }
    }

    func rotateToken() {
        perform("New token created. Update the connector URL in Claude.") {
            try Tokens.rotate(Paths.tokenFile)
            if self.isInstalled { try self.service.restart() }
        }
    }

    // MARK: - Move to another Mac

    func exportForAnotherMac(to url: URL, password: String, includeCert: Bool, stopTunnelHere: Bool) {
        perform(nil) {
            let bundle = try MigrationBundle.collect(includeCert: includeCert)
            let data = try bundle.sealed(password: password)
            guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw ToolError("Couldn't write \(url.path)")
            }
            if stopTunnelHere && self.settings.tunnel.enabled {
                self.settings.tunnel.enabled = false
                try self.settings.save()
                if self.isRunning { _ = try await ControlClient(port: self.settings.controlPort).reload() }
                self.message = "Exported. The tunnel is off on this Mac; import the file on the other Mac."
            } else {
                self.message = "Exported to \(url.lastPathComponent). Keep it private: it holds the connector's token."
            }
        }
    }

    func importFromAnotherMac(_ bundle: MigrationBundle, runTunnel: Bool) {
        perform(nil) {
            let result = try bundle.install(runTunnel: runTunnel)
            self.settings = BridgeSettings.load()
            self.tunnelSetup.hostname = self.settings.tunnel.hostname
            if !self.settings.tunnel.name.isEmpty { self.tunnelSetup.tunnelName = self.settings.tunnel.name }
            if self.isInstalled {
                try self.service.restart()
            } else {
                try self.service.install()
            }
            var text = "Imported from \(bundle.fromMac). The connector URL is the same as before."
            if !result.notes.isEmpty { text += " " + result.notes.joined(separator: " ") }
            self.message = text
            await self.tunnelSetup.refresh()
        }
    }

    func copy(_ text: String?, what: String) {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        message = "Copied \(what)."
    }

    // MARK: - Logs

    func loadLogs() {
        guard let handle = try? FileHandle(forReadingFrom: Paths.logFile) else {
            logText = "No log yet at \(Paths.logFile.path)"
            return
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 256 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data = handle.readDataToEndOfFile()
        var text = String(decoding: data, as: UTF8.self)
        if size > window, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        if text != logText { logText = text }
    }

    func clearLogs() {
        try? FileManager.default.removeItem(at: Paths.logFile.appendingPathExtension("1"))
        try? Data().write(to: Paths.logFile)
        loadLogs()
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Helpers

    private func perform(_ success: String?, _ action: @escaping () async throws -> Void) {
        busy = true
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                try await action()
                if let success { message = success }
            } catch {
                errorMessage = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(600))
            await refresh()
        }
    }
}
