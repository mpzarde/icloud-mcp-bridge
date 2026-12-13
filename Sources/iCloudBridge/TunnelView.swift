import AppKit
import BridgeCore
import SwiftUI

/// A checklist for the Cloudflare Tunnel: each step shows what was detected,
/// what to do next, the command, and a button that runs it.
struct TunnelView: View {
    @EnvironmentObject var model: BridgeModel
    @ObservedObject var setup: TunnelSetup
    @State private var showAdvanced = false
    @State private var manualURL = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                installStep
                loginStep
                createStep
                hostnameStep
                runStep
                checkStep
                if !setup.output.isEmpty || setup.running != nil { console }
                advanced
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await setup.refresh() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Reach this Mac from Claude through a Cloudflare Tunnel.")
                    .font(.headline)
                Text("You need a free Cloudflare account and a domain on it. No API token is needed: signing in gives cloudflared a certificate. The bridge then runs cloudflared itself, pointed only at the MCP port.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await setup.refresh() }
            } label: {
                if setup.checking { ProgressView().controlSize(.small) } else { Label("Check Again", systemImage: "arrow.clockwise") }
            }
            .disabled(setup.checking)
        }
    }

    // MARK: - Steps

    private func state(done: Bool, ready: Bool) -> StepState {
        done ? .done : (ready ? .current : .pending)
    }

    private var installStep: some View {
        StepRow(number: 1, title: "Install cloudflared", state: state(done: setup.installed, ready: true),
                detail: setup.installed
                    ? "\(setup.version ?? "cloudflared") at \(setup.cloudflared?.path ?? "")"
                    : "cloudflared is Cloudflare's tunnel program.") {
            if !setup.installed {
                if setup.brew != nil {
                    CommandText("brew install cloudflared")
                    Button("Install with Homebrew") { setup.install() }
                        .disabled(setup.running != nil)
                } else {
                    Text("Homebrew isn't installed. Install it from brew.sh, or download cloudflared from Cloudflare, then click Check Again.")
                        .font(.callout)
                    HStack {
                        Link("Get Homebrew", destination: URL(string: "https://brew.sh")!)
                        Link("Download cloudflared", destination: URL(string: "https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/")!)
                    }
                }
            }
        }
    }

    private var loginStep: some View {
        StepRow(number: 2, title: "Sign in to Cloudflare", state: state(done: setup.loggedIn, ready: setup.installed),
                detail: setup.loggedIn
                    ? "Signed in (\(Cloudflared.certFile.path))."
                    : "Opens Cloudflare in your browser. Sign in, then choose the domain the bridge will use.") {
            if !setup.loggedIn {
                CommandText("cloudflared tunnel login")
                HStack {
                    Button("Sign In to Cloudflare…") { setup.login() }
                        .disabled(setup.running != nil)
                    if let url = setup.loginURL {
                        Link("Open the sign-in page again", destination: url)
                    }
                }
                Text("No domain on Cloudflare yet? Add one first (Cloudflare dashboard > Add a domain), then sign in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var createStep: some View {
        let tunnel = model.settings.tunnel
        return StepRow(number: 3, title: "Create the tunnel", state: state(done: setup.tunnelReady, ready: setup.installed && setup.loggedIn),
                       detail: setup.tunnelReady
                           ? "Tunnel \(tunnel.name) (\(tunnel.id))."
                           : "A named tunnel in your Cloudflare account. Its credentials are stored in ~/.cloudflared on this Mac.") {
            if !setup.tunnelReady {
                if let error = setup.listError {
                    Text("Couldn't list your tunnels: \(error)").font(.callout).foregroundStyle(.orange)
                }
                HStack {
                    TextField("Tunnel name", text: $setup.tunnelName).frame(maxWidth: 320)
                    if let existing = setup.existingNamed {
                        if existing.hasCredentials {
                            Button("Use This Tunnel") { setup.use(existing) }
                        }
                    } else {
                        Button("Create Tunnel") { setup.createTunnel() }
                            .disabled(setup.running != nil || setup.tunnelName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let existing = setup.existingNamed {
                    Text(existing.hasCredentials
                         ? "A tunnel with this name already exists and its credentials are on this Mac; you can use it."
                         : "A tunnel with this name exists in your account, but its credentials aren't on this Mac (it was probably created on another Mac). Choose another name.")
                        .font(.callout).foregroundStyle(existing.hasCredentials ? Color.secondary : Color.orange)
                } else {
                    CommandText("cloudflared tunnel create \(setup.tunnelName)")
                }
            }
        }
    }

    private var hostnameStep: some View {
        let tunnel = model.settings.tunnel
        return StepRow(number: 4, title: "Connect a hostname", state: state(done: setup.hostnameReady, ready: setup.tunnelReady),
                       detail: setup.hostnameReady
                           ? "https://\(tunnel.hostname) routes to the tunnel."
                           : "A name on your Cloudflare domain, e.g. mcp.yourdomain.com. Cloudflare adds the DNS record.") {
            HStack {
                TextField("mcp.yourdomain.com", text: $setup.hostname).frame(maxWidth: 320)
                Button(setup.hostnameReady ? "Change Hostname" : "Connect Hostname") { setup.routeHostname(overwrite: false) }
                    .disabled(setup.running != nil || !setup.hostnameValid || (setup.hostnameReady && setup.cleanHostname == tunnel.hostname))
            }
            if setup.hostnameValid && setup.looksTwoLevelsDeep {
                Label("If your Cloudflare domain is \(setup.cleanHostname.split(separator: ".").suffix(2).joined(separator: ".")), this name is two levels below it. Cloudflare's free certificate only covers one level (mcp.yourdomain.com), so HTTPS would fail.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let note = setup.oldRecordNote {
                Text(note).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if setup.hostnameValid && setup.cleanHostname != tunnel.hostname {
                CommandText("cloudflared tunnel route dns \(tunnel.name.isEmpty ? "<tunnel>" : tunnel.name) \(setup.cleanHostname)")
            }
            if setup.dnsConflict {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(setup.cleanHostname) already has a DNS record. Replacing it sends that name to this tunnel; anything it pointed to before stops working there.")
                        .font(.callout).foregroundStyle(.orange)
                    Button("Replace the Existing Record", role: .destructive) { setup.routeHostname(overwrite: true) }
                        .disabled(setup.running != nil)
                }
            }
        }
    }

    private var runStep: some View {
        let status = model.agent?.tunnel
        let on = model.settings.tunnel.enabled
        return StepRow(number: 5, title: "Run the tunnel", state: state(done: on && setup.connected, ready: setup.hostnameReady),
                       detail: "cloudflared runs inside the bridge service: it starts and stops with it, and restarts if it stops unexpectedly.") {
            Toggle("Run the tunnel with the service", isOn: Binding(get: { on }, set: { setup.setRunning($0) }))
                .toggleStyle(.switch)
                .disabled(!setup.hostnameReady || !model.isRunning)
            if !model.isRunning {
                Text("Start the service (Overview) first.").font(.callout).foregroundStyle(.secondary)
            } else if on, let status {
                HStack(spacing: 8) {
                    StatusDot(color: status.state == .connected ? .green : (status.state == .error ? .red : .orange))
                    switch status.state {
                    case .connected: Text("Connected to Cloudflare (\(status.connections) connections)")
                    case .starting: Text("Starting…")
                    case .error: Text(status.lastError ?? "cloudflared isn't running")
                    case .off: Text("Off")
                    }
                }
                .font(.callout)
                if status.restarts > 0 {
                    Text("Restarted \(status.restarts) time\(status.restarts == 1 ? "" : "s"); see Logs for cloudflared's messages.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !setup.otherCloudflared.isEmpty {
                Text("Another cloudflared is running on this Mac (not started by the bridge). If it serves the same tunnel it's harmless; otherwise you may not need it.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var checkStep: some View {
        let host = model.settings.tunnel.hostname
        return StepRow(number: 6, title: "Check from the internet", state: state(done: setup.reachable, ready: setup.connected),
                       detail: setup.reachable
                           ? "https://\(host) answers. Add the connector URL below to Claude."
                           : "Asks https://\(host.isEmpty ? "<hostname>" : host)/healthz through Cloudflare, the way Claude will reach the bridge.") {
            HStack {
                Button("Check Now") { Task { await model.refreshTunnel() } }
                Text(model.tunnel.detail).font(.callout).foregroundStyle(model.tunnel.publicReachable == false ? .orange : .secondary)
            }
            if model.tunnel.publicReachable == false {
                if let hint = model.tunnel.hint {
                    Label(hint, systemImage: "lightbulb")
                        .font(.callout)
                        .textSelection(.enabled)
                } else {
                    Text("New DNS names can take a few minutes to work. HTTP 403 usually means Cloudflare's Bot Fight Mode or a WAF rule is blocking it: add a skip rule for \(host).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if setup.reachable, let url = model.connectorURL {
                HStack {
                    Text(masked(url)).font(.system(.body, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Button("Copy Connector URL") { model.copy(url, what: "the connector URL") }
                }
            }
        }
    }

    // MARK: - Console and advanced

    private var console: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let running = setup.running {
                        ProgressView().controlSize(.small)
                        Text(running + "…").font(.callout)
                        Spacer()
                        Button("Cancel") { setup.cancel() }
                    } else {
                        Text("Output").font(.callout.bold())
                        Spacer()
                        Button("Clear") { setup.output = "" }
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(setup.output)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(height: 180)
                    .onChange(of: setup.output) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            .padding(6)
        }
    }

    private var advanced: some View {
        DisclosureGroup("I run cloudflared myself", isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 8) {
                Text("If you already run a tunnel to http://127.0.0.1:\(String(model.settings.port)), leave step 5 off and enter its public URL so the app can show the connector URL and check it. Never point a tunnel at the control port (\(String(model.settings.controlPort))).")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    TextField("https://mcp.yourdomain.com", text: $manualURL).frame(maxWidth: 360)
                    Button("Save") {
                        model.settings.publicURL = manualURL
                        model.saveSettings(restart: false)
                        Task { await model.refreshTunnel() }
                    }
                }
            }
            .padding(.top, 6)
        }
        .onAppear { manualURL = model.settings.publicURL }
    }
}

enum StepState { case done, current, pending }

struct StepRow<Content: View>: View {
    let number: Int
    let title: String
    let state: StepState
    let detail: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(badgeColor).frame(width: 26, height: 26)
                if state == .done {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                } else {
                    Text("\(number)").font(.caption.bold()).foregroundStyle(.white)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline).foregroundStyle(state == .pending ? .secondary : .primary)
                Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if state != .pending { content() }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(state == .current ? Color.accentColor.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var badgeColor: Color {
        switch state {
        case .done: return .green
        case .current: return .accentColor
        case .pending: return .gray.opacity(0.5)
        }
    }
}

/// A command shown the way you'd type it, with a copy button.
struct CommandText: View {
    let command: String
    init(_ command: String) { self.command = command }

    var body: some View {
        HStack(spacing: 6) {
            Text(command)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy the command")
        }
    }
}
