import Foundation

/// MCP over Streamable HTTP, stateless: every POST carries JSON-RPC and gets a
/// plain JSON response. No sessions and no server-initiated messages, so GET
/// (SSE stream) and DELETE (end session) answer 405, as the spec allows.
public final class MCPServer: @unchecked Sendable {
    public static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private let token: String
    private let registry: ModuleRegistry
    private let activity: ActivityLog

    private struct RPCError: Error {
        let code: Int
        let message: String
    }

    private struct Context {
        let remote: String
        let userAgent: String
    }

    public init(token: String, registry: ModuleRegistry, activity: ActivityLog) {
        self.token = token
        self.registry = registry
        self.activity = activity
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if request.path == "/healthz" { return .text("ok", status: 200) }
        guard isAuthorized(request) else { return .text("Not found", status: 404) }

        switch request.method {
        case "POST":
            let context = Context(
                remote: request.headers["cf-connecting-ip"] ?? "local (\(request.peer))",
                userAgent: request.headers["user-agent"] ?? ""
            )
            return await handlePost(request, context: context)
        default:
            return HTTPResponse(status: 405, headers: ["Allow": "POST"])
        }
    }

    /// Accepts /mcp/<token>, or /mcp with "Authorization: Bearer <token>".
    private func isAuthorized(_ request: HTTPRequest) -> Bool {
        var path = request.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path.hasPrefix("/mcp/") {
            return constantTimeEquals(String(path.dropFirst("/mcp/".count)), token)
        }
        if path == "/mcp", let auth = request.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            return constantTimeEquals(String(auth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces), token)
        }
        return false
    }

    private func handlePost(_ request: HTTPRequest, context: Context) async -> HTTPResponse {
        guard let message = try? JSONSerialization.jsonObject(with: request.body, options: [.fragmentsAllowed]) else {
            return .json(Self.errorObject(id: nil, code: -32700, message: "Parse error"), status: 400)
        }
        if let batch = message as? [Any] {
            var responses: [Any] = []
            for item in batch {
                if let response = await handleMessage(item, context: context) { responses.append(response) }
            }
            return responses.isEmpty ? HTTPResponse(status: 202) : .json(responses)
        }
        if let response = await handleMessage(message, context: context) { return .json(response) }
        return HTTPResponse(status: 202)
    }

    /// Returns a JSON-RPC response for requests; nil for notifications and client responses.
    private func handleMessage(_ message: Any, context: Context) async -> [String: Any]? {
        guard let object = message as? [String: Any] else {
            return Self.errorObject(id: nil, code: -32600, message: "Invalid Request")
        }
        guard let method = object["method"] as? String else { return nil }
        guard let id = object["id"], !(id is NSNull) else { return nil }
        let params = object["params"] as? [String: Any] ?? [:]
        let started = Date()
        let tool = method == "tools/call" ? params["name"] as? String : nil
        do {
            let result = try await dispatch(method: method, params: params, context: context)
            let toolFailed = result["isError"] as? Bool == true
            activity.record(remote: context.remote, userAgent: context.userAgent, method: method, tool: tool,
                            ok: !toolFailed, started: started, error: toolFailed ? Self.errorText(result) : nil)
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch let error as RPCError {
            activity.record(remote: context.remote, userAgent: context.userAgent, method: method, tool: tool,
                            ok: false, started: started, error: error.message)
            return Self.errorObject(id: id, code: error.code, message: error.message)
        } catch {
            activity.record(remote: context.remote, userAgent: context.userAgent, method: method, tool: tool,
                            ok: false, started: started, error: error.localizedDescription)
            return Self.errorObject(id: id, code: -32603, message: error.localizedDescription)
        }
    }

    private func dispatch(method: String, params: [String: Any], context: Context) async throws -> [String: Any] {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            let clientInfo = params["clientInfo"] as? [String: Any]
            activity.noteInitialize(remote: context.remote, userAgent: context.userAgent,
                                    name: clientInfo?["name"] as? String ?? "unknown",
                                    version: clientInfo?["version"] as? String ?? "")
            return [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "icloud-mcp-bridge", "title": BridgeInfo.name, "version": BridgeInfo.version],
                "instructions": registry.instructions(),
            ]

        case "ping":
            return [:]

        case "tools/list":
            return ["tools": registry.toolDefinitions()]

        case "tools/call":
            let name = params["name"] as? String ?? ""
            switch registry.resolve(name) {
            case .unknown:
                throw RPCError(code: -32602, message: "Unknown tool: \(name.isEmpty ? "(none)" : name)")
            case .unavailable(let reason):
                log("tool \(name) refused: \(reason)")
                return Self.toolError(reason)
            case .found(let module, _):
                let args = Args(params["arguments"] as? [String: Any] ?? [:])
                let started = Date()
                do {
                    var output = try await module.call(name, args)
                    log("tool \(name) ok in \(Int(Date().timeIntervalSince(started) * 1000))ms (\(context.remote))")
                    let extra = output.removeValue(forKey: MCPContent.key) as? [[String: Any]] ?? []
                    let content: [[String: Any]] = extra + [["type": "text", "text": jsonString(output)]]
                    return ["content": content, "structuredContent": output, "isError": false]
                } catch {
                    let text = (error as? ToolError)?.description ?? error.localizedDescription
                    log("tool \(name) failed: \(text)")
                    return Self.toolError(text)
                }
            }

        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func toolError(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(text)"]], "isError": true]
    }

    private static func errorText(_ result: [String: Any]) -> String? {
        ((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    }

    private static func errorObject(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }
}

func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var difference: UInt8 = 0
    for i in 0..<x.count { difference |= x[i] ^ y[i] }
    return difference == 0
}
