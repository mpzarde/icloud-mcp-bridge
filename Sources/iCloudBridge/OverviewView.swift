import BridgeCore
import SwiftUI

struct OverviewView: View {
    @EnvironmentObject var model: BridgeModel
    @State private var showToken = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.legacyInstalled { legacyNotice }
                serviceBox
                endpointBox
                servicesBox
                tunnelBox
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var legacyNotice: some View {
        GroupBox {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading) {
                    Text("The old master-mcp service is still installed.").bold()
                    Text("It uses the same port. Its token has been carried over, so the connector URL keeps working.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Remove Old Service") { model.removeLegacy() }
            }
            .padding(4)
        }
    }

    private var serviceBox: some View {
        GroupBox("Service") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    StatusDot(color: model.summary.color)
                    Text(model.summary.label).font(.title3.bold())
                    if let agent = model.agent {
                        Text("v\(agent.version) · pid \(agent.pid) · up since \(relative(agent.startedAt))")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                }
                Text(detailLine).foregroundStyle(.secondary).font(.callout)
                HStack {
                    if model.isInstalled {
                        if model.isRunning {
                            Button("Stop") { model.stop() }
                            Button("Restart") { model.restart() }
                        } else {
                            Button("Start") { model.start() }.keyboardShortcut(.defaultAction)
                        }
                        Spacer()
                        if model.serviceStatus == .requiresApproval {
                            Button("Open Login Items…") { model.service.openLoginItems() }
                        }
                        Button("Remove Service", role: .destructive) { model.remove() }
                    } else {
                        Button("Install Service") { model.install() }.keyboardShortcut(.defaultAction)
                        Spacer()
                    }
                }
                .disabled(model.busy)
            }
            .padding(6)
        }
    }

    private var detailLine: String {
        switch model.summary {
        case .notInstalled:
            return "Install registers the agent with macOS. It then runs in the background, starts at login, and keeps running when this window is closed."
        case .needsApproval:
            return "Allow iCloud MCP Bridge in System Settings > General > Login Items."
        case .running:
            return "Listening on \(model.settings.host):\(model.settings.port). Quitting this app doesn't stop the service."
        case .starting:
            return "launchd started the agent (pid \(model.job.pid ?? 0)); waiting for it to answer."
        case .stopped:
            var line = "Stopped. It starts again at next login, or with Start."
            if let exit = model.job.lastExit, exit != "0", exit != "(never exited)" { line += " Last exit: \(exit)." }
            return line
        }
    }

    private var endpointBox: some View {
        GroupBox("Connector") {
            VStack(alignment: .leading, spacing: 8) {
                urlRow("Claude connector URL", model.connectorURL,
                       placeholder: "Set up the tunnel in the Tunnel pane")
                urlRow("Local endpoint", model.localEndpoint, placeholder: "Created on install")
                Text("The URL contains the secret: treat it like a password. Add it in Claude as a custom connector, with OAuth left empty.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private func urlRow(_ title: String, _ url: String?, placeholder: String) -> some View {
        HStack {
            Text(title).frame(width: 160, alignment: .leading)
            Text(url.map { showToken ? $0 : masked($0) } ?? placeholder)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(url == nil ? .secondary : .primary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if url != nil {
                Button { showToken.toggle() } label: { Image(systemName: showToken ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless)
                    .help(showToken ? "Hide the secret" : "Show the secret")
                Button("Copy") { model.copy(url, what: title.lowercased()) }
            }
        }
    }

    private var servicesBox: some View {
        GroupBox("Services") {
            VStack(alignment: .leading, spacing: 8) {
                if let agent = model.agent {
                    ForEach(agent.modules) { module in
                        HStack(spacing: 10) {
                            Image(systemName: module.symbolName).frame(width: 20)
                            Text(module.displayName).frame(width: 110, alignment: .leading)
                            if module.enabled {
                                StatusDot(color: module.health.state.color)
                                Text(module.health.summary + (module.health.blocking ? " · withheld from Claude" : ""))
                                    .foregroundStyle(module.health.blocking ? .red : .secondary)
                            } else {
                                StatusDot(color: .gray)
                                Text("Off").foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                } else {
                    Text("Start the service to see what it can reach.").foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var tunnelBox: some View {
        GroupBox("Tunnel") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    let status = model.agent?.tunnel
                    StatusDot(color: tunnelColor(status))
                    Text(tunnelLine(status))
                    Spacer()
                    Button(model.settings.tunnel.hostname.isEmpty ? "Set Up Tunnel…" : "Tunnel Settings…") { model.pane = .tunnel }
                }
                if model.settings.publicBase != nil {
                    HStack(spacing: 8) {
                        StatusDot(color: model.tunnel.publicReachable.map { $0 ? .green : .red } ?? .gray)
                        Text(model.tunnel.detail).foregroundStyle(.secondary)
                        Spacer()
                        Button("Check Now") { Task { await model.refreshTunnel() } }
                    }
                }
            }
            .padding(6)
        }
    }

    private func tunnelColor(_ status: TunnelStatusInfo?) -> Color {
        switch status?.state {
        case .connected: return .green
        case .starting: return .orange
        case .error: return .red
        default: return .gray
        }
    }

    private func tunnelLine(_ status: TunnelStatusInfo?) -> String {
        guard model.isRunning else { return "The service isn't running." }
        switch status?.state {
        case .connected: return "Connected to Cloudflare as \(status?.hostname ?? "") (\(status?.connections ?? 0) connections)"
        case .starting: return "cloudflared is starting…"
        case .error: return status?.lastError ?? "cloudflared isn't running"
        default:
            if model.settings.tunnel.hostname.isEmpty {
                return model.settings.publicBase == nil ? "Not set up yet." : "Using a tunnel you run yourself."
            }
            return "Set up for \(model.settings.tunnel.hostname), but turned off."
        }
    }
}
