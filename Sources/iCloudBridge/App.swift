import AppKit
import BridgeCore
import ServiceManagement
import SwiftUI

@main
enum Entry {
    static func main() {
        // Headless commands for the Makefile (install, uninstall): run without UI and exit.
        let args = CommandLine.arguments
        if args.contains("--unregister") || args.contains("--register") || args.contains("--service-status")
            || args.contains("--export") || args.contains("--import") {
            exit(Headless.run(args))
        }
        BridgeApp.main()
    }
}

enum Headless {
    static func run(_ args: [String]) -> Int32 {
        let service = SMAppService.agent(plistName: Paths.agentPlistName)
        if let i = args.firstIndex(of: "--export") ?? args.firstIndex(of: "--import") {
            return migrate(args, at: i, service: service)
        }
        if args.contains("--service-status") {
            print(service.status.label)
            return 0
        }
        if args.contains("--register") {
            do {
                try service.register()
                print(service.status.label)
                return 0
            } catch {
                print("register failed: \(error.localizedDescription)")
                return 1
            }
        }
        let done = DispatchSemaphore(value: 0)
        var code: Int32 = 0
        service.unregister { error in
            if let error {
                print("unregister: \(error.localizedDescription)")
                code = 1
            }
            done.signal()
        }
        done.wait()
        return code
    }

    /// `--export FILE [--no-cert]` / `--import FILE [--no-tunnel]`. The password comes from
    /// $ICLOUD_BRIDGE_MIGRATION_PASSWORD or is asked for on the terminal.
    private static func migrate(_ args: [String], at index: Int, service: SMAppService) -> Int32 {
        guard index + 1 < args.count else { print("usage: --export FILE | --import FILE"); return 2 }
        let file = URL(fileURLWithPath: args[index + 1])
        let password = ProcessInfo.processInfo.environment["ICLOUD_BRIDGE_MIGRATION_PASSWORD"]
            ?? String(cString: getpass("Password: "))
        do {
            if args[index] == "--export" {
                let bundle = try MigrationBundle.collect(includeCert: !args.contains("--no-cert"))
                let data = try bundle.sealed(password: password)
                guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    throw ToolError("Couldn't write \(file.path)")
                }
                print("exported \(bundle.hostname.isEmpty ? "(no tunnel)" : bundle.hostname) to \(file.path)")
            } else {
                let data = try Data(contentsOf: file)
                let bundle = try MigrationBundle.open(data, password: password)
                let result = try bundle.install(runTunnel: !args.contains("--no-tunnel"))
                print("imported from \(bundle.fromMac): \(bundle.hostname.isEmpty ? "(no tunnel)" : bundle.hostname)")
                if let backup = result.backupDir { print("previous files saved in \(backup.path)") }
                result.notes.forEach { print("note: \($0)") }
                if service.status == .enabled {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                    p.arguments = ["kickstart", "-k", "gui/\(getuid())/\(Paths.agentLabel)"]
                    try? p.run()
                    p.waitUntilExit()
                    print("service restarted")
                }
            }
            return 0
        } catch {
            print("error: \(error)")
            return 1
        }
    }
}

struct BridgeApp: App {
    @StateObject private var model = BridgeModel()

    var body: some Scene {
        Window(BridgeInfo.name, id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 860, minHeight: 560)
        }
        .defaultSize(width: 960, height: 640)

        MenuBarExtra {
            MenuContent().environmentObject(model)
        } label: {
            Image(systemName: model.isRunning ? "icloud.fill" : "icloud.slash")
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("\(BridgeInfo.name): \(model.summary.label)")
        if let agent = model.agent {
            Text("\(agent.totals.toolCalls) tool calls · \(agent.modules.filter(\.enabled).count) services on")
        }
        Divider()
        Button("Open \(BridgeInfo.name)…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        if model.isInstalled {
            if model.isRunning {
                Button("Restart") { model.restart() }
                Button("Stop") { model.stop() }
            } else {
                Button("Start") { model.start() }
            }
        } else {
            Button("Install Service") { model.install() }
        }
        Button("Copy Connector URL") { model.copy(model.connectorURL ?? model.localEndpoint, what: "the connector URL") }
            .disabled(model.token == nil)
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

enum Pane: String, CaseIterable, Identifiable {
    case overview, modules, tunnel, connections, logs, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .modules: return "Services"
        case .tunnel: return "Tunnel"
        case .connections: return "Connections"
        case .logs: return "Logs"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .modules: return "square.stack.3d.up"
        case .tunnel: return "network"
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .logs: return "doc.text.magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: BridgeModel

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $model.pane) { pane in
                Label(pane.title, systemImage: pane.symbol).tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
            VStack(spacing: 0) {
                Banner()
                switch model.pane ?? .overview {
                case .overview: OverviewView()
                case .modules: ModulesView()
                case .tunnel: TunnelView(setup: model.tunnelSetup)
                case .connections: ConnectionsView()
                case .logs: LogsView()
                case .settings: SettingsView()
                }
            }
            .navigationTitle((model.pane ?? .overview).title)
        }
        .onChange(of: model.pane) { _, new in
            model.logsVisible = new == .logs
            if new == .logs { model.loadLogs() }
        }
    }
}

/// The latest success or error message, dismissable.
struct Banner: View {
    @EnvironmentObject var model: BridgeModel

    var body: some View {
        if let text = model.errorMessage ?? model.message {
            let isError = model.errorMessage != nil
            HStack {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? .orange : .green)
                Text(text).textSelection(.enabled)
                Spacer()
                Button {
                    model.errorMessage = nil
                    model.message = nil
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(isError ? Color.orange.opacity(0.12) : Color.green.opacity(0.10))
        }
    }
}

struct StatusDot: View {
    var color: Color
    var body: some View {
        Circle().fill(color).frame(width: 9, height: 9)
    }
}

extension ModuleHealth.State {
    var color: Color {
        switch self {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

extension ServiceSummary {
    var color: Color {
        switch self {
        case .running: return .green
        case .starting, .needsApproval: return .orange
        case .stopped: return .red
        case .notInstalled: return .gray
        }
    }
}

func relative(_ date: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: Date())
}

func masked(_ url: String?) -> String {
    guard let url, let range = url.range(of: "/mcp/") else { return url ?? "—" }
    let token = url[range.upperBound...]
    return url[..<range.upperBound] + token.prefix(6) + String(repeating: "•", count: 10)
}
