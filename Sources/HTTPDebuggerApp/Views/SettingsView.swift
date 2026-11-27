import HTTPDebuggerCore
import SwiftUI

/// Settings (⌘,).
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var newHost = ""
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                Picker("Decrypt HTTPS for", selection: $model.decryptOnlyEnabled) {
                    Text("All hosts").tag(false)
                    Text("Only these hosts").tag(true)
                }
                .pickerStyle(.radioGroup)

                if model.decryptOnlyEnabled {
                    ForEach(model.decryptOnlyHosts, id: \.self) { pattern in
                        HStack {
                            Image(systemName: "lock.open").foregroundStyle(.secondary)
                            Text(pattern.text).font(.system(.body, design: .monospaced))
                            Spacer()
                            Button {
                                model.removeDecryptHost(pattern)
                            } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove")
                        }
                    }
                    HStack {
                        TextField("", text: $newHost, prompt: Text("api.myapp.com   *.myapp.com   localhost:8443"))
                            .font(.system(.body, design: .monospaced))
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let error {
                        Text(error).font(.callout).foregroundStyle(.red)
                    }
                }
            } header: {
                Text("HTTPS")
            } footer: {
                Text(footer)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 320)
    }

    private var footer: String {
        guard model.decryptOnlyEnabled else {
            return "HTTP Debugger decrypts and shows every HTTPS request, except Apple system services."
        }
        if model.decryptOnlyHosts.isEmpty {
            return "Add a host. Until you do, every host is decrypted."
        }
        return "Only these hosts are decrypted and shown. Other HTTPS traffic passes through untouched. Leave out the port to match any port; * matches any part of a name. Plain http:// requests are always shown. Applies to new connections."
    }

    private func add() {
        error = model.addDecryptHost(newHost)
        if error == nil { newHost = "" }
    }
}
