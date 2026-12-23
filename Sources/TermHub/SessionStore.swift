import AppKit
import Combine
import Foundation
import GhosttyTerminal
import TermHubCore

/// Una pestaña de terminal: `ssh` a un destino, o el shell local cuando `command` es nil.
@MainActor
final class TerminalSession: Identifiable {
    let id = UUID()
    let title: String
    /// Nombre y color elegidos por el usuario.
    var style = TabStyle()
    /// Identidad estable (sesiones de Claude) para recordar el estilo entre aperturas.
    var styleKey: String?
    var displayTitle: String { style.title ?? title }
    let terminal: TerminalViewState
    let isLocal: Bool
    let explorer: FileExplorerModel
    let clipboardGuard: ClipboardGuard
    private var closeRequest: AnyCancellable?
    /// Token del envoltorio de ssh (`SSHHost.pausingOnConnectionFailure`) para pedir el cierre.
    let closeToken: String

    /// El envoltorio ya avisó la salida de ssh (y se registró): al cerrar no se repite.
    var didReportExit = false

    /// Llama `action` con el código de salida cuando el envoltorio avisa que ssh terminó.
    func onWrappedCommandExit(_ action: @escaping (Int32) -> Void) {
        let token = closeToken
        closeRequest = terminal.$lastDesktopNotificationBody.combineLatest(terminal.$lastDesktopNotificationTitle)
            .compactMap { body, title in
                title == SSHHost.closeNotificationTitle ? body.flatMap { SSHHost.exitCode(fromCloseNotification: $0, token: token) } : nil
            }
            .first()
            .sink { action($0) }
    }

    /// `fileSystem`: el del explorador; local si `command` es nil.
    init(title: String, command: String?, fileSystem: (any FileSystem)?, envVars: [String: String] = [:],
         controller: TerminalController, closeToken: String) {
        self.title = title
        self.closeToken = closeToken
        isLocal = command == nil
        terminal = TerminalViewState(controller: controller)
        clipboardGuard = ClipboardGuard(tabTitle: title)
        terminal.onClipboardConfirmationRequest = { [clipboardGuard] in clipboardGuard.handle($0) }
        explorer = FileExplorerModel(fileSystem: command == nil ? LocalFileSystem() : fileSystem, terminal: terminal)
        terminal.configuration = TerminalSurfaceOptions(
            backend: .exec,
            // Sin comando, Ghostty lanza el shell por defecto del usuario.
            workingDirectory: command == nil ? FileManager.default.homeDirectoryForCurrentUser.path : nil,
            envVars: envVars,
            command: command,
            // `exit` cierra la pestaña; los errores de ssh los deja a la vista
            // `SSHHost.pausingOnConnectionFailure`.
            waitAfterCommand: false
        )
    }
}

private extension TerminalConfiguration {
    /// Ghostty trae atajos de pestañas propios que se comen la tecla antes que el
    /// menú de TermHub cuando la terminal tiene foco. Se desactivan para que
    /// lleguen al menú (Cmd+T, Cmd+W, Cmd+1…9, Cmd+Shift+[ ], Ctrl+Tab). Cmd+Q es el
    /// `quit` de Ghostty, que aquí no hace nada: debe llegar a Salir de la app.
    func unbindingAppShortcuts() -> TerminalConfiguration {
        var keys = ["super+t", "super+w", "super+b", "super+alt+w", "super+shift+[", "super+shift+]",
                    "ctrl+tab", "ctrl+shift+tab", "super+q", "super+alt+c"]
        keys += (1...9).flatMap { ["super+\($0)", "super+digit_\($0)"] }
        return keys.reduce(self) { $0.custom("keybind", "\($1)=unbind") }
    }
}

enum AppTab: Hashable {
    case hosts
    case session(UUID)
    /// Pestaña nueva: buscador de hosts y pestañas, recientes y terminal local.
    case launcher
}

enum HomeSection: String, CaseIterable, Identifiable {
    case hosts = "Hosts"
    case claude = "Claude Code"
    case keychain = "Llavero"
    case portForwarding = "Port Forwarding"
    case sftp = "SFTP"
    case s3 = "S3 / R2 / Spaces"
    case knownHosts = "Known Hosts"
    case logs = "Logs"
    case help = "Ayuda"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .hosts: "server.rack"
        case .claude: "sparkles"
        case .keychain: "key.horizontal"
        case .portForwarding: "arrow.left.arrow.right"
        case .sftp: "folder"
        case .s3: "externaldrive.connected.to.line.below"
        case .knownHosts: "checkmark.shield"
        case .logs: "clock.arrow.circlepath"
        case .help: "questionmark.circle"
        }
    }
}

@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    /// Alias definidos en `~/.ssh/config` (sin contar `termhub.conf`, que genera la app).
    @Published private(set) var configAliases: Set<String> = []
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
    /// A qué servidor y cómo se conecta la pestaña «Claude Code» (se guarda en UserDefaults).
    @Published private(set) var claudeConfig = ClaudeRemoteConfig.load()
    /// Proyectos de la sección «Claude Code».
    @Published var claudeProjects = ClaudeProject.load() {
        didSet { ClaudeProject.save(claudeProjects) }
    }
    /// Nombre y color recordados de las pestañas de Claude.
    @Published var tabStyles = TabStyle.load() {
        didSet { TabStyle.save(tabStyles) }
    }
    /// Hoja de ajustes de Claude Code abierta.
    @Published var isClaudeSettingsOpen = false
    /// Por qué se abrieron los ajustes (host borrado, mosh ausente…): se muestra dentro de la hoja,
    /// porque un alert de la ventana quedaría detrás de ella.
    @Published var claudeError: String?
    /// Panel de archivos a la izquierda de cada terminal (Cmd+B). Oculto al abrir la app:
    /// solo aparece cuando se pide.
    @Published var isExplorerVisible = false
    /// Hay una pestaña "Nueva pestaña" abierta (siempre la última).
    @Published private(set) var isLauncherOpen = false
    /// Alias de los últimos hosts abiertos, el más reciente primero.
    @Published private(set) var recentAliases: [String] =
        UserDefaults.standard.stringArray(forKey: SessionStore.recentKey) ?? []
    /// Pestaña a la que volver si se cierra la pestaña nueva sin elegir nada.
    private var tabBeforeLauncher: AppTab = .hosts
    private static let recentKey = "recentHosts"
    private static let recentLimit = 20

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
            // Un servidor no reemplaza el portapapeles sin preguntar (OSC 52); ver ClipboardGuard.
            .custom("clipboard-write", "ask")
            .unbindingAppShortcuts()
    )

    private let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")

    /// Sockets de ControlMaster por sesión. Ruta corta y sin espacios: va en el
    /// comando de la PTY y los sockets Unix tienen un límite de ~104 bytes.
    private let socketDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/TermHub/s")

    private let catalog: HostCatalog
    /// Túneles de Port Forwarding.
    let tunnels: TunnelService
    /// Sección SFTP: conexiones propias y cola de transferencias.
    let sftp = SFTPService()
    /// Cuentas S3 / R2 / Spaces.
    let s3: S3Service
    /// Registro de actividad (sección Logs).
    let logs: LogService
    private var didStartTunnels = false
    private var reloadGeneration = 0
    private var didOpenStartupTerminal = false

    init() {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TermHub")
        catalog = HostCatalog(
            openDatabase: { try TermHubDatabase.open(at: support.appendingPathComponent("termhub.sqlite")) },
            libraryURL: support.appendingPathComponent("library.json"),
            sshDirectory: sshDirectory)
        logs = LogService(log: catalog.activityLog)
        tunnels = TunnelService(catalog: catalog)
        s3 = S3Service(catalog: catalog)
        tunnels.knownAliases = { [unowned self] in Set(hosts.map(\.alias)) }
        tunnels.passwordHost = { [unowned self] alias in managedHosts.first { $0.alias == alias && $0.passwordAuth } }
        sftp.passwordHost = { [unowned self] alias in managedHosts.first { $0.alias == alias && $0.passwordAuth } }
        sftp.s3FileSystem = { [unowned self] id in try s3.fileSystem(id) }
        sync()
        reloadHosts()
        agent.start()
    }

    /// Al abrir la ventana se empieza en una terminal local; Hosts queda en su pestaña fija.
    /// Fuera de `init`: SwiftUI puede crear y descartar el `@StateObject` antes de montarlo.
    func openStartupTerminal() {
        guard !didOpenStartupTerminal else { return }
        didOpenStartupTerminal = true
        newLocalTab()
    }

    // MARK: - Hosts

    /// Lista visible: hosts de la BD más los de `~/.ssh/config` que no están en ella.
    func reloadHosts() {
        let sshDirectory = sshDirectory
        reloadGeneration += 1
        let generation = reloadGeneration
        Task {
            // termhub.conf se salta: sus hosts ya vienen de la BD, y así `configAliases`
            // refleja solo lo que el usuario escribió en su config.
            let parsed = await Task.detached {
                SSHConfigParser.load(from: sshDirectory.appendingPathComponent("config"), sshDirectory: sshDirectory,
                                     skipping: [sshDirectory.appendingPathComponent(ManagedHostsFile.fileName)])
            }.value
            // Una recarga vieja que termina tarde no pisa a una más nueva.
            guard generation == reloadGeneration else { return }
            configAliases = Set(parsed.map(\.alias))
            hosts = catalog.visibleHosts(adding: parsed)
            // Los túneles automáticos esperan a la primera lista de hosts (para saber si existen).
            if !didStartTunnels {
                didStartTunnels = true
                tunnels.startAutomatic()
            }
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
        catalog.managedHost(alias)
    }

    /// Devuelve el error a mostrar en el editor; los avisos de exportación van a `lastError`.
    /// `password`: contraseña nueva para el Keychain (nil o vacía = conservar la guardada).
    /// La contraseña sigue al alias si se renombra y se borra si el host deja de usarla.
    func saveHost(_ host: ManagedHost, replacing originalAlias: String?, importing importedAlias: String? = nil,
                  password: String? = nil) -> String? {
        let previous = originalAlias.flatMap { alias in managedHosts.first { $0.alias == alias } }
        let hadPassword = previous?.passwordAuth ?? false
        // Un host nuevo no hereda una contraseña que haya quedado de otro con el mismo alias.
        if host.passwordAuth, password?.isEmpty ?? true, !(hadPassword && keychain.hasPassword(for: previous!.alias)) {
            return "Escribe la contraseña: no hay una guardada para este host."
        }
        let message = catalog.saveHost(host, replacing: originalAlias, importing: importedAlias)
        sync()
        guard message == nil else { return message }
        reloadHosts()
        // El host ya está en la BD: un fallo del Keychain se avisa aparte y el editor se
        // cierra (seguir abierto lo dejaría apuntando al alias viejo).
        do {
            if let previous, hadPassword, previous.alias != host.alias {
                try keychain.move(from: previous.alias, to: host.alias)
            }
            if host.passwordAuth {
                if let password, !password.isEmpty { try keychain.save(password, for: host.alias) }
            } else if hadPassword || previous == nil {
                try keychain.delete(host.alias)
            }
        } catch {
            lastError = "\(host.alias) se guardó, pero el Keychain falló (\(error)). Revisa la contraseña en Llavero."
        }
        return nil
    }

    func deleteHost(_ alias: String) {
        let message = catalog.deleteHost(alias)
        sync(message)
        guard message == nil else { return }
        do { try keychain.delete(alias) } catch {
            lastError = "\(alias) se borró, pero su contraseña sigue en el Keychain (\(error)). Bórrala en Acceso a Llaveros."
        }
        if selectedHost == alias { selectedHost = nil }
        reloadHosts()
    }

    // MARK: - Llavero

    /// Contraseñas de hosts en el Keychain; la BD solo dice cuáles la usan.
    let keychain = KeychainStore()
    /// Agente SSH propio (llaves en el Keychain); vive mientras la app está abierta.
    let agent = AgentService()

    /// Borra la contraseña guardada y el host vuelve a autenticarse como ssh decida.
    func removePassword(for alias: String) {
        guard var host = managedHosts.first(where: { $0.alias == alias }) else { return }
        host.passwordAuth = false
        if let message = saveHost(host, replacing: alias) { lastError = message }
    }

    /// Pestaña que corre un comando local (p. ej. `ssh-copy-id`, `ssh-keygen`), para
    /// que el usuario responda sus prompts en la terminal.
    func runInNewTab(title: String, command: String) {
        start(title: title, command: SSHHost.pausingAlways(command))
    }

    /// `ssh-copy-id` de una llave pública a un host conocido. `force` (`-f`) omite la
    /// prueba previa con la privada, que no existe en disco para llaves de agente.
    func copyPublicKey(_ publicKey: URL, to alias: String, force: Bool = false) {
        guard SSHHost(alias: alias).isSafeAlias else { return }
        runInNewTab(title: "ssh-copy-id \(alias)",
                    command: "/usr/bin/ssh-copy-id \(force ? "-f " : "")-i \(ShellEscape.escape(publicKey.path)) -- \(alias)")
    }

    // MARK: - Biblioteca

    func createGroup(named name: String) -> UUID? {
        let (id, message) = catalog.createGroup(named: name)
        sync(message)
        return id
    }

    func deleteGroup(_ id: UUID) {
        if groupFilter == id { groupFilter = nil }
        sync(catalog.deleteGroup(id))
    }

    func assign(_ alias: String, to groupID: UUID?) {
        sync(catalog.assign(alias, to: groupID))
    }

    func setOS(_ os: HostOS?, for alias: String) {
        sync(catalog.setOS(os, for: alias))
    }

    /// Publica el estado del catálogo. El error de la acción reemplaza al anterior; los
    /// avisos (migración, export) se suman sin tapar uno pendiente.
    private func sync(_ error: String? = nil) {
        if library != catalog.library { library = catalog.library }
        if managedHosts != catalog.managedHosts { managedHosts = catalog.managedHosts }
        if let error { lastError = error }
        if let warnings = catalog.takeWarnings() {
            lastError = lastError.map { "\($0) \(warnings)" } ?? warnings
        }
    }

    // MARK: - Sesiones

    /// Cada sesión SSH abre su ControlMaster: canal lateral para detectar el SO y para
    /// el explorador (sftp) sin volver a autenticar. Si se puede, carga la integración de
    /// shell remota para que la app reciba el cwd (OSC 7) y el fin de cada comando.
    func open(_ host: SSHHost) {
        guard host.isSafeAlias else { return }
        let needsOS = library.metadata(for: host.alias).os == nil
        let controlPath = newControlPath()
        Task {
            var remoteCommand: String?
            if let resources = Self.ghosttyResources, await RemoteShellBootstrap.allowsInjection(alias: host.alias) {
                remoteCommand = RemoteShellBootstrap.command(resources: resources)
            }
            guard let command = host.sshCommand(controlPath: controlPath, remoteCommand: remoteCommand) else { return }
            rememberRecent(host.alias)
            let fileSystem = controlPath.map {
                RemoteFileSystem(alias: host.alias, controlPath: $0, cacheDirectory: Self.remoteCache)
            }
            start(title: host.alias, command: SSHHost.pausingOnConnectionFailure(command), fileSystem: fileSystem,
                  envVars: askpassEnvironment(for: host))
            if needsOS, let controlPath { detectOS(of: host.alias, through: controlPath) }
        }
    }

    /// Hosts con contraseña guardada: ssh le pregunta a este mismo binario en modo
    /// askpass (`AskpassMode`), que la lee del Keychain. Solo la pestaña de ssh recibe
    /// estas variables; las pestañas locales no.
    private func askpassEnvironment(for host: SSHHost) -> [String: String] {
        guard let managed = managedHosts.first(where: { $0.alias == host.alias }), managed.passwordAuth,
              let executable = Bundle.main.executableURL?.path else { return [:] }
        return [
            "SSH_ASKPASS": executable,
            "SSH_ASKPASS_REQUIRE": "force",
            Askpass.hostVariable: managed.alias,
            Askpass.hostNameVariable: managed.hostName,
        ].merging(managed.user.map { [Askpass.userVariable: $0] } ?? [:]) { $1 }
    }

    /// Copias de archivos remotos para abrir con otras apps, y temporales de sftp.
    private static let remoteCache = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/TermHub/remote")

    /// Lo fija libghostty al iniciar su runtime (antes de la primera terminal).
    private static var ghosttyResources: URL? {
        getenv("GHOSTTY_RESOURCES_DIR").map { URL(fileURLWithPath: String(cString: $0)) }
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
            start(title: target.destination, command: SSHHost.pausingOnConnectionFailure(target.sshCommand))
        case nil:
            lastError = "Destino inválido. Usa un alias o usuario@host[:puerto]."
            return
        }
        search = ""
    }

    private func start(title: String, command: String?, fileSystem: (any FileSystem)? = nil,
                       envVars: [String: String] = [:]) {
        // El token llega al envoltorio por el entorno: no aparece en la línea de comando.
        let token = UUID().uuidString
        let session = TerminalSession(title: title, command: command, fileSystem: fileSystem,
                                      envVars: command == nil ? envVars : envVars.merging([SSHHost.closeTokenVariable: token]) { $1 },
                                      controller: controller, closeToken: token)
        // Ghostty pide cerrar la superficie (tecla tras "Process exited"): quitar la pestaña.
        let id = session.id
        session.terminal.onClose = { [weak self] _ in
            // Diferido: `close` puede abrir un alert modal y no debe correr dentro del callback de Ghostty.
            DispatchQueue.main.async { self?.close(id) }
        }
        session.onWrappedCommandExit { [weak self, weak session] code in
            DispatchQueue.main.async {
                session?.didReportExit = true
                switch code {
                case 0: self?.logs.record(.connection, .info, subject: title, "Sesión cerrada (ssh terminó con código 0)")
                case 255: self?.logs.record(.connection, .error, subject: title,
                                            "La conexión falló o se cortó (ssh terminó con código 255)")
                default: self?.logs.record(.connection, .warning, subject: title, "ssh terminó con código \(code)")
                }
                self?.close(id)
            }
        }
        if command != nil { logs.record(.connection, .info, subject: title, "Sesión abierta") }
        // Panel de archivos de una pestaña remota: sube y baja por su propia conexión.
        if let remote = fileSystem as? RemoteFileSystem {
            sftp.register(tab: id, fileSystem: remote)
            session.explorer.enableTransfers(sftp, endpoint: .tab(id, label: title))
            session.explorer.showAllTransfers = { [weak self] in
                self?.section = .sftp
                self?.selectedTab = .hosts
            }
        }
        sessions.append(session)
        selectedTab = .session(session.id)
    }

    private func rememberRecent(_ alias: String) {
        recentAliases = Array(([alias] + recentAliases.filter { $0 != alias }).prefix(Self.recentLimit))
        UserDefaults.standard.set(recentAliases, forKey: Self.recentKey)
    }

    func close(_ id: UUID) {
        // El botón ✕, Cmd+W y el fin del proceso pasan por aquí: no perder ediciones sin avisar.
        if let session = sessions.first(where: { $0.id == id }),
           !session.explorer.editor.confirmDiscard(action: "cerrar la pestaña \(session.displayTitle)") { return }
        let ids = sessions.map(\.id)
        let current: UUID? = if case let .session(selected) = selectedTab { selected } else { nil }
        let next = selectionAfterClosing(id, in: ids, selected: current)
        if let session = sessions.first(where: { $0.id == id }), !session.isLocal, !session.didReportExit {
            logs.record(.connection, .info, subject: session.title, "Pestaña cerrada")
        }
        sessions.removeAll { $0.id == id }
        sftp.unregister(tab: id)
        if current == id { selectedTab = next.map(AppTab.session) ?? (isLauncherOpen ? .launcher : .hosts) }
    }

    /// Cmd+W: cierra la sesión activa. La pestaña Hosts es fija: ahí no hace nada,
    /// para que un Cmd+W de más no cierre la app con sesiones abiertas.
    func closeCurrent() {
        if case let .session(id) = selectedTab {
            close(id)
        } else if selectedTab == .launcher {
            closeLauncher()
        } else {
            NSSound.beep()
        }
    }

    /// Pregunta antes de salir si hay sesiones abiertas. Una sola terminal local (la del
    /// arranque) no cuenta: si no, Cmd+Q preguntaría siempre.
    func confirmQuit() -> Bool {
        let unsaved = sessions.filter { $0.explorer.editor.isDirty }
        if !unsaved.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Hay archivos con cambios sin guardar."
            alert.informativeText = unsaved.compactMap { $0.explorer.editor.document?.name }.joined(separator: ", ")
                + "\nSi sales, se pierden."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Salir sin guardar")
            alert.addButton(withTitle: "Cancelar")
            return alert.runModal() == .alertFirstButtonReturn
        }
        let activeTunnels = tunnels.activeCount
        guard sessions.count > 1 || sessions.contains(where: { !$0.isLocal }) || activeTunnels > 0
            || sftp.hasActiveTransfers else { return true }
        let alert = NSAlert()
        alert.messageText = "¿Salir de TermHub?"
        var parts: [String] = []
        if sessions.count > 1 || sessions.contains(where: { !$0.isLocal }) {
            parts.append(sessions.count == 1 ? "1 sesión abierta" : "\(sessions.count) sesiones abiertas")
        }
        if activeTunnels > 0 { parts.append(activeTunnels == 1 ? "1 túnel activo" : "\(activeTunnels) túneles activos") }
        if sftp.hasActiveTransfers { parts.append("transferencias SFTP en curso") }
        alert.informativeText = "Hay " + parts.joined(separator: " y ") + "; se cerrarán."
        alert.addButton(withTitle: "Salir")
        alert.addButton(withTitle: "Cancelar")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Navegación de pestañas

    private var tabs: [AppTab] {
        [.hosts] + sessions.map { .session($0.id) } + (isLauncherOpen ? [.launcher] : [])
    }

    /// Cmd+1 = Hosts, Cmd+2… = sesiones.
    func selectTab(at index: Int) {
        if tabs.indices.contains(index) { selectedTab = tabs[index] }
    }

    func selectAdjacentTab(_ offset: Int) {
        guard let index = tabs.firstIndex(of: selectedTab) else { return }
        selectedTab = tabs[(index + offset + tabs.count) % tabs.count]
    }

    /// Cmd+T / botón +: abre (o enfoca) la pestaña nueva para elegir host o terminal local.
    func newTab() {
        if selectedTab != .launcher { tabBeforeLauncher = selectedTab }
        isLauncherOpen = true
        selectedTab = .launcher
    }

    /// Terminal local directa (arranque, Cmd+Shift+T y el botón de la pestaña nueva).
    func newLocalTab() {
        if selectedTab == .launcher { isLauncherOpen = false }
        start(title: "Local", command: nil)
    }

    func saveClaudeConfig(_ config: ClaudeRemoteConfig) {
        claudeConfig = config
        config.save()
    }

    /// Claude Code corriendo en el servidor configurado, dentro de tmux (mosh o ssh). Sin
    /// servidor elegido, o si el alias ya no existe, abre los ajustes en vez de fallar.
    func openClaude() {
        if let project = claudeProjects.first(where: { $0.clashesWithGeneralSession(claudeConfig) }) {
            lastError = "El proyecto «\(project.name)» ya usa la sesión tmux \(claudeConfig.effectiveSessionName) en otra carpeta."
            return
        }
        startClaude(claudeConfig, session: claudeConfig.effectiveSessionName, title: nil)
    }

    /// `title` nil: «Claude · host».
    @discardableResult
    func startClaude(_ config: ClaudeRemoteConfig, session: String, title: String?) -> Bool {
        let styleKey = claudeStyleKey(session)
        if let open = sessions.first(where: { $0.styleKey == styleKey }) {
            if selectedTab == .launcher { isLauncherOpen = false }
            selectedTab = .session(open.id)
            return true
        }
        guard !config.hostAlias.isEmpty else {
            claudeError = nil
            isClaudeSettingsOpen = true
            return false
        }
        guard let host = hosts.first(where: { $0.alias == config.hostAlias }) else {
            claudeError = ClaudeRemoteCommand.BuildError.hostMismatch.localizedDescription
            isClaudeSettingsOpen = true
            return false
        }
        do {
            let mosh = ClaudeRemoteCommand.locateMosh(custom: config.moshPath)
            // El ControlMaster (panel de archivos) solo lo usa ssh.
            let controlPath = try ClaudeRemoteCommand.resolvedTransport(config, mosh: mosh) == .ssh ? newControlPath() : nil
            let built = try ClaudeRemoteCommand.command(config: config, host: host, mosh: mosh, controlPath: controlPath,
                                                        session: session)
            if selectedTab == .launcher { isLauncherOpen = false }
            // El panel de archivos solo existe con ssh: mosh no abre el ControlMaster que usa.
            let fileSystem = built.transport == .ssh
                ? controlPath.map { RemoteFileSystem(alias: host.alias, controlPath: $0, cacheDirectory: Self.remoteCache) }
                : nil
            start(title: title ?? "Claude · \(host.alias)", command: ClaudeRemoteCommand.pausingOnFailure(built.command),
                  fileSystem: fileSystem, envVars: askpassEnvironment(for: host))
            if let opened = sessions.last {
                objectWillChange.send()
                opened.styleKey = styleKey
                opened.clipboardGuard.trustedHost = host.alias
                opened.style = tabStyles[styleKey] ?? TabStyle()
            }
            return true
        } catch {
            claudeError = error.localizedDescription
            isClaudeSettingsOpen = true
            return false
        }
    }

    /// Desde la pestaña nueva: la reemplaza por la sesión del host.
    func openFromLauncher(_ host: SSHHost) {
        isLauncherOpen = false
        open(host)
        // `open` arma el comando en un Task: mientras, se ve la pestaña anterior.
        if selectedTab == .launcher { selectedTab = previousTab }
    }

    /// Desde la pestaña nueva: va a una pestaña ya abierta.
    func switchFromLauncher(to id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        isLauncherOpen = false
        selectedTab = .session(id)
    }

    func closeLauncher() {
        guard isLauncherOpen else { return }
        isLauncherOpen = false
        if selectedTab == .launcher { selectedTab = previousTab }
    }

    /// La pestaña de antes de abrir la nueva, si sigue abierta; si no, la última sesión.
    private var previousTab: AppTab {
        switch tabBeforeLauncher {
        case let .session(id) where sessions.contains { $0.id == id }: tabBeforeLauncher
        case .hosts: .hosts
        default: sessions.last.map { .session($0.id) } ?? .hosts
        }
    }

    /// Pestaña de terminal seleccionada, si la hay.
    var currentSession: TerminalSession? {
        guard case let .session(id) = selectedTab else { return nil }
        return sessions.first { $0.id == id }
    }

    func toggleExplorer() {
        isExplorerVisible.toggle()
    }

    func focusSearch() {
        searchFocusRequest += 1
    }
}
