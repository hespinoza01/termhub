import SwiftUI
import TermHubCore

/// Qué abre el formulario de host.
enum HostEditorMode {
    case new
    case edit(ManagedHost)
    /// Copia a la BD un host de `~/.ssh/config`, que queda sin tocar.
    case importing(SSHHost)

    var original: ManagedHost? {
        if case .edit(let host) = self { host } else { nil }
    }

    var importedAlias: String? {
        if case .importing(let host) = self { host.alias } else { nil }
    }
}

/// Formulario de un host de la BD de TermHub (exportado a `~/.ssh/termhub.conf`).
struct HostEditorView: View {
    @EnvironmentObject private var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    let mode: HostEditorMode

    @State private var alias = ""
    @State private var hostName = ""
    @State private var user = ""
    @State private var port = ""
    @State private var useBitwardenAgent = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold))
            Form {
                TextField("Alias", text: $alias, prompt: Text("pcsnu-core"))
                TextField("Host / IP", text: $hostName, prompt: Text("100.92.118.7"))
                TextField("Usuario", text: $user, prompt: Text("root"))
                TextField("Puerto", text: $port, prompt: Text("22"))
                Toggle("Usar agente SSH de Bitwarden", isOn: $useBitwardenAgent)
            }
            .formStyle(.grouped)
            Text(note)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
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

    private var title: String {
        switch mode {
        case .new: "Nuevo host"
        case .edit: "Editar host"
        case .importing: "Importar a TermHub"
        }
    }

    private var note: String {
        let base = "Se guarda en la base de datos local de TermHub (sin contraseñas ni llaves) y se copia "
            + "a ~/.ssh/termhub.conf para que ssh también funcione fuera de la app."
        if mode.importedAlias != nil {
            return base + " Tu bloque original en ~/.ssh/config no se modifica: los valores de aquí tienen "
                + "prioridad, y las opciones que TermHub no maneja (IdentityFile, ProxyJump…) se siguen tomando de él."
        }
        return base
    }

    private func load() {
        switch mode {
        case .new:
            break
        case .edit(let original):
            alias = original.alias
            hostName = original.hostName
            user = original.user ?? ""
            port = original.port.map(String.init) ?? ""
            useBitwardenAgent = original.useBitwardenAgent
        case .importing(let host):
            alias = host.alias
            hostName = host.hostName ?? host.alias
            user = host.user ?? ""
            port = host.port.map(String.init) ?? ""
        }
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
        if let message = store.saveHost(host, replacing: mode.original?.alias, importing: mode.importedAlias) {
            error = message
        } else {
            dismiss()
        }
    }
}
