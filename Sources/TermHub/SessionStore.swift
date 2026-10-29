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

    private let libraryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TermHub/library.json")

    /// Si library.json existe pero no se pudo leer ni apartar, no se escribe encima.
    private var isLibraryWriteBlocked = false

    init() {
        do {
            let result = try Library.loadOrQuarantine(from: libraryURL)
            library = result.library
            if let moved = result.quarantinedTo {
                lastError = "library.json estaba dañado; se guardó como \(moved.lastPathComponent) y se empezó vacío."
            }
        } catch {
            isLibraryWriteBlocked = true
            lastError = "No se pudo leer library.json: \(error.localizedDescription). Los cambios de grupos no se guardarán."
        }
        reloadHosts()
    }

    // MARK: - Hosts

    func reloadHosts() {
        Task {
            let ssh = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
            let parsed = await Task.detached {
                SSHConfigParser.load(from: ssh.appendingPathComponent("config"), sshDirectory: ssh)
            }.value
            hosts = parsed.filter(\.isSafeAlias)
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

    // MARK: - Biblioteca

    func createGroup(named name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let group = HostGroup(name: trimmed)
        updateLibrary { $0.groups.append(group) }
        return group.id
    }

    func deleteGroup(_ id: UUID) {
        if groupFilter == id { groupFilter = nil }
        updateLibrary { $0.removeGroup(id) }
    }

    func assign(_ alias: String, to groupID: UUID?) {
        updateLibrary { $0.hosts[alias, default: HostMetadata()].groupID = groupID }
    }

    func setOS(_ os: HostOS?, for alias: String) {
        updateLibrary { $0.hosts[alias, default: HostMetadata()].os = os }
    }

    private func updateLibrary(_ change: (inout Library) -> Void) {
        guard !isLibraryWriteBlocked else {
            lastError = "library.json no se pudo leer al iniciar; no se guardan cambios para no perderlo."
            return
        }
        var copy = library
        change(&copy)
        do {
            try copy.save(to: libraryURL)
            library = copy
        } catch {
            lastError = "No se pudo guardar library.json: \(error.localizedDescription)"
        }
    }

    // MARK: - Sesiones

    func open(_ host: SSHHost) {
        guard let command = host.sshCommand else { return }
        start(title: host.alias, command: command)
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
