import AppKit
import SwiftUI
import TermHubCore

/// Sección "Llavero": llaves del agente de Bitwarden, contraseñas guardadas en el
/// Keychain y llaves en disco (`~/.ssh/*.pub`).
struct KeychainView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case agent = "Agente Bitwarden"
        case passwords = "Contraseñas"
        case disk = "Llaves en disco"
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
            case .disk: DiskKeysPane()
            }
        }
    }
}

// MARK: - Llaves `.pub`

/// Una llave pública en `~/.ssh`: la privada al lado (si existe) o solo la pública de
/// una llave del agente (ssh firma con la del agente que coincida).
struct PublicKeyFile: Identifiable, Hashable {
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

    static func list(in directory: URL = KeyGenerator.defaultDirectory) -> [PublicKeyFile] {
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
        let url = KeyGenerator.defaultDirectory.appendingPathComponent(name + ".pub")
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

private struct DiskKeysPane: View {
    @EnvironmentObject private var store: SessionStore
    @State private var keys: [PublicKeyFile] = []
    @State private var name = "id_ed25519_termhub"
    @State private var comment = ""
    @State private var withPassphrase = true
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Lo recomendado es crear las llaves en Bitwarden: una llave en disco es un secreto en este Mac.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
            generator
            if let message { Text(message).font(.callout).foregroundStyle(Theme.secondaryText) }
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(keys) { key in
                        KeyRow(title: key.displayPath, subtitle: "\(key.type)  \(key.fingerprint)",
                               detail: [key.comment, key.hasPrivateKey ? nil : "solo pública (llave de agente)"]
                                   .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                               icon: key.hasPrivateKey ? "key.fill" : "key")
                            .contextMenu { menu(for: key) }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .onAppear(perform: reload)
    }

    private var generator: some View {
        HStack(spacing: 8) {
            TextField("Nombre", text: $name).frame(width: 180)
            TextField("Comentario (usuario@equipo)", text: $comment).frame(width: 200)
            Toggle("Con passphrase", isOn: $withPassphrase)
            Button("Generar ed25519", action: generate).buttonStyle(.borderedProminent).tint(Theme.accent)
        }
        .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder
    private func menu(for key: PublicKeyFile) -> some View {
        Button("Copiar llave pública") {
            copyToPasteboard([key.type, key.blob, key.comment].filter { !$0.isEmpty }.joined(separator: " "))
        }
        Button("Copiar huella") { copyToPasteboard(key.fingerprint) }
        Menu("Copiar al servidor (ssh-copy-id)") {
            ForEach(store.hosts, id: \.alias) { host in
                Button(host.alias) { store.copyPublicKey(key.url, to: host.alias) }
            }
        }
    }

    private func reload() { keys = PublicKeyFile.list() }

    private func generate() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        do {
            if withPassphrase {
                // ssh-keygen pide la passphrase en la terminal: nunca pasa por la app.
                store.runInNewTab(title: "ssh-keygen \(trimmed)",
                                  command: try KeyGenerator.interactiveCommand(name: trimmed, comment: comment))
                message = "Escribe la passphrase en la pestaña nueva; luego vuelve y recarga esta lista."
            } else {
                Task {
                    do {
                        let pub = try await KeyGenerator.generate(name: trimmed, comment: comment)
                        message = "Creada \((pub.path as NSString).abbreviatingWithTildeInPath)."
                        reload()
                    } catch {
                        message = describe(error)
                    }
                }
            }
        } catch {
            message = describe(error)
        }
    }

    private func describe(_ error: any Error) -> String {
        switch error as? KeyGenerator.Failure {
        case .invalidName: "Nombre inválido: letras, números, punto, guion y guion bajo; sin empezar con punto o guion."
        case .invalidComment: "El comentario no puede tener caracteres de control."
        case .exists(let path): "Ya existe \((path as NSString).abbreviatingWithTildeInPath): TermHub no la sobrescribe."
        case .failed(let message): message
        case nil: error.localizedDescription
        }
    }
}
