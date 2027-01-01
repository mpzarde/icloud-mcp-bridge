import AppKit
import BridgeCore
import SwiftUI

struct ModulesView: View {
    @EnvironmentObject var model: BridgeModel

    var body: some View {
        if let agent = model.agent {
            List {
                Section {
                    ForEach(agent.modules) { module in
                        ModuleRow(module: module).padding(.vertical, 6)
                    }
                } footer: {
                    Text("Turning a service off removes its tools from Claude right away; turning off changes leaves only the tools that read (and export, which has its own switch). Claude may need to reconnect to see the new list.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else {
            ContentUnavailableView("The service isn't running", systemImage: "icloud.slash",
                                   description: Text("Start it in Overview to manage its services."))
        }
    }
}

struct ModuleRow: View {
    @EnvironmentObject var model: BridgeModel
    let module: ModuleStatus
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: module.symbolName)
                    .font(.title2)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(module.displayName).font(.headline)
                    Text(module.summary).font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        StatusDot(color: module.health.state.color)
                        Text(module.health.summary).font(.callout)
                    }
                    if module.enabled && module.health.blocking {
                        Label("Withheld from Claude until this is fixed", systemImage: "nosign")
                            .font(.callout.bold())
                            .foregroundStyle(.red)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Toggle("On", isOn: Binding(
                        get: { model.moduleSettings(module).enabled || module.isCore },
                        set: { model.setModule(module, enabled: $0) }
                    ))
                    .disabled(module.isCore)
                    .help(module.isCore ? "Always on" : "Expose this service to Claude")
                    if !module.writeTools.isEmpty {
                        Toggle("Allow changes", isOn: Binding(
                            get: { model.moduleSettings(module).allowWrites },
                            set: { model.setModule(module, allowWrites: $0) }
                        ))
                        .disabled(!module.enabled)
                        .help("When off, only tools that read are available")
                    }
                    if module.exportTools?.isEmpty == false {
                        Toggle("Allow export", isOn: Binding(
                            get: { model.moduleSettings(module).allowExport },
                            set: { model.setModule(module, allowExport: $0) }
                        ))
                        .disabled(!module.enabled)
                        .help("Lets Claude save copies of photos and videos to the Photos Export folder in iCloud Drive. Works with changes off, and never replaces a file.")
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            HStack {
                if module.health.canRequestAccess {
                    Button {
                        model.authorize(module)
                    } label: {
                        if model.authorizing.contains(module.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Request Access")
                        }
                    }
                }
                if module.health.state != .ok {
                    if let label = module.health.fixLabel, module.health.fixURL != nil {
                        Button(label) { model.openFixSettings(module) }
                    } else if module.privacySettingsURL != nil {
                        Button("Open Privacy Settings…") { model.openPrivacySettings(module) }
                    }
                }
                Spacer()
                Button(expanded ? "Hide Details" : "Details") { withAnimation { expanded.toggle() } }
                    .buttonStyle(.link)
            }
            .padding(.leading, 44)

            if module.id == "drive" {
                DriveReadLimitRow().padding(.leading, 44)
            }
            if module.id == "mail" {
                MailAccountView(module: module).padding(.leading, 44)
            }

            // Mail shows its sign-in result in its own pane.
            if expanded || (module.enabled && module.health.blocking && module.id != "mail") {
                VStack(alignment: .leading, spacing: 4) {
                    if let permission = module.health.permission {
                        Text("Permission: \(permission)")
                    }
                    ForEach(module.health.details, id: \.self) { Text($0) }
                    Text("Tools: " + module.tools.map { module.writeTools.contains($0) ? "\($0) ✎" : module.exportTools?.contains($0) == true ? "\($0) (export)" : $0 }.joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .textSelection(.enabled)
                .padding(.leading, 44)
            }
        }
    }
}

/// The largest file drive_read returns. Saved when the field is submitted or loses focus.
struct DriveReadLimitRow: View {
    @EnvironmentObject var model: BridgeModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text("Largest file Claude can read:")
            TextField("MB", text: $text)
                .frame(width: 60)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit(save)
                .onChange(of: focused) { _, isFocused in if !isFocused { save() } }
            Text("MB")
        }
        .font(.callout)
        .help("Files are sent to Claude whole, inside the tool response (base64 adds about a third). If Claude can't take a file this big, it gets an error instead.")
        .onAppear { text = String(model.settings.driveReadLimitMB) }
    }

    private func save() {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), value > 0 else {
            text = String(model.settings.driveReadLimitMB)
            return
        }
        model.setDriveReadLimit(megabytes: value)
        text = String(model.settings.driveReadLimitMB)
    }
}

/// The iCloud Mail account: address, app-specific password, and the result
/// of the last sign-in right under the button.
struct MailAccountView: View {
    @EnvironmentObject var model: BridgeModel
    let module: ModuleStatus
    @State private var mail = MailSettings()
    @State private var password = ""
    @State private var showHelp = false

    private var hasPassword: Bool { module.health.summary != "No password for \(model.settings.mail.address)" && model.settings.mail.isConfigured }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Address:")
                    TextField("name@icloud.com", text: $mail.address).frame(maxWidth: 260)
                }
                GridRow {
                    Text("Name:")
                    TextField("Shown as the sender (optional)", text: $mail.name).frame(maxWidth: 260)
                }
                GridRow {
                    Text("Password:")
                    SecureField(hasPassword ? "Saved (type to replace)" : "App-specific password", text: $password)
                        .frame(maxWidth: 260)
                }
                GridRow {
                    Text("Sign in as:")
                    TextField("Only if different from the address", text: $mail.username).frame(maxWidth: 260)
                        .help("Leave empty unless sign-in fails with a custom-domain address; then enter your Apple Account or @icloud.com address.")
                }
            }
            ExpandLink(title: "How to get an app-specific password", isExpanded: $showHelp)
            if showHelp {
                VStack(alignment: .leading, spacing: 4) {
                    Text("iCloud Mail needs an app-specific password; your Apple Account password won't work.")
                    Text("1. Open your Apple Account (button below) and sign in.")
                    Text("2. Go to Sign-In and Security > App-Specific Passwords.")
                    Text("3. Click +, name it \u{201C}iCloud MCP Bridge\u{201D}, and copy the password it shows (xxxx-xxxx-xxxx-xxxx).")
                    Text("4. Paste it above and click Save & Test. It's stored in this Mac's keychain.")
                    Text("Revoking it there cuts off the bridge's mail access at once.")
                        .foregroundStyle(.secondary)
                    Button("Open Apple Account…") {
                        NSWorkspace.shared.open(URL(string: MailSettings.appSpecificPasswordURL)!)
                    }
                    .padding(.top, 2)
                }
                .padding(.top, 4)
            }
            HStack(spacing: 8) {
                Button("Save & Test") {
                    model.saveMail(mail, password: password.trimmingCharacters(in: .whitespacesAndNewlines))
                    password = ""
                }
                .disabled(mail.address.trimmingCharacters(in: .whitespaces).isEmpty)
                if model.authorizing.contains("mail") {
                    ProgressView().controlSize(.small)
                    Text("Signing in…").foregroundStyle(.secondary)
                } else if mail != model.settings.mail {
                    Text("Unsaved changes").foregroundStyle(.orange)
                } else if model.settings.mail.isConfigured {
                    StatusDot(color: module.health.state.color)
                    Text(module.health.summary)
                }
            }
            // The sign-in result and any fix, here rather than under Details.
            if !model.authorizing.contains("mail"), mail == model.settings.mail, model.settings.mail.isConfigured,
               let detail = module.health.details.first {
                Text(detail)
                    .foregroundStyle(module.health.state == .ok ? Color.secondary : Color.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Claude sends mail only after you approve the exact message in the conversation.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .font(.callout)
        .textFieldStyle(.roundedBorder)
        .onAppear { mail = model.settings.mail }
    }
}

/// A disclosure row that looks and works like a link (DisclosureGroup labels
/// don't respond to clicks inside a List row).
struct ExpandLink: View {
    let title: String
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation { isExpanded.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title)
            }
        }
        .buttonStyle(.link)
    }
}
