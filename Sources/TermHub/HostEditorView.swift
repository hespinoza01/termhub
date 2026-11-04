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

/// Cómo se autentica el host; se traduce a `IdentityAgent`/`IdentityFile`/contraseña.
enum HostAuthentication: String, CaseIterable, Identifiable {
    case bitwarden = "Agente de Bitwarden"
    case termhub = "Agente de TermHub"
    case keyFile = "Llave específica"
    case password = "Contraseña"
    case sshDefault = "Lo que decida ssh"
    var id: String { rawValue }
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
    @State private var authentication = HostAuthentication.bitwarden
    @State private var identityFile = ""
    /// Con una `.pub` de una llave de Bitwarden, la firma la hace el agente.
    @State private var signWithBitwarden = true
    @State private var identitiesOnly = true
    @State private var password = ""
    @State private var publicKeys: [PublicKeyFile] = []
    /// Llave del agente de TermHub fijada al host; `nil` = ssh prueba todas las del agente.
    @State private var termHubKey: UUID?
    /// `.pub` fijada que ya no corresponde a ninguna llave del agente: se conserva salvo
    /// que el usuario elija otra, para no pasar en silencio a ofrecer todas.
    @State private var unresolvedPin: String?
    @State private var hasStoredPassword = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold))
            Form {
                TextField("Alias", text: $alias, prompt: Text("pcsnu-core"))
                TextField("Host / IP", text: $hostName, prompt: Text("100.92.118.7"))
                TextField("Usuario", text: $user, prompt: Text("root"))
                TextField("Puerto", text: $port, prompt: Text("22"))
                Picker("Autenticación", selection: $authentication) {
                    ForEach(HostAuthentication.allCases) { Text($0.rawValue).tag($0) }
                }
                authenticationFields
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
        .frame(width: 480)
        .onAppear(perform: load)
    }

    @ViewBuilder
    private var authenticationFields: some View {
        switch authentication {
        case .bitwarden:
            Text("ssh ofrece las llaves del agente de Bitwarden.").font(.caption).foregroundStyle(Theme.secondaryText)
        case .termhub:
            Picker("Llave", selection: $termHubKey) {
                Text(unresolvedPin.map { "Mantener \($0)" } ?? "Cualquiera del agente").tag(UUID?.none)
                ForEach(store.agent.keys) { key in
                    Text("\(key.name)  \(key.type)").tag(UUID?.some(key.id))
                }
            }
            Text("Firma TermHub con llaves de su Keychain; solo funciona con la app abierta.")
                .font(.caption).foregroundStyle(Theme.secondaryText)
        case .keyFile:
            HStack {
                TextField("Llave", text: $identityFile, prompt: Text("~/.ssh/id_ed25519"))
                Menu("Elegir") {
                    ForEach(publicKeys) { key in
                        Button("\(key.displayPath)  \(key.comment)") {
                            // Con privada al lado se usa la privada; si no, la pública elige la llave del agente.
                            identityFile = key.hasPrivateKey ? key.url.deletingPathExtension().path : key.url.path
                            identityFile = (identityFile as NSString).abbreviatingWithTildeInPath
                            signWithBitwarden = !key.hasPrivateKey
                        }
                    }
                }
                .fixedSize()
                .disabled(publicKeys.isEmpty)
            }
            Toggle("Firmar con el agente de Bitwarden", isOn: $signWithBitwarden)
            Toggle("Ofrecer solo esta llave (IdentitiesOnly)", isOn: $identitiesOnly)
        case .password:
            SecureField("Contraseña", text: $password,
                        prompt: Text(hasStoredPassword ? "Guardada (escribe para cambiarla)" : ""))
            Text("Se guarda en el Keychain de macOS, no en la base de datos.")
                .font(.caption).foregroundStyle(Theme.secondaryText)
        case .sshDefault:
            Text("Sin agente ni llave fija: lo que digan ~/.ssh/config y SSH_AUTH_SOCK.")
                .font(.caption).foregroundStyle(Theme.secondaryText)
        }
    }

    private var title: String {
        switch mode {
        case .new: "Nuevo host"
        case .edit: "Editar host"
        case .importing: "Importar a TermHub"
        }
    }

    private var note: String {
        let base = "Se guarda en la base de datos local de TermHub (las contraseñas van al Keychain) y se copia "
            + "a ~/.ssh/termhub.conf para que ssh también funcione fuera de la app."
        if mode.importedAlias != nil {
            return base + " Tu bloque original en ~/.ssh/config no se modifica: los valores de aquí tienen "
                + "prioridad, y las opciones que TermHub no maneja (IdentityFile, ProxyJump…) se siguen tomando de él."
        }
        return base
    }

    private func load() {
        publicKeys = PublicKeyFile.list()
        switch mode {
        case .new:
            break
        case .edit(let original):
            alias = original.alias
            hostName = original.hostName
            user = original.user ?? ""
            port = original.port.map(String.init) ?? ""
            hasStoredPassword = original.passwordAuth && store.keychain.hasPassword(for: original.alias)
            identityFile = original.identityFile ?? ""
            signWithBitwarden = original.useBitwardenAgent
            identitiesOnly = original.identityFile == nil || original.identitiesOnly
            if original.useTermHubAgent, let path = original.identityFile,
               let pub = PublicKeyFile.load(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) {
                termHubKey = store.agent.keys.first { $0.publicBlob.base64EncodedString() == pub.blob }?.id
            }
            if original.useTermHubAgent, termHubKey == nil { unresolvedPin = original.identityFile }
            authentication = if original.passwordAuth { .password }
                else if original.useTermHubAgent { .termhub }
                else if original.identityFile != nil { .keyFile }
                else if original.useBitwardenAgent { .bitwarden }
                else { .sshDefault }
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
        let trimmedKey = identityFile.trimmingCharacters(in: .whitespaces)
        if authentication == .keyFile, trimmedKey.isEmpty {
            error = "Elige o escribe la ruta de la llave."
            return
        }
        // La `.pub` en ~/.ssh hace que ssh pida al agente exactamente esa llave.
        var pinnedKey = authentication == .termhub && termHubKey == nil ? unresolvedPin : nil
        if authentication == .termhub, let id = termHubKey, let key = store.agent.keys.first(where: { $0.id == id }) {
            do {
                pinnedKey = (try store.agent.writePublicKey(key).path as NSString).abbreviatingWithTildeInPath
            } catch {
                self.error = "No se pudo escribir la llave pública: \(error.localizedDescription)"
                return
            }
        }
        let host = ManagedHost(
            alias: alias.trimmingCharacters(in: .whitespaces),
            hostName: hostName.trimmingCharacters(in: .whitespaces),
            user: trimmedUser.isEmpty ? nil : trimmedUser,
            port: Int(trimmedPort),
            useBitwardenAgent: authentication == .bitwarden || authentication == .keyFile && signWithBitwarden,
            identityFile: authentication == .keyFile ? trimmedKey : pinnedKey,
            identitiesOnly: authentication == .keyFile && identitiesOnly || pinnedKey != nil,
            passwordAuth: authentication == .password,
            useTermHubAgent: authentication == .termhub
        )
        if let message = store.saveHost(host, replacing: mode.original?.alias, importing: mode.importedAlias,
                                        password: authentication == .password ? password : nil) {
            error = message
        } else {
            dismiss()
        }
    }
}
