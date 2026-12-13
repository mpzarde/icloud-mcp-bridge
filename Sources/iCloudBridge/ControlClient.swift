import BridgeCore
import Foundation

/// Talks to the agent's local control API (127.0.0.1:<controlPort>).
struct ControlClient {
    var port: UInt16

    private var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }

    func status() async throws -> AgentStatus { try await request("GET", "/status") }
    func activity(limit: Int = 200) async throws -> ActivitySnapshot { try await request("GET", "/activity?limit=\(limit)") }
    func reload() async throws -> AgentStatus { try await request("POST", "/reload") }
    func authorize(_ module: String) async throws -> ModuleHealth {
        // The macOS prompt waits for the user, so allow longer than usual.
        try await request("POST", "/modules/\(module)/authorize", timeout: 300)
    }

    struct OK: Decodable { var ok: Bool }
    /// Hands a secret to the agent, which keeps it in the keychain ("" deletes it).
    func setSecret(module: String, name: String, value: String) async throws {
        let body = try JSONEncoder().encode(["value": value])
        let _: OK = try await request("POST", "/secrets/\(module)/\(name)", body: body)
    }

    private func request<T: Decodable>(_ method: String, _ path: String, timeout: TimeInterval = 3, body: Data? = nil) async throws -> T {
        guard let token = Tokens.read(Paths.controlTokenFile) else {
            throw ToolError("The agent hasn't run yet (no control token).")
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw ToolError("control API \(path): HTTP \(code) \(String(data: data, encoding: .utf8) ?? "")")
        }
        return try ControlJSON.decoder.decode(T.self, from: data)
    }
}
