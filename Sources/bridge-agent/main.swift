import BridgeCore
import DriveModule
import EventKitModules
import Foundation
import MailModule
import PhotosModule

// The MCP server. launchd runs it from inside iCloud MCP Bridge.app
// (Contents/MacOS/bridge-agent) after the app registers it with SMAppService.

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: bridge-agent [serve|help] [--host 127.0.0.1] [--port 8765] [--control-port 8764] [--settings FILE]

  serve   (default) run the MCP server and the local control API

Settings come from ~/Library/Application Support/icloud-mcp-bridge/settings.json;
flags override them for this run. ICLOUD_BRIDGE_TOKEN overrides the token file.
For development: --settings uses another settings file, ICLOUD_BRIDGE_DRIVE_ROOT
another folder in place of iCloud Drive.
Logs: ~/Library/Logs/icloud-mcp-bridge.log
"""

var settingsFile = Paths.settingsFile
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
    case "--settings":
        guard let value = arguments.next() else { fail("--settings needs a file") }
        settingsFile = URL(fileURLWithPath: value)
    default: fail("unknown argument: \(arg)")
    }
}

// Re-read with the chosen file, then re-apply the flags.
if settingsFile != Paths.settingsFile {
    let flags = settings
    settings = BridgeSettings.load(from: settingsFile)
    if CommandLine.arguments.contains("--host") { settings.host = flags.host }
    if CommandLine.arguments.contains("--port") { settings.port = flags.port }
    if CommandLine.arguments.contains("--control-port") { settings.controlPort = flags.controlPort }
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
/// Lets modules reach the registry (and so the current settings) once it exists.
final class RegistryRef: @unchecked Sendable { weak var registry: ModuleRegistry? }
let registryRef = RegistryRef()

let drive = DriveModule(
    root: ProcessInfo.processInfo.environment["ICLOUD_BRIDGE_DRIVE_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) },
    readLimitBytes: { [registryRef] in
        (registryRef.registry?.currentSettings.driveReadLimitMB ?? BridgeSettings.defaultDriveReadLimitMB) * 1_000_000
    }
)

/// photos_export writes into iCloud Drive only when the iCloud Drive service is
/// on, allows changes and isn't blocked.
let photos = PhotosModule(driveRoot: drive.root) { [registryRef, drive] in
    guard let registry = registryRef.registry else { return "the bridge isn't ready" }
    let s = registry.settings(for: drive)
    if !s.enabled { return "the iCloud Drive service is turned off in iCloud MCP Bridge." }
    if !s.allowWrites { return "changes are turned off for iCloud Drive in iCloud MCP Bridge." }
    if let reason = registry.blockedReason(drive) { return "iCloud Drive is unavailable: \(reason)" }
    return nil
}

let mail = MailModule { [registryRef] in registryRef.registry?.currentSettings.mail ?? MailSettings() }

let registry = ModuleRegistry(
    modules: [
        system,
        CalendarModule(store: eventKit),
        RemindersModule(store: eventKit),
        drive,
        photos,
        mail,
    ],
    settings: settings
)
system.registry = registry
registryRef.registry = registry
let activity = ActivityLog()

let tunnel = TunnelSupervisor()
let mcp = MCPServer(token: token, registry: registry, activity: activity)
let control = ControlAPI(token: controlToken, registry: registry, activity: activity,
                         host: settings.host, port: settings.port, tunnel: tunnel) {
    var fresh = BridgeSettings.load(from: settingsFile)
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
    tunnel.stop()
    exit(0)
}
sigterm.resume()

log("\(BridgeInfo.name) agent \(BridgeInfo.version) starting (pid \(ProcessInfo.processInfo.processIdentifier))")
servers.forEach { $0.start() }
tunnel.apply(settings)

Task {
    for module in registry.modules where registry.settings(for: module).enabled {
        let health = await module.requestAccess()
        registry.record(health, for: module)
        log("\(module.id): \(health.summary)")
    }
    // Keep checking, so a module blocked by something on the Mac (permission
    // revoked, Spotlight turned off...) is withheld, and comes back once fixed.
    while true {
        try? await Task.sleep(for: .seconds(60))
        await registry.refreshHealth()
    }
}

withExtendedLifetime((servers, sigterm)) {
    dispatchMain()
}
