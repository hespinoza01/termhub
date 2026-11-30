import AppKit
import SwiftUI
import TermHubCore

/// Sección "Llavero": llaves del agente de Bitwarden, contraseñas guardadas en el
/// Keychain y llaves del agente propio de TermHub (también en el Keychain).
struct KeychainView: View {
    @EnvironmentObject private var store: SessionStore
    enum Tab: String, CaseIterable, Identifiable {
        case agent = "Agente Bitwarden"
        case passwords = "Contraseñas"
        case termhub = "Llaves de TermHub"
        var id: String { rawValue }
    }

    @AppStorage("keychainTab") private var tab = Tab.agent

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            switch tab {
            case .agent: AgentKeysPane()
            case .passwords: PasswordsPane()
            case .termhub: TermHubKeysPane(agent: store.agent)
            }
        }
    }
}

// MARK: - Llaves `.pub`

/// Una llave pública en `~/.ssh`: la privada al lado (si existe) o solo la pública de
/// una llave del agente (ssh firma con la del agente que coincida).
struct PublicKeyFile: Identifiable, Hashable {
    static let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    var id: String { url.path }
    let url: URL
    let type: String
    let blob: String
    let fingerprint: String
    let comment: String

    var name: String { url.deletingPathExtension().lastPathComponent }
    /// `~/.ssh/x.pub`, para `IdentityFile`.
    var displayPath: String { (url.path as NSString).abbreviatingWithTildeInPath }
    var hasPrivateKey: Bool { FileManager.default.fileExists(atPath: url.deletingPathExtension().path) }

    static func list(in directory: URL = PublicKeyFile.sshDirectory) -> [PublicKeyFile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "pub" }.compactMap(load).sorted { $0.name < $1.name }
    }

    static func load(_ url: URL) -> PublicKeyFile? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first else { return nil }
        let fields = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard fields.count >= 2, let data = Data(base64Encoded: fields[1]) else { return nil }
        return PublicKeyFile(url: url, type: fields[0], blob: fields[1],
                             fingerprint: KnownHostsFile.fingerprint(of: data),
                             comment: fields.count > 2 ? fields[2] : "")
    }
}

private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private struct KeyRow: View {
    let title: String
    let subtitle: String
    let detail: String?
    let icon: String
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Theme.accent).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(subtitle).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.secondaryText)
                    .textSelection(.enabled)
                if let detail { Text(detail).font(.caption).foregroundStyle(Theme.secondaryText) }
            }
            Spacer()
        }
        .padding(12)
        .background(hovering ? Theme.cardHover : Theme.card, in: RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
    }
}

// MARK: - Agente

private struct AgentKeysPane: View {
    @EnvironmentObject private var store: SessionStore
    @State private var state: AgentKeys.State?
    @State private var notice: String?
    /// Blob de la `.pub` de cada host con `IdentityFile`: se lee al cargar, no en cada render.
    @State private var pinnedBlobs: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Llaves públicas que ofrece el agente SSH de Bitwarden. TermHub no puede ver las privadas.")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.bordered).help("Volver a leer el agente")
            }
            .padding(.horizontal, 20)
            if let notice { Text(notice).font(.callout).foregroundStyle(Theme.accent).padding(.horizontal, 20).padding(.top, 6) }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case nil:
            ProgressView()
        case .unavailable:
            ContentUnavailableView("Agente no disponible", systemImage: "key.slash",
                                   description: Text("Abre Bitwarden y activa su agente SSH (Ajustes → Agente SSH)."))
        case .empty:
            ContentUnavailableView("Sin llaves", systemImage: "lock",
                                   description: Text("La bóveda está bloqueada o no tiene llaves SSH. Desbloquea Bitwarden y recarga."))
        case .failed(let message):
            ContentUnavailableView("No se pudo leer el agente", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        case .keys(let keys):
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(keys) { key in
                        KeyRow(title: key.comment.isEmpty ? key.type : key.comment,
                               subtitle: "\(key.type)  \(key.fingerprint)",
                               detail: usage(of: key), icon: "key.horizontal")
                            .contextMenu {
                                Button("Copiar llave pública") { copyToPasteboard(key.publicKeyLine) }
                                Button("Copiar huella") { copyToPasteboard(key.fingerprint) }
                                Button("Guardar .pub en ~/.ssh (para usarla en un host)") { export(key) }
                            }
                    }
                }
                .padding(20)
            }
        }
    }

    private func load() async {
        pinnedBlobs = Dictionary(uniqueKeysWithValues: store.managedHosts.compactMap { host in
            host.identityFile.flatMap { PublicKeyFile.load(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
                .map { (host.alias, $0.blob) }
        })
        state = await AgentKeys.list(socket: ManagedHost.bitwardenAgent)
    }

    /// Hosts de TermHub que firman con esta llave: los que fijan su `.pub` con
    /// `IdentityFile`, o, sin llave fija, todos los que usan el agente.
    private func usage(of key: AgentKey) -> String? {
        let pinned = store.managedHosts.filter { $0.useBitwardenAgent && pinnedBlobs[$0.alias] == key.publicKey }
        if !pinned.isEmpty { return "Fijada en: " + pinned.map(\.alias).joined(separator: ", ") }
        let any = store.managedHosts.filter { $0.useBitwardenAgent && $0.identityFile == nil }
        return any.isEmpty ? nil : "Disponible para: " + any.map(\.alias).joined(separator: ", ")
    }

    /// `IdentityFile` necesita un archivo: la pública basta para que ssh elija esta
    /// llave del agente.
    private func export(_ key: AgentKey) {
        let base = key.comment.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        // La huella corta distingue llaves con el mismo comentario.
        let short = String(key.fingerprint.dropFirst(7).prefix(8))
            .map { $0.isLetter || $0.isNumber ? $0 : "_" }
        let name = "bitwarden-" + (base.isEmpty ? "" : base + "-") + String(short)
        let url = PublicKeyFile.sshDirectory.appendingPathComponent(name + ".pub")
        guard !FileManager.default.fileExists(atPath: url.path) else {
            notice = "Ya existe \((url.path as NSString).abbreviatingWithTildeInPath)."
            return
        }
        do {
            try Data((key.publicKeyLine + "\n").utf8).write(to: url, options: .withoutOverwriting)
            notice = "Guardada en \((url.path as NSString).abbreviatingWithTildeInPath). Elígela en el editor del host."
        } catch {
            notice = error.localizedDescription
        }
    }
}

// MARK: - Contraseñas

private struct PasswordsPane: View {
    @EnvironmentObject private var store: SessionStore
    @State private var changing: ManagedHost?
    @State private var newPassword = ""
    @State private var removing: ManagedHost?
    @State private var error: String?
    /// Hosts con `password_auth` sin ítem en el Keychain; se calcula fuera de `body`.
    @State private var missing: Set<String> = []

    private var hosts: [ManagedHost] { store.managedHosts.filter(\.passwordAuth) }

    private func refreshMissing() {
        missing = Set(hosts.filter { !store.keychain.hasPassword(for: $0.alias) }.map(\.alias))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Se guardan en el Keychain de macOS (solo este Mac, con la sesión desbloqueada). "
                 + "TermHub las entrega a ssh al conectar; nunca van a la base de datos ni a archivos.")
                .font(.callout).foregroundStyle(Theme.secondaryText).padding(.horizontal, 20)
            if let error { Text(error).font(.callout).foregroundStyle(.red).padding(.horizontal, 20).padding(.top, 6) }
            if hosts.isEmpty {
                ContentUnavailableView("Sin contraseñas", systemImage: "key",
                                       description: Text("Elige «Contraseña» como autenticación en el editor de un host."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(hosts, id: \.alias) { host in
                            KeyRow(title: host.alias,
                                   subtitle: "\(host.user.map { "\($0)@" } ?? "")\(host.hostName)",
                                   detail: missing.contains(host.alias) ? "Falta la contraseña en el Keychain" : nil,
                                   icon: "person.badge.key")
                                .contextMenu {
                                    Button("Cambiar contraseña…") { newPassword = ""; changing = host }
                                    Button("Borrar contraseña…", role: .destructive) { removing = host }
                                }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .onAppear(perform: refreshMissing)
        .onChange(of: store.managedHosts) { _, _ in refreshMissing() }
        .alert("Contraseña de \(changing?.alias ?? "")",
               isPresented: Binding(get: { changing != nil }, set: { if !$0 { changing = nil } })) {
            SecureField("Contraseña", text: $newPassword)
            Button("Guardar") { save() }
            Button("Cancelar", role: .cancel) {}
        }
        .confirmationDialog("¿Borrar la contraseña de \(removing?.alias ?? "")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Borrar", role: .destructive) { if let removing { store.removePassword(for: removing.alias) } }
        } message: {
            Text("Se quita del Keychain y el host deja de usar contraseña guardada.")
        }
    }

    private func save() {
        guard let host = changing, !newPassword.isEmpty else { return }
        do {
            try store.keychain.save(newPassword, for: host.alias)
            error = nil
            refreshMissing()
        } catch {
            self.error = "No se pudo guardar en el Keychain: \(error)"
        }
        newPassword = ""
    }
}

// MARK: - Llaves en disco

// MARK: - Llaves de TermHub

private struct TermHubKeysPane: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var agent: AgentService
    @State private var generating = false
    @State private var busy = false
    @State private var message: String?
    @State private var deleting: StoredKey?
    @State private var passphrasePrompt: PassphrasePrompt?
    @State private var pasting = false
    @State private var pendingPaste: PastedKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let message {
                HStack(alignment: .top) {
                    Image(systemName: "info.circle").foregroundStyle(Theme.accent)
                    Text(message).frame(maxWidth: .infinity, alignment: .leading)
                    Button { self.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Cerrar")
                }
                .font(.callout)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.opacity(0.1)))
            }
            if let error = agent.lastError { Text(error).font(.callout).foregroundStyle(.red) }
            if agent.approvalsCount > 0 {
                HStack {
                    Image(systemName: "clock.badge.checkmark").foregroundStyle(Theme.accent)
                    Text(agent.approvalsCount == 1 ? "1 aprobación recordada: esa llave firma sin preguntar hasta que venza."
                         : "\(agent.approvalsCount) aprobaciones recordadas: esas llaves firman sin preguntar hasta que venzan.")
                    Spacer()
                    Button("Olvidar aprobaciones") { agent.forgetApprovals() }
                }
                .font(.callout)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.opacity(0.1)))
            }
            // Arriba de la lista: con muchas llaves, al final quedaba fuera de la vista.
            backup
            if agent.keys.isEmpty {
                ContentUnavailableView("Sin llaves", systemImage: "key",
                                       description: Text("Genera una, pega su texto o importa un archivo de llave de OpenSSH."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(agent.keys) { key in
                            KeyRow(title: key.name, subtitle: "\(key.type)  \(key.fingerprint)",
                                   detail: [key.comment, key.confirm ? "confirma cada uso" : "sin confirmación"]
                                       .filter { !$0.isEmpty }.joined(separator: " · "),
                                   icon: "key.fill")
                                .contextMenu { menu(for: key) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .onAppear { agent.reload() }
        .confirmationDialog("¿Borrar la llave «\(deleting?.name ?? "")»?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Borrar del Keychain", role: .destructive) {
                if let deleting { agent.delete(deleting) }
            }
        } message: {
            Text("Se borra la privada de este Mac. El respaldo cifrado, si lo hay, la conserva: así puedes recuperarla.")
        }
        .sheet(isPresented: $generating) {
            GenerateKeySheet(defaultName: agent.uniqueName("termhub"),
                             takenNames: Set(agent.keys.map { $0.name.lowercased() })) { request in
                generating = false
                if let request { generate(request) }
            }
        }
        .sheet(isPresented: $pasting, onDismiss: {
            // La hoja de passphrase solo puede abrirse cuando esta ya se cerró.
            guard let pasted = pendingPaste else { return }
            pendingPaste = nil
            importText(pasted.privateKey, name: pasted.name, title: "Passphrase de «\(pasted.name)»",
                       expectedPublic: pasted.publicKey)
        }) {
            PasteKeySheet(defaultName: agent.uniqueName("pegada"),
                          takenNames: Set(agent.keys.map { $0.name.lowercased() })) { pasted in
                pendingPaste = pasted
                pasting = false
            }
        }
        .sheet(item: $passphrasePrompt) { prompt in
            PassphraseSheet(prompt: prompt) { passphrase in
                passphrasePrompt = nil
                if let passphrase { prompt.action(passphrase) }
            }
        }
    }

    /// Estado del agente a la izquierda; las tres formas de agregar una llave a la derecha.
    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                switch agent.status {
                case .running:
                    Label("Agente activo", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .stopped:
                    Label("Agente detenido", systemImage: "pause.circle").foregroundStyle(Theme.secondaryText)
                case .failed(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text("Las privadas viven en el Keychain de este Mac y solo funcionan con TermHub abierto.")
                    .font(.caption).foregroundStyle(Theme.secondaryText)
            }
            .font(.callout)
            .help("Socket: \(ManagedHost.termHubAgent)")
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button { generating = true } label: { Label("Generar llave…", systemImage: "plus") }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
                .help("Crea una llave nueva directamente en el Keychain")
            Button { pasting = true } label: { Label("Pegar llave…", systemImage: "doc.on.clipboard") }
                .help("Escribe o pega el texto de una llave privada de OpenSSH")
            Button(action: importFile) { Label("Importar archivo…", systemImage: "square.and.arrow.down") }
                .help("Elige un archivo de llave privada, p. ej. ~/.ssh/id_ed25519")
        }
        .disabled(busy)
    }

    @ViewBuilder
    private func menu(for key: StoredKey) -> some View {
        Button("Copiar llave pública") { copyToPasteboard(key.publicKeyLine) }
        Button("Copiar huella") { copyToPasteboard(key.fingerprint) }
        Button(key.confirm ? "No pedir confirmación" : "Pedir confirmación en cada uso") {
            agent.setConfirm(key, !key.confirm)
        }
        Menu("Copiar al servidor (ssh-copy-id)") {
            ForEach(store.hosts, id: \.alias) { host in
                Button(host.alias) { copy(key, to: host.alias) }
            }
        }
        Button("Exportar archivo OpenSSH…") { export(key) }
        Divider()
        Button("Borrar…", role: .destructive) { deleting = key }
    }

    // MARK: Acciones

    private func generate(_ request: GenerateKeySheet.Request) {
        let (name, comment, kind) = (request.name, request.comment, request.kind)
        busy = true
        Task {
            defer { busy = false }
            do {
                let key = try await Task.detached { try SSHKey.generate(kind, comment: comment) }.value
                try agent.add(key, name: name)
                message = "Llave «\(name)» creada. Cópiala al servidor desde su menú."
            } catch AgentService.NameError.taken {
                message = "Ya hay una llave llamada «\(name)»: elige otro nombre."
            } catch {
                message = "No se pudo crear la llave: \(error)"
            }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.directoryURL = PublicKeyFile.sshDirectory
        panel.showsHiddenFiles = true
        panel.message = "Elige una llave privada de OpenSSH (p. ej. ~/.ssh/id_ed25519)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else {
            message = "No parece un archivo de llave."
            return
        }
        let base = url.lastPathComponent.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        let name = AgentService.isValidName(base) ? base : "importada"
        importText(text, name: name, title: "Passphrase de \(url.lastPathComponent)", expectedPublic: nil)
    }

    /// Llave de un archivo o pegada a mano; pide la passphrase si viene cifrada.
    private func importText(_ text: String, name: String, title: String, expectedPublic: PublicKeyLine?) {
        do {
            if try OpenSSHKeyFile.isEncrypted(text) {
                passphrasePrompt = PassphrasePrompt(title: title, confirm: false) {
                    finishImport(text, passphrase: $0, name: name, expectedPublic: expectedPublic)
                }
            } else {
                finishImport(text, passphrase: nil, name: name, expectedPublic: expectedPublic)
            }
        } catch {
            message = describe(error)
        }
    }

    private func finishImport(_ text: String, passphrase: String?, name: String, expectedPublic: PublicKeyLine?) {
        busy = true
        Task {
            defer { busy = false }
            do {
                // bcrypt_pbkdf tarda: fuera del hilo principal.
                var key = try await Task.detached { try OpenSSHKeyFile.parse(text, passphrase: passphrase) }.value
                if let expectedPublic {
                    guard expectedPublic.blob == key.publicBlob else {
                        message = "La llave pública no corresponde a la privada: no se guardó nada."
                        return
                    }
                    if key.comment.isEmpty, AgentService.isValidComment(expectedPublic.comment) {
                        key.comment = expectedPublic.comment
                    }
                }
                guard !agent.keys.contains(where: { $0.publicBlob == key.publicBlob }) else {
                    message = "Esa llave ya está en TermHub."
                    return
                }
                let name = agent.uniqueName(name)
                try agent.add(key, name: name)
                message = "Llave «\(name)» importada. Si el original no te hace falta, puedes borrar el archivo."
            } catch {
                message = describe(error)
            }
        }
    }

    private func export(_ stored: StoredKey) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = stored.name
        panel.message = "El archivo queda cifrado con la passphrase que elijas."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        passphrasePrompt = PassphrasePrompt(title: "Passphrase para el archivo exportado", confirm: true) { passphrase in
            let store = agent.store
            busy = true
            Task {
                defer { busy = false }
                do {
                    let text = try await Task.detached {
                        try OpenSSHKeyFile.serialize(store.privateKey(stored.id), passphrase: passphrase)
                    }.value
                    try writePrivateFile(Data(text.utf8), to: url)
                    message = "Exportada a \((url.path as NSString).abbreviatingWithTildeInPath)."
                } catch {
                    message = "No se pudo exportar: \(error)"
                }
            }
        }
    }

    private func copy(_ stored: StoredKey, to alias: String) {
        do {
            store.copyPublicKey(try agent.writePublicKey(stored), to: alias, force: true)
        } catch {
            message = "No se pudo escribir la llave pública: \(error)"
        }
    }

    private func describe(_ error: any Error) -> String {
        switch error {
        case OpenSSHKeyFile.Failure.wrongPassphrase: "Passphrase incorrecta."
        case OpenSSHKeyFile.Failure.notOpenSSH: "No es una llave privada de OpenSSH (-----BEGIN OPENSSH PRIVATE KEY-----)."
        case OpenSSHKeyFile.Failure.unsupportedCipher(let cipher): "Cifrado no soportado: \(cipher)."
        case SSHKey.Failure.weakKey: "Llave RSA de menos de 2048 bits: genera una nueva."
        case SSHKey.Failure.unsupportedType(let type): "Tipo de llave no soportado: \(type)."
        default: "No se pudo leer la llave: \(error)"
        }
    }

    // MARK: Respaldo

    private var backup: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let folder = agent.backupFolder {
                    Text("Carpeta: \((folder.path as NSString).abbreviatingWithTildeInPath)")
                        .font(.callout).textSelection(.enabled)
                    Text(agent.lastBackup.map { "Último respaldo: \($0)" } ?? "Aún sin respaldo en esta sesión.")
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                } else {
                    Text("Sin respaldo. Elige una carpeta de OneDrive, Google Drive o iCloud Drive: se guarda un "
                         + "archivo cifrado (\(KeyVault.fileName)) cada vez que cambian tus llaves.")
                        .font(.callout).foregroundStyle(Theme.secondaryText)
                }
                HStack {
                    if agent.backupFolder == nil {
                        Button("Activar respaldo…", action: chooseFolder)
                            .buttonStyle(.borderedProminent).tint(Theme.accent)
                            .help("Elige una carpeta de OneDrive, Google Drive o iCloud Drive")
                    } else {
                        Button("Cambiar carpeta…", action: chooseFolder)
                    }
                    if agent.backupFolder != nil {
                        Button("Respaldar ahora") { agent.scheduleBackup() }
                        Button("Desactivar") { agent.disableBackup() }
                    }
                    Spacer()
                    Button("Restaurar…", action: restore)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Label("Respaldo cifrado", systemImage: "externaldrive.badge.icloud")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
        panel.message = "Carpeta sincronizada donde guardar \(KeyVault.fileName)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let configure: (String?) -> Void = { passphrase in
            do {
                try agent.configureBackup(folder: folder, passphrase: passphrase)
                message = "Respaldo configurado. Guarda la passphrase en Bitwarden: sin ella el respaldo no sirve."
            } catch {
                message = "No se pudo guardar la passphrase: \(error)"
            }
        }
        if agent.hasBackupPassphrase {
            configure(nil)
        } else {
            passphrasePrompt = PassphrasePrompt(title: "Passphrase del respaldo", confirm: true, offerGenerator: true) {
                configure($0)
            }
        }
    }

    private static func describeRestore(_ error: any Error) -> String {
        switch error {
        case KeyVault.Failure.wrongPassphrase: "Passphrase incorrecta."
        case KeyVault.Failure.notAVault: "Ese archivo no es un respaldo de TermHub (\(KeyVault.fileName))."
        case KeyVault.Failure.unreadable(let reason):
            "No se pudo leer el archivo: \(reason). Si está en la nube, ábrelo en Finder para que se descargue y reintenta."
        case KeyVault.Failure.tooLarge: "El archivo es demasiado grande para ser un respaldo de TermHub."
        case KeyVault.Failure.unsupported: "El respaldo es de una versión de TermHub más nueva."
        case KeyVault.Failure.corrupted: "El respaldo está dañado o fue modificado: no se restauró nada."
        case let failure as AgentKeyStore.Failure: "No se pudo guardar en el Keychain: \(failure)."
        default: "No se pudo restaurar: \(error)"
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.allowsOtherFileTypes = true
        panel.directoryURL = agent.backupFolder
        panel.message = "Elige \(KeyVault.fileName)."
        guard panel.runModal() == .OK, let file = panel.url else { return }
        passphrasePrompt = PassphrasePrompt(title: "Passphrase del respaldo", confirm: false) { passphrase in
            busy = true
            Task {
                defer { busy = false }
                do {
                    let added = try await agent.restore(from: file, passphrase: passphrase)
                    message = added == 0 ? "Todas las llaves del respaldo ya estaban." : "Restauradas \(added) llave(s)."
                } catch {
                    message = Self.describeRestore(error)
                }
            }
        }
    }
}

/// Archivo de llave: nace 0600 (temporal con `O_EXCL` en la misma carpeta y `rename`),
/// sin un momento en que otro usuario pueda leerlo.
private func writePrivateFile(_ data: Data, to url: URL) throws {
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
    close(fd)
    guard written == data.count, rename(temporary.path, url.path) == 0 else {
        unlink(temporary.path)
        throw CocoaError(.fileWriteUnknown)
    }
}

// MARK: - Generar llave

private struct GenerateKeySheet: View {
    struct Request {
        let name: String
        let comment: String
        let kind: SSHKey.Kind
    }

    let takenNames: Set<String>
    let done: (Request?) -> Void
    @State private var name: String
    @State private var comment = NSUserName() + "@" + (Host.current().localizedName ?? "mac")
    @State private var kind = SSHKey.Kind.ed25519
    @State private var error: String?

    init(defaultName: String, takenNames: Set<String>, done: @escaping (Request?) -> Void) {
        self.takenNames = takenNames
        self.done = done
        _name = State(initialValue: defaultName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Generar llave").font(.headline).padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Nombre", text: $name, prompt: Text("produccion"))
                } footer: {
                    Text("Cómo se llama en TermHub. La pública se guarda como ~/.ssh/termhub-\(name.isEmpty ? "<nombre>" : name).pub.")
                }
                Section {
                    TextField("Comentario", text: $comment, prompt: Text("usuario@equipo"))
                } footer: {
                    Text("Va al final de la llave pública y es lo que verás en el authorized_keys del servidor.")
                }
                Section {
                    Picker("Tipo", selection: $kind) {
                        Text("ed25519").tag(SSHKey.Kind.ed25519)
                        Text("ECDSA P-256").tag(SSHKey.Kind.ecdsaP256)
                        Text("RSA 3072").tag(SSHKey.Kind.rsa)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(kindHelp)
                }
            }
            .formStyle(.grouped)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancelar") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Generar", action: submit).keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 480)
    }

    private var kindHelp: String {
        switch kind {
        case .ed25519: "Recomendada: corta, rápida y aceptada por cualquier servidor moderno."
        case .ecdsaP256: "Para servidores o políticas que exigen curvas NIST."
        case .rsa: "Solo para servidores viejos que no aceptan ed25519."
        }
    }

    private func submit() {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard AgentService.isValidName(name) else {
            error = "Nombre inválido: letras, números, punto, guion y guion bajo; sin empezar con punto o guion."
            return
        }
        guard !takenNames.contains(name.lowercased()) else {
            error = "Ya hay una llave llamada «\(name)»: elige otro nombre."
            return
        }
        guard AgentService.isValidComment(comment) else {
            error = "El comentario no puede tener caracteres de control."
            return
        }
        done(Request(name: name, comment: comment, kind: kind))
    }
}

// MARK: - Pegar llave

/// Línea `tipo base64 [comentario]` de una llave pública.
struct PublicKeyLine {
    let blob: Data
    let comment: String

    init?(_ text: String) {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 2, let blob = Data(base64Encoded: fields[1]) else { return nil }
        self.blob = blob
        comment = fields.count > 2 ? fields[2] : ""
    }
}

struct PastedKey {
    let name: String
    let privateKey: String
    let publicKey: PublicKeyLine?
}

/// Hoja para escribir o pegar el texto de una llave privada de OpenSSH, con la
/// pública opcional para comprobar que corresponden. También acepta soltar el archivo.
private struct PasteKeySheet: View {
    let takenNames: Set<String>
    let done: (PastedKey?) -> Void
    @State private var name: String
    @State private var privateKey = ""
    @State private var publicKey = ""
    @State private var error: String?
    /// El mismo tope que al importar un archivo.
    private static let maxSize = 64 * 1024

    init(defaultName: String, takenNames: Set<String>, done: @escaping (PastedKey?) -> Void) {
        self.takenNames = takenNames
        self.done = done
        _name = State(initialValue: defaultName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pegar llave").font(.headline)
            TextField("Nombre", text: $name).textFieldStyle(.roundedBorder)
            Text("Llave privada").font(.callout)
            editor($privateKey, placeholder: "-----BEGIN OPENSSH PRIVATE KEY-----", height: 160)
                .dropDestination(for: URL.self) { urls, _ in load(urls.first) }
            Text("Llave pública (opcional, para comprobar que corresponde)").font(.callout)
            editor($publicKey, placeholder: "ssh-ed25519 AAAA… usuario@equipo", height: 54)
            Text("También puedes soltar el archivo de la llave privada sobre el recuadro. Si está cifrada, "
                 + "se pide la passphrase al guardar.")
                .font(.caption).foregroundStyle(Theme.secondaryText)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancelar") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Guardar", action: save).keyboardShortcut(.defaultAction)
                    .disabled(privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func editor(_ text: Binding<String>, placeholder: String, height: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(.caption, design: .monospaced))
            .autocorrectionDisabled()
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.tertiary).padding(9).allowsHitTesting(false)
                }
            }
    }

    private func load(_ url: URL?) -> Bool {
        guard let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxSize,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            error = "No parece un archivo de llave."
            return false
        }
        privateKey = text
        error = nil
        return true
    }

    private func save() {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard AgentService.isValidName(name) else {
            error = "Nombre inválido: letras, números, punto, guion y guion bajo; sin empezar con punto o guion."
            return
        }
        // Antes de cerrar la hoja, para no perder el texto pegado.
        guard !takenNames.contains(name.lowercased()) else {
            error = "Ya hay una llave llamada «\(name)»: elige otro nombre."
            return
        }
        guard privateKey.utf8.count <= Self.maxSize else {
            error = "El texto es demasiado grande para ser una llave."
            return
        }
        var expected: PublicKeyLine?
        if !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let line = PublicKeyLine(publicKey) else {
                error = "La llave pública no tiene el formato «tipo AAAA… comentario»."
                return
            }
            expected = line
        }
        done(PastedKey(name: name, privateKey: privateKey, publicKey: expected))
    }
}

// MARK: - Passphrase

struct PassphrasePrompt: Identifiable {
    let id = UUID()
    let title: String
    /// Pide escribirla dos veces (al crear algo nuevo).
    let confirm: Bool
    var offerGenerator = false
    let action: (String) -> Void
}

private struct PassphraseSheet: View {
    let prompt: PassphrasePrompt
    let done: (String?) -> Void
    @State private var passphrase = ""
    @State private var repeated = ""
    @State private var generated = false
    @State private var error: String?

    private var valid: Bool {
        !passphrase.isEmpty && (!prompt.confirm || generated || passphrase == repeated)
            && (!prompt.confirm || passphrase.count >= 12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prompt.title).font(.headline)
            if generated {
                // Visible para copiarla a Bitwarden antes de continuar.
                Text(passphrase).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("Cópiala a Bitwarden ahora: TermHub no la volverá a mostrar.")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                SecureField("Passphrase", text: $passphrase)
                if prompt.confirm {
                    SecureField("Repetir passphrase", text: $repeated)
                    Text("Mínimo 12 caracteres. Si la pierdes, el archivo no se puede abrir.")
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                if prompt.offerGenerator && !generated {
                    Button("Generar con Bitwarden", action: generate)
                }
                Spacer()
                Button("Cancelar") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Aceptar") { done(passphrase) }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
    }

    /// `bw generate` no necesita sesión de Bitwarden.
    private func generate() {
        Task {
            let text = await Task.detached { () -> String? in
                let process = Process()
                // Shell de login: `bw` suele vivir en un PATH de nvm/Homebrew que la app no hereda.
                // El comando es fijo, sin datos del usuario.
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", "exec bw generate -p --words 6 --separator - -c --includeNumber"]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return nil }
                // Un `bw` colgado no deja la hoja esperando para siempre.
                DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if process.isRunning { process.terminate() } }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                // La shell de login puede imprimir avisos antes: solo cuenta la última línea.
                return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            }.value
            guard let text, text.count >= 12,
                  text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                error = "No se pudo usar bw generate (¿está instalado el CLI de Bitwarden?)."
                return
            }
            passphrase = text
            generated = true
        }
    }
}
