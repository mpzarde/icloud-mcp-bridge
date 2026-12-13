import BridgeCore
import EventKitModules
import Foundation

// The MCP server. launchd runs it from inside iCloud MCP Bridge.app
// (Contents/MacOS/bridge-agent) after the app registers it with SMAppService.

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: bridge-agent [serve|help] [--host 127.0.0.1] [--port 8765] [--control-port 8764]

  serve   (default) run the MCP server and the local control API

Settings come from ~/Library/Application Support/icloud-mcp-bridge/settings.json;
flags override them for this run. ICLOUD_BRIDGE_TOKEN overrides the token file.
Logs: ~/Library/Logs/icloud-mcp-bridge.log
"""

var settings = BridgeSettings.load()
var arguments = CommandLine.arguments.dropFirst().makeIterator()
var command = "serve"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n\n\(usage)\n".utf8))
    exit(2)
}

while let arg = arguments.next() {
    if arg.hasPrefix("-psn") { continue }
    switch arg {
    case "serve", "help": command = arg
    case "-h", "--help": command = "help"
    case "--host":
        guard let value = arguments.next() else { fail("--host needs a value") }
        settings.host = value
    case "--port":
        guard let value = arguments.next().flatMap(UInt16.init) else { fail("--port needs a port number") }
        settings.port = value
    case "--control-port":
        guard let value = arguments.next().flatMap(UInt16.init) else { fail("--control-port needs a port number") }
        settings.controlPort = value
    default: fail("unknown argument: \(arg)")
    }
}

if command == "help" {
    print(usage)
    exit(0)
}

Log.configure(file: Paths.logFile)
let overrides = settings // flags given on the command line win over the file on reload

let token: String
let controlToken: String
do {
    if let env = ProcessInfo.processInfo.environment["ICLOUD_BRIDGE_TOKEN"], !env.isEmpty {
        guard Tokens.isValid(env) else { fail("ICLOUD_BRIDGE_TOKEN must be 32+ letters, digits, '-' or '_'") }
        token = env
    } else {
        token = try Tokens.loadOrCreate(Paths.tokenFile, migrateFrom: Paths.legacyTokenFile)
    }
    controlToken = try Tokens.loadOrCreate(Paths.controlTokenFile)
} catch {
    log("error: tokens: \(error)")
    exit(1)
}

let eventKit = EventKitStore()
let system = SystemModule()
let registry = ModuleRegistry(
    modules: [
        system,
        CalendarModule(store: eventKit),
        RemindersModule(store: eventKit),
    ],
    settings: settings
)
system.registry = registry
let activity = ActivityLog()

let mcp = MCPServer(token: token, registry: registry, activity: activity)
let control = ControlAPI(token: controlToken, registry: registry, activity: activity,
                         host: settings.host, port: settings.port) {
    var fresh = BridgeSettings.load()
    // Ports and host only change on restart; keep what this process is bound to.
    fresh.host = overrides.host
    fresh.port = overrides.port
    fresh.controlPort = overrides.controlPort
    return fresh
}

let servers: [HTTPServer]
do {
    servers = [
        try HTTPServer(name: "mcp", host: settings.host, port: settings.port) { await mcp.handle($0) },
        try HTTPServer(name: "control", host: "127.0.0.1", port: settings.controlPort) { await control.handle($0) },
    ]
} catch {
    log("error: could not create listener: \(error)")
    exit(1)
}

// launchd's KeepAlive restarts the agent only after an unsuccessful exit, so
// SIGTERM (launchctl kill, logout, "Stop" in the app) exits 0 and stays stopped.
signal(SIGTERM, SIG_IGN)
let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigterm.setEventHandler {
    log("SIGTERM: stopping")
    exit(0)
}
sigterm.resume()

log("\(BridgeInfo.name) agent \(BridgeInfo.version) starting (pid \(ProcessInfo.processInfo.processIdentifier))")
servers.forEach { $0.start() }

Task {
    for module in registry.modules where registry.settings(for: module).enabled {
        let health = await module.requestAccess()
        log("\(module.id): \(health.summary)")
    }
}

withExtendedLifetime((servers, sigterm)) {
    dispatchMain()
}
