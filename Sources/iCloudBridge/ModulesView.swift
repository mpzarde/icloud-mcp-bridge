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
                    Text("Turning a service off removes its tools from Claude right away; turning off changes leaves only the tools that read. Claude may need to reconnect to see the new list.")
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

            if expanded || (module.enabled && module.health.blocking) {
                VStack(alignment: .leading, spacing: 4) {
                    if let permission = module.health.permission {
                        Text("Permission: \(permission)")
                    }
                    ForEach(module.health.details, id: \.self) { Text($0) }
                    Text("Tools: " + module.tools.map { module.writeTools.contains($0) ? "\($0) ✎" : $0 }.joined(separator: ", "))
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
