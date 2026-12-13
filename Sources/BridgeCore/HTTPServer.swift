import Foundation
import Network

/// A deliberately small HTTP/1.1 server on Network.framework. It only needs to
/// serve one local client (cloudflared), so it handles one request at a time
/// per connection, with Content-Length or chunked request bodies and keep-alive.

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    public let headers: [String: String] // keys lowercased
    public let body: Data
    /// The TCP peer, e.g. "127.0.0.1" (cloudflared). The real client is in cf-connecting-ip.
    public let peer: String
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String] = [:]
    public var body = Data()

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func text(_ text: String, status: Int) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    public static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: jsonData(object))
    }

    public static func encoded<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        guard let data = try? ControlJSON.encoder.encode(value) else { return .text("encoding failed", status: 500) }
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }
}

public final class HTTPServer {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let queue: DispatchQueue
    private let handler: Handler
    private let description: String

    public init(name: String, host: String, port: UInt16, handler: @escaping Handler) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port), port > 0 else { throw ToolError("invalid port \(port)") }
        queue = DispatchQueue(label: "icloud-mcp-bridge.http.\(name)")
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        listener = try NWListener(using: parameters)
        self.handler = handler
        description = "\(name) on http://\(host):\(port)"
    }

    public func start() {
        let description = self.description
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                log("listening: \(description)")
            case .failed(let error):
                log("error: \(description) failed: \(error)")
                exit(1)
            default:
                break
            }
        }
        let handler = self.handler
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            HTTPConnection(connection: connection, queue: queue, handler: handler).start()
        }
        listener.start(queue: queue)
    }
}

private final class HTTPConnection {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    private enum ParseResult {
        case needMore
        case failure(Int, String)
        case request(HTTPRequest, Int)
    }

    private enum ChunkResult {
        case needMore
        case failure
        case done(Data, Int)
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: HTTPServer.Handler
    private var buffer = Data()

    init(connection: NWConnection, queue: DispatchQueue, handler: @escaping HTTPServer.Handler) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [connection] state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil {
                self.connection.cancel()
                return
            }
            self.process(isComplete: isComplete)
        }
    }

    private func process(isComplete: Bool) {
        switch parse() {
        case .needMore:
            if isComplete { connection.cancel() } else { receive() }
        case .failure(let status, let message):
            send(.text(message, status: status), close: true)
        case .request(let request, let consumed):
            buffer = Data(buffer.dropFirst(consumed))
            let close = isComplete || request.headers["connection"]?.lowercased() == "close"
            let handler = self.handler
            Task {
                let response = await handler(request)
                self.queue.async { self.send(response, close: close) }
            }
        }
    }

    private func send(_ response: HTTPResponse, close: Bool) {
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = close ? "close" : "keep-alive"
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { error in
            if close || error != nil {
                self.connection.cancel()
            } else {
                self.process(isComplete: false)
            }
        })
    }

    private func parse() -> ParseResult {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > Self.maxHeaderBytes ? .failure(431, "Request headers too large") : .needMore
        }
        guard let head = String(data: buffer.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) else {
            return .failure(400, "Bad request")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .failure(400, "Bad request line") }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let bodyStart = headerEnd.upperBound
        var body = Data()
        var consumed = bodyStart
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            switch decodeChunked(from: bodyStart) {
            case .needMore: return .needMore
            case .failure: return .failure(400, "Bad chunked body")
            case .done(let decoded, let end):
                body = decoded
                consumed = end
            }
        } else if let lengthString = headers["content-length"] {
            guard let length = Int(lengthString), length >= 0 else { return .failure(400, "Bad Content-Length") }
            guard length <= Self.maxBodyBytes else { return .failure(413, "Request body too large") }
            guard buffer.count - bodyStart >= length else { return .needMore }
            body = buffer.subdata(in: bodyStart..<(bodyStart + length))
            consumed = bodyStart + length
        }

        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
        let request = HTTPRequest(method: String(requestLine[0]).uppercased(), path: path,
                                  query: Self.parseQuery(target), headers: headers, body: body, peer: peer)
        return .request(request, consumed)
    }

    private var peer: String {
        if case .hostPort(let host, _) = connection.endpoint { return "\(host)" }
        return "\(connection.endpoint)"
    }

    private static func parseQuery(_ target: String) -> [String: String] {
        guard let components = URLComponents(string: "http://x\(target)") else { return [:] }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return query
    }

    private func decodeChunked(from start: Int) -> ChunkResult {
        let crlf = Data("\r\n".utf8)
        var index = start
        var output = Data()
        while true {
            guard let lineEnd = buffer.range(of: crlf, in: index..<buffer.count) else { return .needMore }
            let sizeLine = String(data: buffer.subdata(in: index..<lineEnd.lowerBound), encoding: .ascii) ?? ""
            let sizeHex = sizeLine.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeHex, radix: 16), size >= 0 else { return .failure }
            index = lineEnd.upperBound
            if size == 0 {
                // Skip optional trailers up to the terminating empty line.
                while true {
                    guard let trailerEnd = buffer.range(of: crlf, in: index..<buffer.count) else { return .needMore }
                    let isEmptyLine = trailerEnd.lowerBound == index
                    index = trailerEnd.upperBound
                    if isEmptyLine { return .done(output, index) }
                }
            }
            guard output.count + size <= Self.maxBodyBytes else { return .failure }
            guard buffer.count >= index + size + 2 else { return .needMore }
            output.append(buffer.subdata(in: index..<(index + size)))
            index += size + 2
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}
