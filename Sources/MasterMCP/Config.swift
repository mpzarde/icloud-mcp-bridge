import Foundation

enum Command {
    case serve, authorize, status, help
}

struct ConfigError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Config {
    var command: Command = .serve
    var host = "127.0.0.1"
    var port: UInt16 = 8765
    var token: String?

    static let defaultTokenFile = NSHomeDirectory() + "/.config/master-mcp/token"

    static let usage = """
    usage: master-mcp [serve|authorize|status] [--host 127.0.0.1] [--port 8765] [--token-file PATH]

      serve      (default) run the MCP Streamable HTTP server
      authorize  request Calendars + Reminders access, then exit
      status     print current Calendars/Reminders permission status

    environment:
      MASTER_MCP_TOKEN       secret used in the endpoint path /mcp/<token> (min 32 chars)
      MASTER_MCP_TOKEN_FILE  file holding the token (default ~/.config/master-mcp/token)
      MASTER_MCP_HOST, MASTER_MCP_PORT
    """

    static func parse(_ argv: [String], environment env: [String: String]) throws -> Config {
        var config = Config()
        var tokenFile = env["MASTER_MCP_TOKEN_FILE"] ?? defaultTokenFile
        if let host = env["MASTER_MCP_HOST"], !host.isEmpty { config.host = host }
        if let portString = env["MASTER_MCP_PORT"] {
            guard let port = UInt16(portString) else { throw ConfigError("MASTER_MCP_PORT must be a port number") }
            config.port = port
        }

        var iterator = argv.dropFirst().makeIterator()
        while let arg = iterator.next() {
            if arg.hasPrefix("-psn") { continue } // LaunchServices process serial number
            switch arg {
            case "serve": config.command = .serve
            case "authorize": config.command = .authorize
            case "status": config.command = .status
            case "help", "-h", "--help": config.command = .help
            case "--port":
                guard let value = iterator.next(), let port = UInt16(value) else {
                    throw ConfigError("--port needs a port number")
                }
                config.port = port
            case "--host":
                guard let value = iterator.next() else { throw ConfigError("--host needs a value") }
                config.host = value
            case "--token-file":
                guard let value = iterator.next() else { throw ConfigError("--token-file needs a path") }
                tokenFile = value
            default:
                throw ConfigError("unknown argument: \(arg)")
            }
        }

        if let token = env["MASTER_MCP_TOKEN"], !token.isEmpty {
            config.token = token
        } else if let data = FileManager.default.contents(atPath: tokenFile),
                  let text = String(data: data, encoding: .utf8) {
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { config.token = token }
        }

        if config.command == .serve {
            guard let token = config.token else {
                throw ConfigError("no token. Create \(tokenFile) (scripts/install.sh does this) or set MASTER_MCP_TOKEN")
            }
            guard token.count >= 32 else { throw ConfigError("token must be at least 32 characters") }
            guard token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
                throw ConfigError("token may only contain letters, digits, '-' and '_'")
            }
        }
        return config
    }
}

func log(_ message: String) {
    let timestamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    FileHandle.standardError.write(Data("[\(timestamp)] \(message)\n".utf8))
}
