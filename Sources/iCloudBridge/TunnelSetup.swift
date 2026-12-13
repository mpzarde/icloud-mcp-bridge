import AppKit
import BridgeCore
import Foundation

/// Drives the Tunnel pane: detects each setup step's state and runs the
/// cloudflared/Homebrew commands for it, streaming their output.
@MainActor
final class TunnelSetup: ObservableObject {
    struct RemoteTunnel: Decodable, Identifiable, Equatable {
        struct Connection: Decodable, Equatable {}
        let id: String
        let name: String
        let connections: [Connection]?
        var hasCredentials: Bool { FileManager.default.fileExists(atPath: Cloudflared.credentialsFile(id).path) }
    }

    @Published var cloudflared: URL?
    @Published var version: String?
    @Published var brew: URL?
    @Published var loggedIn = false
    @Published var tunnels: [RemoteTunnel]?
    @Published var listError: String?
    @Published var otherCloudflared: [String] = []
    @Published var checking = false

    @Published var tunnelName: String
    @Published var hostname = ""

    /// Command console.
    @Published var running: String?
    @Published var output = ""
    @Published var loginURL: URL?
    @Published var dnsConflict = false
    /// After a hostname change: the old DNS record that cloudflared can't remove.
    @Published var oldRecordNote: String?

    private unowned let model: BridgeModel
    private var process: Process?

    init(model: BridgeModel) {
        self.model = model
        let mac = (Host.current().localizedName ?? "mac")
            .lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { if !($1 == "-" && $0.hasSuffix("-")) { $0.append($1) } }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        tunnelName = model.settings.tunnel.name.isEmpty ? "icloud-mcp-bridge-\(mac.isEmpty ? "mac" : mac)" : model.settings.tunnel.name
        hostname = model.settings.tunnel.hostname
    }

    private var tunnel: TunnelSettings { model.settings.tunnel }

    // MARK: - Step state

    var installed: Bool { cloudflared != nil }
    var tunnelReady: Bool {
        guard !tunnel.id.isEmpty, FileManager.default.fileExists(atPath: Cloudflared.credentialsFile(tunnel.id).path) else { return false }
        return tunnels.map { $0.contains { $0.id == tunnel.id } } ?? true
    }
    var hostnameReady: Bool { tunnelReady && !tunnel.hostname.isEmpty }
    var connected: Bool { model.agent?.tunnel?.state == .connected }
    var reachable: Bool { connected && model.tunnel.publicReachable == true }

    /// A tunnel in the account with the chosen name.
    var existingNamed: RemoteTunnel? { tunnels?.first { $0.name == tunnelName } }

    // MARK: - Detection

    func refresh() async {
        checking = true
        defer { checking = false }
        let found = Cloudflared.locate()
        if found != cloudflared || version == nil {
            cloudflared = found
            version = nil
            if let found, let (code, text) = try? await capture(found, ["--version"]), code == 0 {
                version = text.split(separator: "\n").first.map(String.init)
            }
        }
        brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
        loggedIn = FileManager.default.fileExists(atPath: Cloudflared.certFile.path)

        if let cloudflared, loggedIn {
            do {
                let (code, text) = try await capture(cloudflared, ["tunnel", "list", "--output", "json"])
                if code == 0, let data = text.data(using: .utf8) {
                    tunnels = try JSONDecoder().decode([RemoteTunnel].self, from: Self.jsonPart(data))
                    listError = nil
                } else {
                    listError = text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } catch {
                listError = error.localizedDescription
            }
        } else {
            tunnels = nil
        }

        if let (_, text) = try? await capture(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-fl", "cloudflared"]) {
            otherCloudflared = text.split(separator: "\n").map(String.init)
                .filter { !$0.contains(Cloudflared.configFile.path) && !$0.contains("pgrep") }
        }
    }

    /// cloudflared can print log lines before the JSON; keep from the first '['.
    private static func jsonPart(_ data: Data) -> Data {
        guard let start = data.firstIndex(of: UInt8(ascii: "[")) else { return data }
        return data[start...]
    }

    // MARK: - Actions

    func install() {
        guard let brew else { return }
        Task {
            if await run("Installing cloudflared", brew, ["install", "cloudflared"]) {
                model.message = "cloudflared is installed."
            }
            await refresh()
        }
    }

    func login() {
        guard let cloudflared else { return }
        Task {
            if await run("Waiting for you to sign in to Cloudflare in your browser", cloudflared, ["tunnel", "login"]) {
                model.message = "Signed in to Cloudflare."
            }
            loginURL = nil
            await refresh()
        }
    }

    func createTunnel() {
        guard let cloudflared else { return }
        let name = tunnelName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        Task {
            let ok = await run("Creating the tunnel", cloudflared, ["tunnel", "create", name])
            await refresh()
            if ok, let created = tunnels?.first(where: { $0.name == name }) {
                use(created)
            }
        }
    }

    func use(_ remote: RemoteTunnel) {
        guard remote.hasCredentials else { return }
        model.settings.tunnel.name = remote.name
        model.settings.tunnel.id = remote.id
        if model.settings.tunnel.hostname.isEmpty == false && !hostnameReady { model.settings.tunnel.hostname = "" }
        model.saveSettings(restart: false)
        model.message = "Using tunnel \(remote.name)."
    }

    /// The hostname as typed, without scheme, path or trailing dot.
    var cleanHostname: String {
        var host = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where host.hasPrefix(scheme) { host.removeFirst(scheme.count) }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// a.b.example.com: deeper than Cloudflare's free certificate covers, unless the
    /// zone itself has more labels (like example.co.uk), which can't be told apart here.
    var looksTwoLevelsDeep: Bool { cleanHostname.split(separator: ".").count >= 4 }

    var hostnameValid: Bool {
        let host = cleanHostname
        return host.split(separator: ".").count >= 2 && host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }
    }

    func routeHostname(overwrite: Bool) {
        guard let cloudflared, hostnameValid, !tunnel.id.isEmpty else { return }
        let host = cleanHostname
        dnsConflict = false
        Task {
            let args = ["tunnel", "route", "dns"] + (overwrite ? ["--overwrite-dns"] : []) + [tunnel.id, host]
            let previous = model.settings.tunnel.hostname
            if await run("Pointing \(host) at the tunnel", cloudflared, args) {
                if !previous.isEmpty && previous != host {
                    oldRecordNote = "The DNS record for \(previous) still exists in Cloudflare (cloudflared can't remove records). Delete it in the Cloudflare dashboard under DNS > Records if you no longer need it."
                }
                model.settings.tunnel.hostname = host
                model.settings.publicURL = "https://\(host)"
                model.saveSettings(restart: false)
                model.message = "\(host) now routes to the tunnel."
            } else if output.contains("already exists") {
                dnsConflict = true
            }
        }
    }

    func setRunning(_ on: Bool) {
        model.settings.tunnel.enabled = on
        model.saveSettings(restart: false)
        if on { Task { try? await Task.sleep(for: .seconds(6)); await model.refreshTunnel() } }
    }

    func cancel() {
        process?.terminate()
    }

    // MARK: - Running commands

    /// Runs a command, showing it and its output in the console. True on exit status 0.
    @discardableResult
    private func run(_ title: String, _ tool: URL, _ args: [String]) async -> Bool {
        guard running == nil else { return false }
        running = title
        loginURL = nil
        output = "$ \(([tool.lastPathComponent] + args).joined(separator: " "))\n"
        defer { running = nil; process = nil }

        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.environment = Self.environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: chunk, as: UTF8.self)
            Task { @MainActor in self?.append(text) }
        }
        let finished = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in continuation.yield(); continuation.finish() }
        }
        do {
            try process.run()
        } catch {
            append("Couldn't run \(tool.path): \(error.localizedDescription)\n")
            return false
        }
        self.process = process
        for await _ in finished {}
        try? await Task.sleep(for: .milliseconds(200)) // let the last output arrive
        let code = process.terminationStatus
        append(code == 0 ? "\n✓ Done.\n" : "\n✗ Exited with status \(code).\n")
        return code == 0
    }

    private func append(_ text: String) {
        output += text
        if loginURL == nil, let range = output.range(of: #"https://dash\.cloudflare\.com/argotunnel\S*"#, options: .regularExpression) {
            loginURL = URL(string: String(output[range]))
        }
    }

    /// Runs quietly and returns (status, output).
    private nonisolated func capture(_ tool: URL, _ args: [String]) async throws -> (Int32, String) {
        try await Task.detached {
            let process = Process()
            process.executableURL = tool
            process.arguments = args
            process.environment = TunnelSetup.environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }

    /// Apps opened from Finder get a minimal PATH; Homebrew needs its own.
    nonisolated static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOME"] = NSHomeDirectory()
        return env
    }
}
