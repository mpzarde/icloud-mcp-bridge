import Foundation

/// Where cloudflared and its files live.
public enum Cloudflared {
    public static var directory: URL { Paths.home.appendingPathComponent(".cloudflared", isDirectory: true) }
    /// Written by `cloudflared tunnel login`; lets cloudflared create tunnels and DNS routes.
    public static var certFile: URL { directory.appendingPathComponent("cert.pem") }
    public static func credentialsFile(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }
    /// The bridge's own cloudflared config (not ~/.cloudflared/config.yml, so other tunnels are untouched).
    public static var configFile: URL { Paths.supportDir.appendingPathComponent("cloudflared.yml") }

    /// The cloudflared binary: $ICLOUD_BRIDGE_CLOUDFLARED, Homebrew, /usr/local, or PATH.
    public static func locate() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["ICLOUD_BRIDGE_CLOUDFLARED"], !override.isEmpty {
            candidates.append(override)
        }
        candidates += ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared",
                       Paths.supportDir.appendingPathComponent("bin/cloudflared").path]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/cloudflared")
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    public static func config(for tunnel: TunnelSettings, host: String, port: UInt16) -> String {
        let origin = host == "0.0.0.0" ? "127.0.0.1" : host
        return """
        # Written by iCloud MCP Bridge each time the tunnel starts. Change it in the app's Tunnel pane.
        tunnel: \(tunnel.id)
        credentials-file: \(credentialsFile(tunnel.id).path)
        ingress:
          - hostname: \(tunnel.hostname)
            service: http://\(origin):\(port)
          - service: http_status:404

        """
    }
}

public struct TunnelStatusInfo: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// Not set up, or turned off.
        case off
        case starting
        case connected
        case error
    }

    public var state: State
    public var hostname: String
    /// Connections to Cloudflare's edge that are up (cloudflared normally keeps 4).
    public var connections: Int
    public var pid: Int32?
    public var restarts: Int
    public var lastError: String?
    public var since: Date?

    public init(state: State, hostname: String = "", connections: Int = 0, pid: Int32? = nil, restarts: Int = 0,
                lastError: String? = nil, since: Date? = nil) {
        self.state = state
        self.hostname = hostname
        self.connections = connections
        self.pid = pid
        self.restarts = restarts
        self.lastError = lastError
        self.since = since
    }
}

/// Runs cloudflared as a child of the agent while the tunnel is enabled:
/// writes the config, restarts it with backoff if it exits, stops it with the
/// agent. Its output goes to the agent's log.
public final class TunnelSupervisor: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var running: (tunnel: TunnelSettings, host: String, port: UInt16)?
    private var restarts = 0
    private var lastError: String?
    private var startedAt: Date?
    private var pendingRestart: DispatchWorkItem?
    private let queue = DispatchQueue(label: "icloud-mcp-bridge.tunnel")

    public init() {}

    /// Starts, restarts or stops cloudflared to match the settings.
    public func apply(_ settings: BridgeSettings) {
        let tunnel = settings.tunnel
        let wanted = tunnel.enabled && !tunnel.id.isEmpty && !tunnel.hostname.isEmpty
        lock.lock()
        let same = running.map { $0.tunnel == tunnel && $0.host == settings.host && $0.port == settings.port } ?? false
        let alive = process?.isRunning == true || pendingRestart != nil
        lock.unlock()
        if wanted && same && alive { return }
        stop()
        guard wanted else { return }
        lock.lock()
        running = (tunnel, settings.host, settings.port)
        restarts = 0
        lastError = nil
        lock.unlock()
        start()
    }

    /// Stops cloudflared (on settings change, and when the agent exits).
    public func stop() {
        lock.lock()
        let old = process
        process = nil
        running = nil
        pendingRestart?.cancel()
        pendingRestart = nil
        startedAt = nil
        lock.unlock()
        guard let old, old.isRunning else { return }
        old.terminate()
        let deadline = Date().addingTimeInterval(3)
        while old.isRunning && Date() < deadline { usleep(50_000) }
        if old.isRunning { kill(old.processIdentifier, SIGKILL) }
        log("tunnel: stopped")
    }

    private func start() {
        lock.lock()
        guard let config = running else { lock.unlock(); return }
        pendingRestart = nil
        lock.unlock()

        guard let binary = Cloudflared.locate() else { return fail("cloudflared isn't installed. Set it up in the app's Tunnel pane.", retry: false) }
        guard FileManager.default.fileExists(atPath: Cloudflared.credentialsFile(config.tunnel.id).path) else {
            return fail("The tunnel's credentials (\(Cloudflared.credentialsFile(config.tunnel.id).path)) aren't on this Mac. Create the tunnel again in the Tunnel pane.", retry: false)
        }
        do {
            try Paths.ensureSupportDir()
            try Cloudflared.config(for: config.tunnel, host: config.host, port: config.port)
                .write(to: Cloudflared.configFile, atomically: true, encoding: .utf8)
        } catch {
            return fail("Couldn't write \(Cloudflared.configFile.path): \(error.localizedDescription)", retry: false)
        }
        killOrphans()

        let process = Process()
        process.executableURL = binary
        process.arguments = ["tunnel", "--no-autoupdate", "--config", Cloudflared.configFile.path,
                             "--metrics", "127.0.0.1:\(config.tunnel.metricsPort)", "run", config.tunnel.id]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        var pending = Data()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                Self.logLine(line)
            }
        }
        process.terminationHandler = { [weak self] finished in
            self?.queue.async { self?.exited(finished) }
        }
        do {
            try process.run()
        } catch {
            return fail("Couldn't start cloudflared: \(error.localizedDescription)", retry: true)
        }
        lock.lock()
        self.process = process
        startedAt = Date()
        lock.unlock()
        log("tunnel: started cloudflared (pid \(process.processIdentifier)) for \(config.tunnel.hostname)")
    }

    private func exited(_ finished: Process) {
        lock.lock()
        let current = finished === process
        if current { process = nil }
        lock.unlock()
        guard current else { return } // stopped on purpose
        fail("cloudflared exited with status \(finished.terminationStatus)", retry: true)
    }

    private func fail(_ message: String, retry: Bool) {
        log("tunnel: \(message)")
        lock.lock()
        lastError = message
        guard retry, running != nil else { lock.unlock(); return }
        restarts += 1
        let delay = min(5.0 * pow(2.0, Double(min(restarts - 1, 4))), 60)
        let work = DispatchWorkItem { [weak self] in self?.start() }
        pendingRestart = work
        lock.unlock()
        log("tunnel: restarting in \(Int(delay))s")
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A cloudflared left behind by a crashed agent would hold the same tunnel.
    private func killOrphans() {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", Cloudflared.configFile.path]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        guard (try? pgrep.run()) != nil else { return }
        pgrep.waitUntilExit()
        let pids = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").compactMap { Int32($0) }
        for pid in pids where pid != getpid() {
            log("tunnel: stopping leftover cloudflared (pid \(pid))")
            kill(pid, SIGTERM)
        }
        if !pids.isEmpty { usleep(500_000) }
    }

    private static func logLine(_ line: String) {
        // cloudflared prefixes a timestamp; the log adds its own.
        var text = line.trimmingCharacters(in: .whitespaces)
        if let space = text.firstIndex(of: " "), text.first?.isNumber == true { text = String(text[text.index(after: space)...]) }
        if !text.isEmpty { log("cloudflared: \(text)") }
    }

    private func snapshot() -> (config: (tunnel: TunnelSettings, host: String, port: UInt16)?, process: Process?,
                                restarts: Int, lastError: String?, since: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (running, process, restarts, lastError, startedAt)
    }

    public func status() async -> TunnelStatusInfo {
        let (config, process, restarts, lastError, since) = snapshot()
        guard let config else { return TunnelStatusInfo(state: .off, lastError: lastError) }
        var info = TunnelStatusInfo(state: .starting, hostname: config.tunnel.hostname, pid: process?.processIdentifier,
                                    restarts: restarts, lastError: lastError, since: since)
        guard process?.isRunning == true else {
            info.state = lastError == nil ? .starting : .error
            return info
        }
        // cloudflared's /ready answers 200 once at least one edge connection is up.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(config.tunnel.metricsPort)/ready")!)
        request.timeoutInterval = 1
        if let (data, _) = try? await URLSession.shared.data(for: request),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            info.connections = (json["readyConnections"] as? NSNumber)?.intValue ?? 0
        }
        if info.connections > 0 {
            info.state = .connected
            info.lastError = nil
        }
        return info
    }
}
