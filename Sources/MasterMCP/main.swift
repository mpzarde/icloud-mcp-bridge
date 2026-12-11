import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let config: Config
do {
    config = try Config.parse(CommandLine.arguments, environment: ProcessInfo.processInfo.environment)
} catch {
    log("error: \(error)")
    FileHandle.standardError.write(Data((Config.usage + "\n").utf8))
    exit(2)
}

let eventKit = EventKitStore()

switch config.command {
case .help:
    print(Config.usage)
    exit(0)

case .status:
    print(EventKitStore.statusSummary())
    exit(0)

case .authorize:
    // Run this via `open ~/Applications/MasterMCP.app --args authorize` so macOS
    // attributes the permission prompt to MasterMCP itself (not to Terminal).
    Task {
        let result = await eventKit.requestAccess()
        print("calendars: \(result.events ? "granted" : "NOT granted")")
        print("reminders: \(result.reminders ? "granted" : "NOT granted")")
        exit(result.events && result.reminders ? 0 : 1)
    }
    dispatchMain()

case .serve:
    let mcp = MCPServer(token: config.token ?? "", tools: ToolRegistry(store: eventKit))
    let server: HTTPServer
    do {
        server = try HTTPServer(host: config.host, port: config.port) { request in
            await mcp.handle(request)
        }
    } catch {
        log("error: could not create listener: \(error)")
        exit(1)
    }
    server.start()
    Task {
        let result = await eventKit.requestAccess()
        log("access: calendars=\(result.events) reminders=\(result.reminders)")
        if !(result.events && result.reminders) {
            log("warning: missing access. Run: open ~/Applications/MasterMCP.app --args authorize")
        }
    }
    withExtendedLifetime(server) {
        dispatchMain()
    }
}
