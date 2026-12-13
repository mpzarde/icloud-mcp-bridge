import UniformTypeIdentifiers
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
    @State private var confirmRotate = false
    @State private var exportSheet = false
    @State private var importFile: URL?

    var body: some View {
        Form {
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
            Section("Move to Another Mac") {
                Text("Export the token, settings and tunnel credentials to one password-protected file, then import it on the other Mac. Claude keeps using the same connector URL.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Import…") { chooseImport() }
                    Button("Export for Another Mac…") { exportSheet = true }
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
        .sheet(isPresented: $exportSheet) { ExportSheet() }
        .sheet(item: $importFile) { ImportSheet(file: $0) }
        .confirmationDialog("Rotate the token?", isPresented: $confirmRotate) {
            Button("Rotate and Restart", role: .destructive) { model.rotateToken() }
        } message: {
            Text("Claude stops connecting until you paste the new connector URL.")
        }
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: MigrationBundle.fileExtension) ?? .data]
        panel.allowsOtherFileTypes = true
        panel.message = "Choose the file exported on the other Mac."
        if panel.runModal() == .OK { importFile = panel.url }
    }

    private var portsValid: Bool {
        guard let p = UInt16(port), let c = UInt16(controlPort) else { return false }
        return p > 0 && c > 0 && p != c
    }

    private func load() {
        port = String(model.settings.port)
        controlPort = String(model.settings.controlPort)
    }

    private func savePorts() {
        guard let p = UInt16(port), let c = UInt16(controlPort) else { return }
        model.settings.port = p
        model.settings.controlPort = c
        model.saveSettings(restart: true)
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

struct ExportSheet: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirm = ""
    @State private var includeCert = true
    @State private var stopTunnel = true

    private var hasTunnel: Bool { !model.settings.tunnel.id.isEmpty }
    private var valid: Bool { password.count >= MigrationBundle.minimumPasswordLength && password == confirm }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export for Another Mac").font(.title3.bold())
            Text("The file holds the connector's token\(hasTunnel ? " and the tunnel's credentials" : ""): anyone who opens it can use the bridge\(hasTunnel ? " or run your tunnel" : ""). It's encrypted with the password; move it with AirDrop or a USB drive and delete it afterwards.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                SecureField("Password", text: $password)
                SecureField("Repeat password", text: $confirm)
                if hasTunnel {
                    Toggle("Include the Cloudflare sign-in (lets the other Mac change the hostname)", isOn: $includeCert)
                        .disabled(!FileManager.default.fileExists(atPath: Cloudflared.certFile.path))
                    Toggle("Turn off the tunnel on this Mac after exporting", isOn: $stopTunnel)
                }
            }
            .formStyle(.grouped)
            if !password.isEmpty && password.count < MigrationBundle.minimumPasswordLength {
                Text("At least \(MigrationBundle.minimumPasswordLength) characters.").font(.caption).foregroundStyle(.orange)
            } else if !confirm.isEmpty && password != confirm {
                Text("The passwords don't match.").font(.caption).foregroundStyle(.orange)
            }
            if hasTunnel && stopTunnel {
                Text("Claude can't reach the bridge between turning it off here and importing on the other Mac. If both Macs run the tunnel at once, Cloudflare splits requests between them.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") { save() }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func save() {
        let panel = NSSavePanel()
        let mac = (Host.current().localizedName ?? "mac").replacingOccurrences(of: " ", with: "-")
        panel.nameFieldStringValue = "icloud-mcp-bridge-\(mac).\(MigrationBundle.fileExtension)"
        panel.allowedContentTypes = [UTType(filenameExtension: MigrationBundle.fileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.exportForAnotherMac(to: url, password: password, includeCert: hasTunnel && includeCert, stopTunnelHere: hasTunnel && stopTunnel)
        dismiss()
    }
}

struct ImportSheet: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) private var dismiss
    let file: URL
    @State private var password = ""
    @State private var bundle: MigrationBundle?
    @State private var error: String?
    @State private var opening = false
    @State private var runTunnel = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import from Another Mac").font(.title3.bold())
            if let bundle {
                summary(bundle)
            } else {
                Text(file.lastPathComponent).font(.callout).foregroundStyle(.secondary)
                SecureField("Password", text: $password).onSubmit(open)
                if let error { Text(error).font(.callout).foregroundStyle(.red) }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let bundle {
                    Button("Import and Restart") {
                        model.importFromAnotherMac(bundle, runTunnel: runTunnel)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Open") { open() }.keyboardShortcut(.defaultAction).disabled(password.isEmpty || opening)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder
    private func summary(_ bundle: MigrationBundle) -> some View {
        let tunnel = bundle.settings.tunnel
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("From", value: "\(bundle.fromMac), \(bundle.createdAt.formatted(date: .abbreviated, time: .shortened))")
            LabeledContent("Connector", value: bundle.connectorURL.map(masked) ?? "token only (no public URL)")
            LabeledContent("Tunnel", value: tunnel.id.isEmpty ? "none set up by the bridge" : "\(tunnel.name) → \(tunnel.hostname)")
            let enabled = bundle.settings.modules.filter { $0.value.enabled }.keys.sorted()
            if !enabled.isEmpty { LabeledContent("Services switched on", value: enabled.joined(separator: ", ")) }
        }
        .font(.callout)
        Text("This replaces this Mac's token and settings (the current ones are kept in a backup folder). macOS permissions for Calendar, Reminders, Photos and files must be granted again on this Mac.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !tunnel.id.isEmpty && bundle.tunnelCredentials != nil {
            Toggle("Run the tunnel on this Mac now", isOn: $runTunnel)
            Text("Make sure it's off on \(bundle.fromMac) first; if both run it, Cloudflare splits requests between them.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func open() {
        opening = true
        error = nil
        let password = password, file = file
        Task {
            // Key derivation takes a moment; keep it off the main thread.
            let result = await Task.detached { () -> Result<MigrationBundle, Error> in
                Result { try MigrationBundle.open(try Data(contentsOf: file), password: password) }
            }.value
            opening = false
            switch result {
            case .success(let opened): bundle = opened
            case .failure(let failure): error = (failure as? ToolError)?.description ?? failure.localizedDescription
            }
        }
    }
}
