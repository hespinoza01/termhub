import AppKit
import Foundation
import GhosttyTerminal
import TermHubCore

/// Una pestaña de terminal: `ssh` a un destino, o el shell local cuando `command` es nil.
@MainActor
final class TerminalSession: Identifiable {
    let id = UUID()
    let title: String
    let terminal: TerminalViewState

    init(title: String, command: String?, controller: TerminalController) {
        self.title = title
        terminal = TerminalViewState(controller: controller)
        terminal.configuration = TerminalSurfaceOptions(
            backend: .exec,
            // Sin comando, Ghostty lanza el shell por defecto del usuario.
            workingDirectory: command == nil ? FileManager.default.homeDirectoryForCurrentUser.path : nil,
            command: command,
            // Si ssh falla, la pestaña queda abierta mostrando el error.
            waitAfterCommand: true
        )
    }
}

private extension TerminalConfiguration {
    /// Ghostty trae atajos de pestañas propios que se comen la tecla antes que el
    /// menú de TermHub cuando la terminal tiene foco. Se desactivan para que
    /// lleguen al menú (Cmd+T, Cmd+W, Cmd+1…9, Cmd+Shift+[ ], Ctrl+Tab).
    func unbindingAppShortcuts() -> TerminalConfiguration {
        var keys = ["super+t", "super+w", "super+alt+w", "super+shift+[", "super+shift+]",
                    "ctrl+tab", "ctrl+shift+tab"]
        keys += (1...9).flatMap { ["super+\($0)", "super+digit_\($0)"] }
        return keys.reduce(self) { $0.custom("keybind", "\($1)=unbind") }
    }
}

enum AppTab: Hashable {
    case hosts
    case session(UUID)
}

enum HomeSection: String, CaseIterable, Identifiable {
    case hosts = "Hosts"
    case keychain = "Llavero"
    case portForwarding = "Port Forwarding"
    case sftp = "SFTP"
    case s3 = "S3 / R2 / Spaces"
    case knownHosts = "Known Hosts"
    case logs = "Logs"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .hosts: "server.rack"
        case .keychain: "key.horizontal"
        case .portForwarding: "arrow.left.arrow.right"
        case .sftp: "folder"
        case .s3: "externaldrive.connected.to.line.below"
        case .knownHosts: "checkmark.shield"
        case .logs: "clock.arrow.circlepath"
        }
    }
}

@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    /// Hosts de la BD (exportados a `~/.ssh/termhub.conf`): los únicos que la app puede editar o borrar.
    @Published private(set) var managedHosts: [ManagedHost] = []
    @Published private(set) var library = Library()
    @Published private(set) var sessions: [TerminalSession] = []
    @Published var selectedTab: AppTab = .hosts
    @Published var section: HomeSection = .hosts
    @Published var groupFilter: UUID?
    @Published var search = ""
    @Published var selectedHost: String?
    /// Se incrementa para pedir foco en la barra de búsqueda (Cmd+T / botón +).
    @Published private(set) var searchFocusRequest = 0
    @Published var lastError: String?

    /// Una sola instancia de libghostty para todas las pestañas.
    private let controller = TerminalController(
        theme: .warp,
        terminalConfiguration: TerminalConfiguration.default
            .fontFamily("CaskaydiaCove Nerd Font")
            .fontSize(14)
            .windowPaddingX(8)
            .windowPaddingY(6)
            // Los servidores remotos no tienen el terminfo `xterm-ghostty`; sin esto
            // zsh/readline redibujan mal la línea y el texto aparece duplicado.
            .custom("term", "xterm-256color")
            .unbindingAppShortcuts()
    )

    private let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    private var managedFile: ManagedHostsFile { ManagedHostsFile(sshDirectory: sshDirectory) }

    /// Sockets de ControlMaster por sesión. Ruta corta y sin espacios: va en el
    /// comando de la PTY y los sockets Unix tienen un límite de ~104 bytes.
    private let socketDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/TermHub/s")

    private let libraryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TermHub/library.json")
    private let databaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TermHub/termhub.sqlite")

    /// Fuente de verdad de hosts, grupos y metadatos. `nil` si no abrió o la
    /// migración falló: en ese caso no se escribe nada, para no perder datos.
    private let database: TermHubDatabase?
    private static let databaseUnavailable = "La base de datos de TermHub no está disponible; no se guardan cambios."

    /// `managedHosts` refleja la BD. Si la última lectura falló, no se exporta:
    /// una lista vacía o vieja vaciaría termhub.conf.
    private var isSnapshotCurrent = false
    private var reloadGeneration = 0

    init() {
        var message: String?
        do {
            let opened = try TermHubDatabase.open(at: databaseURL)
            let outcome = try LegacyImport.run(database: opened, libraryURL: libraryURL, sshDirectory: sshDirectory)
            var notes: [String] = []
            if let moved = outcome.quarantinedLibrary {
                notes.append("library.json estaba dañado; se apartó como \(moved.lastPathComponent) y se empezó sin grupos.")
            } else if let renameError = outcome.renameError {
                notes.append("Datos migrados, pero no se pudo renombrar library.json: \(renameError)")
            }
            if !outcome.skippedHosts.isEmpty {
                notes.append("Hosts inválidos o repetidos no migrados (siguen en termhub.conf.premigration): "
                    + outcome.skippedHosts.joined(separator: ", ") + ".")
            }
            message = notes.isEmpty ? nil : notes.joined(separator: " ")
            database = opened
        } catch {
            database = nil
            message = "No se pudo abrir o migrar la base de datos de TermHub: \(error.localizedDescription). No se guardarán cambios."
        }
        lastError = message
        refreshFromDatabase()
        // Autorreparación: regenera termhub.conf, pero sin tocar ~/.ssh si nunca se usó.
        if isSnapshotCurrent, !managedHosts.isEmpty || FileManager.default.fileExists(atPath: managedFile.fileURL.path) {
            exportManagedHosts()
        }
        reloadHosts()
    }

    // MARK: - Hosts

    /// Lista visible: hosts de la BD más los de `~/.ssh/config` que no están en ella.
    func reloadHosts() {
        let sshDirectory = sshDirectory
        reloadGeneration += 1
        let generation = reloadGeneration
        Task {
            let parsed = await Task.detached {
                SSHConfigParser.load(from: sshDirectory.appendingPathComponent("config"), sshDirectory: sshDirectory)
            }.value
            // Una recarga vieja que termina tarde no pisa a una más nueva.
            guard generation == reloadGeneration else { return }
            let own = Set(managedHosts.map(\.alias))
            let ownHosts = managedHosts.map { SSHHost(alias: $0.alias, hostName: $0.hostName, user: $0.user, port: $0.port) }
            hosts = (ownHosts + parsed.filter { !own.contains($0.alias) }).filter(\.isSafeAlias)
        }
    }

    /// Hosts visibles según grupo y búsqueda.
    var visibleHosts: [SSHHost] {
        hosts.filter { host in
            (groupFilter == nil || library.metadata(for: host.alias).groupID == groupFilter)
                && (search.isEmpty
                    || host.alias.localizedCaseInsensitiveContains(search)
                    || (host.hostName ?? "").localizedCaseInsensitiveContains(search))
        }
    }

    func hostCount(in group: HostGroup) -> Int {
        library.hostCount(in: group, among: hosts.map(\.alias))
    }

    func managedHost(_ alias: String) -> ManagedHost? {
        managedHosts.first { $0.alias == alias }
    }

    /// Crea o reemplaza (`originalAlias`) un host de la BD. Con `importedAlias`, ese host
    /// de `~/.ssh/config` puede repetirse: termhub.conf lo tapa. Devuelve el error a mostrar.
    func saveHost(_ host: ManagedHost, replacing originalAlias: String?, importing importedAlias: String? = nil) -> String? {
        do { try host.validate() } catch {
            return switch error as? ManagedHost.Invalid {
            case .alias: "Alias inválido: solo letras, números, punto, guion y guion bajo."
            case .hostName: "Host inválido: usa un nombre o IP sin espacios."
            case .user: "Usuario inválido."
            case .port: "Puerto inválido (1-65535)."
            case nil: error.localizedDescription
            }
        }
        var external = externalAliases()
        if let importedAlias { external.remove(importedAlias) }
        if let message = writeDatabase({
            try $0.upsertHost(host, replacing: originalAlias, externalAliases: external)
        }) { return message }
        exportManagedHosts()
        reloadHosts()
        return nil
    }

    func deleteHost(_ alias: String) {
        let keepMetadata = externalAliases().contains(alias)
        if let message = writeDatabase({ try $0.deleteHost(alias, keepMetadata: keepMetadata) }) {
            lastError = message
            return
        }
        if selectedHost == alias { selectedHost = nil }
        exportManagedHosts()
        reloadHosts()
    }

    /// Alias de `~/.ssh/config` leídos ahora, no de `hosts`, que se recarga en segundo plano
    /// y puede ir atrasado. Sin termhub.conf: incluye los que la BD tapa con el mismo alias.
    private func externalAliases() -> Set<String> {
        let parsed = SSHConfigParser.load(from: sshDirectory.appendingPathComponent("config"),
                                          sshDirectory: sshDirectory, skipping: [managedFile.fileURL])
        return Set(parsed.map(\.alias))
    }

    // MARK: - Biblioteca

    func createGroup(named name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var created: HostGroup?
        if let message = writeDatabase({ created = try $0.createGroup(named: trimmed) }) {
            lastError = message
        }
        return created?.id
    }

    func deleteGroup(_ id: UUID) {
        if groupFilter == id { groupFilter = nil }
        if let message = writeDatabase({ try $0.deleteGroup(id) }) { lastError = message }
    }

    func assign(_ alias: String, to groupID: UUID?) {
        var metadata = library.metadata(for: alias)
        metadata.groupID = groupID
        if let message = writeDatabase({ try $0.setMetadata(metadata, for: alias) }) { lastError = message }
    }

    func setOS(_ os: HostOS?, for alias: String) {
        var metadata = library.metadata(for: alias)
        metadata.os = os
        if let message = writeDatabase({ try $0.setMetadata(metadata, for: alias) }) { lastError = message }
    }

    /// Ejecuta una escritura y recarga el estado desde la BD. Devuelve el error a mostrar.
    private func writeDatabase(_ change: (TermHubDatabase) throws -> Void) -> String? {
        guard let database else { return Self.databaseUnavailable }
        do {
            try change(database)
        } catch TermHubDatabase.Failure.duplicateAlias(let alias) {
            return "Ya existe un host \(alias)."
        } catch TermHubDatabase.Failure.unknownGroup {
            refreshFromDatabase()
            return "Ese grupo ya no existe."
        } catch {
            return "No se pudo guardar en la base de datos: \(error.localizedDescription)"
        }
        refreshFromDatabase()
        return nil
    }

    private func refreshFromDatabase() {
        guard let database else { return }
        do {
            (library, managedHosts) = try database.snapshot()
            isSnapshotCurrent = true
        } catch {
            isSnapshotCurrent = false
            lastError = "No se pudo leer la base de datos de TermHub (\(error.localizedDescription)); "
                + "~/.ssh/termhub.conf no se actualizará hasta que se pueda leer."
        }
    }

    /// `termhub.conf` es una exportación de la BD para que `ssh <alias>` funcione fuera de la app.
    private func exportManagedHosts() {
        guard isSnapshotCurrent else { return }
        let (valid, invalid) = ManagedHostsFile.exportable(managedHosts)
        do {
            try managedFile.save(valid)
        } catch {
            appendError("Se guardó en TermHub, pero no se pudo actualizar ~/.ssh/termhub.conf "
                + "(\(error.localizedDescription)); ssh no verá el cambio hasta el próximo guardado.")
            return
        }
        if !invalid.isEmpty {
            appendError("Hosts con datos inválidos no exportados a ~/.ssh/termhub.conf: \(invalid.joined(separator: ", ")).")
        }
    }

    /// Suma un aviso sin tapar uno pendiente (p. ej. el de la migración al arrancar).
    private func appendError(_ message: String) {
        lastError = lastError.map { "\($0) \(message)" } ?? message
    }

    // MARK: - Sesiones

    func open(_ host: SSHHost) {
        // Solo hace falta el canal lateral si todavía no sabemos el SO.
        let needsOS = library.metadata(for: host.alias).os == nil
        let controlPath = needsOS ? newControlPath() : nil
        guard let command = host.sshCommand(controlPath: controlPath) else { return }
        start(title: host.alias, command: command)
        if let controlPath { detectOS(of: host.alias, through: controlPath) }
    }

    private func newControlPath() -> String? {
        do {
            try FileManager.default.createDirectory(
                at: socketDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // createDirectory no cambia permisos de un directorio que ya existía.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: socketDirectory.path)
        } catch {
            return nil
        }
        return socketDirectory.appendingPathComponent(String(UUID().uuidString.prefix(8))).path
    }

    private func detectOS(of alias: String, through controlPath: String) {
        Task {
            guard let os = await OSProbe.detect(alias: alias, controlPath: controlPath),
                  library.metadata(for: alias).os == nil else { return }
            setOS(os, for: alias)
        }
    }

    /// Botón Conectar / Enter en la barra: alias exacto o `usuario@host[:puerto]`.
    func quickConnect() {
        switch QuickConnectResolution.resolve(search, aliases: hosts.map(\.alias)) {
        case let .alias(alias):
            if let host = hosts.first(where: { $0.alias == alias }) { open(host) }
        case let .target(target):
            start(title: target.destination, command: target.sshCommand)
        case nil:
            lastError = "Destino inválido. Usa un alias o usuario@host[:puerto]."
            return
        }
        search = ""
    }

    private func start(title: String, command: String?) {
        let session = TerminalSession(title: title, command: command, controller: controller)
        // Ghostty pide cerrar la superficie (tecla tras "Process exited"): quitar la pestaña.
        let id = session.id
        session.terminal.onClose = { [weak self] _ in
            MainActor.assumeIsolated { self?.close(id) }
        }
        sessions.append(session)
        selectedTab = .session(session.id)
    }

    func close(_ id: UUID) {
        let ids = sessions.map(\.id)
        let current: UUID? = if case let .session(selected) = selectedTab { selected } else { nil }
        let next = selectionAfterClosing(id, in: ids, selected: current)
        sessions.removeAll { $0.id == id }
        if current == id { selectedTab = next.map(AppTab.session) ?? .hosts }
    }

    /// Cmd+W: cierra la sesión activa. La pestaña Hosts es fija: ahí no hace nada,
    /// para que un Cmd+W de más no cierre la app con sesiones abiertas.
    func closeCurrent() {
        if case let .session(id) = selectedTab {
            close(id)
        } else {
            NSSound.beep()
        }
    }

    /// Pregunta antes de salir si hay sesiones abiertas.
    func confirmQuit() -> Bool {
        guard !sessions.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "¿Salir de TermHub?"
        alert.informativeText = sessions.count == 1
            ? "Hay 1 sesión abierta; se cerrará."
            : "Hay \(sessions.count) sesiones abiertas; se cerrarán."
        alert.addButton(withTitle: "Salir")
        alert.addButton(withTitle: "Cancelar")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Navegación de pestañas

    private var tabs: [AppTab] { [.hosts] + sessions.map { .session($0.id) } }

    /// Cmd+1 = Hosts, Cmd+2… = sesiones.
    func selectTab(at index: Int) {
        if tabs.indices.contains(index) { selectedTab = tabs[index] }
    }

    func selectAdjacentTab(_ offset: Int) {
        guard let index = tabs.firstIndex(of: selectedTab) else { return }
        selectedTab = tabs[(index + offset + tabs.count) % tabs.count]
    }

    /// Cmd+T / botón +: abre una terminal local. Hosts queda en su pestaña fija.
    func newTab() {
        start(title: "Local", command: nil)
    }

    func focusSearch() {
        searchFocusRequest += 1
    }
}
