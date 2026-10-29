import SwiftUI
import TermHubCore

/// Formulario de un host de `~/.ssh/termhub.conf`. `original` nil = host nuevo.
struct HostEditorView: View {
    @EnvironmentObject private var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    let original: ManagedHost?

    @State private var alias = ""
    @State private var hostName = ""
    @State private var user = ""
    @State private var port = ""
    @State private var useBitwardenAgent = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? "Nuevo host" : "Editar host").font(.title3.weight(.semibold))
            Form {
                TextField("Alias", text: $alias, prompt: Text("pcsnu-core"))
                TextField("Host / IP", text: $hostName, prompt: Text("100.92.118.7"))
                TextField("Usuario", text: $user, prompt: Text("root"))
                TextField("Puerto", text: $port, prompt: Text("22"))
                Toggle("Usar agente SSH de Bitwarden", isOn: $useBitwardenAgent)
            }
            .formStyle(.grouped)
            Text("Se guarda en ~/.ssh/termhub.conf, incluido desde ~/.ssh/config.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Guardar", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(alias.isEmpty || hostName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear(perform: load)
    }

    private func load() {
        guard let original else { return }
        alias = original.alias
        hostName = original.hostName
        user = original.user ?? ""
        port = original.port.map(String.init) ?? ""
        useBitwardenAgent = original.useBitwardenAgent
    }

    private func save() {
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        guard trimmedPort.isEmpty || Int(trimmedPort) != nil else {
            error = "Puerto inválido (1-65535)."
            return
        }
        let trimmedUser = user.trimmingCharacters(in: .whitespaces)
        let host = ManagedHost(
            alias: alias.trimmingCharacters(in: .whitespaces),
            hostName: hostName.trimmingCharacters(in: .whitespaces),
            user: trimmedUser.isEmpty ? nil : trimmedUser,
            port: Int(trimmedPort),
            useBitwardenAgent: useBitwardenAgent
        )
        if let message = store.saveHost(host, replacing: original?.alias) {
            error = message
        } else {
            dismiss()
        }
    }
}
