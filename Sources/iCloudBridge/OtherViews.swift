import BridgeCore
import SwiftUI

struct ConnectionsView: View {
    @EnvironmentObject var model: BridgeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 24) {
                stat("Requests", model.activity.totals.requests)
                stat("Tool calls", model.activity.totals.toolCalls)
                stat("Errors", model.activity.totals.errors)
                VStack(alignment: .leading) {
                    Text("Last request").font(.caption).foregroundStyle(.secondary)
                    Text(model.activity.totals.lastRequestAt.map(relative) ?? "—").font(.title3)
                }
                Spacer()
            }
            Text("Clients").font(.headline)
            Table(model.activity.clients) {
                TableColumn("Client") { Text($0.version.isEmpty ? $0.name : "\($0.name) \($0.version)") }
                TableColumn("From", value: \.remote)
                TableColumn("Requests") { Text("\($0.requests)") }.width(70)
                TableColumn("Last seen") { Text(relative($0.lastSeen)) }.width(110)
            }
            .frame(minHeight: 110, maxHeight: 160)
            Text("Recent requests").font(.headline)
            Table(model.activity.entries) {
                TableColumn("Time") { Text($0.time.formatted(date: .omitted, time: .standard)) }.width(80)
                TableColumn("Client", value: \.client)
                TableColumn("Request") { Text($0.tool ?? $0.method) }
                TableColumn("Result") { entry in
                    HStack(spacing: 6) {
                        StatusDot(color: entry.ok ? .green : .red)
                        Text(entry.ok ? "ok" : (entry.error ?? "error")).lineLimit(1).help(entry.error ?? "")
                    }
                }
                TableColumn("ms") { Text("\($0.durationMs)") }.width(50)
                TableColumn("From", value: \.remote)
            }
        }
        .padding(20)
        .overlay {
            if model.agent == nil {
                ContentUnavailableView("The service isn't running", systemImage: "icloud.slash")
                    .background(.background)
            }
        }
    }

    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text("\(value)").font(.title3.monospacedDigit())
        }
    }
}

struct LogsView: View {
    @EnvironmentObject var model: BridgeModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.logText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: model.logText) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            Divider()
            HStack {
                Text(Paths.logFile.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                Button("Show in Finder") { model.revealInFinder(Paths.logFile) }
                Button("Clear") { model.clearLogs() }
            }
            .padding(10)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: BridgeModel
    @State private var port = ""
    @State private var controlPort = ""
    @State private var publicURL = ""
    @State private var confirmRotate = false

    var body: some View {
        Form {
            Section("Tunnel") {
                TextField("Public URL", text: $publicURL, prompt: Text("https://mcp.example.com"))
                Text("The hostname your Cloudflare Tunnel serves. Used to build the connector URL and to check the tunnel.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Save") {
                        model.settings.publicURL = publicURL
                        model.saveSettings(restart: false)
                        Task { await model.refreshTunnel() }
                    }
                }
            }
            Section("Ports") {
                TextField("MCP port (the tunnel points here)", text: $port)
                TextField("Control port (this app only)", text: $controlPort)
                HStack {
                    Text("Changing ports restarts the service.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save and Restart") { savePorts() }.disabled(!portsValid)
                }
            }
            Section("Secret") {
                HStack {
                    Text("Rotating the token breaks the current connector URL until you update it in Claude.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Rotate Token…", role: .destructive) { confirmRotate = true }
                }
            }
            Section("Files") {
                LabeledContent("Settings and tokens") {
                    Button("Show in Finder") { model.revealInFinder(Paths.settingsFile) }
                }
                LabeledContent("Log") {
                    Button("Show in Finder") { model.revealInFinder(Paths.logFile) }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .confirmationDialog("Rotate the token?", isPresented: $confirmRotate) {
            Button("Rotate and Restart", role: .destructive) { model.rotateToken() }
        } message: {
            Text("Claude stops connecting until you paste the new connector URL.")
        }
    }

    private var portsValid: Bool {
        guard let p = UInt16(port), let c = UInt16(controlPort) else { return false }
        return p > 0 && c > 0 && p != c
    }

    private func load() {
        port = String(model.settings.port)
        controlPort = String(model.settings.controlPort)
        publicURL = model.settings.publicURL
    }

    private func savePorts() {
        guard let p = UInt16(port), let c = UInt16(controlPort) else { return }
        model.settings.port = p
        model.settings.controlPort = c
        model.saveSettings(restart: true)
    }
}
