import AppKit
import Foundation
import TermHubCore

/// Estado del subtab Git de una pestaña: el repo que contiene la carpeta del explorador
/// (local o del servidor) y las acciones de Source Control.
@MainActor
final class GitPanelModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case notRepository
        case unavailable
        case failed(String)
        case ready
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var repository: GitRepository?
    @Published private(set) var status = GitStatus()
    @Published private(set) var commits: [GitCommit] = []
    @Published private(set) var graph: [GitGraphRow] = []
    /// Operación en curso que bloquea las demás ("Enviando…").
    @Published private(set) var busy: String?
    /// Error de la última acción (se muestra arriba del panel).
    @Published var actionError: String?
    @Published var message = ""
    @Published var notice: String?

    /// Abre el diff de un archivo (lo conecta el explorador con su editor).
    var showChanges: ((GitFileChange, _ staged: Bool) -> Void)?
    /// Abre el archivo del árbol de trabajo en el editor.
    var openFile: ((String) -> Void)?
    /// Lee un archivo del árbol de trabajo (con el `FileSystem` de la pestaña).
    var readFile: (@Sendable (String) async throws -> Data)?

    struct DiffRequest {
        let path: String
        let subtitle: String
        let canOpenFile: Bool
        let load: @Sendable () async throws -> DiffResult
    }

    let runner: (any GitRunner)?
    private var directory: String?
    private var explorerVisible = false
    /// El subtab Git está a la vista: se refresca solo y se carga el historial.
    private var panelVisible = false
    private var refreshing = false
    private var pendingRefresh = false
    private var pollTask: Task<Void, Never>?
    private var generation = 0

    static let rowLimit = 2000

    init(runner: (any GitRunner)?) {
        self.runner = runner
    }

    var changeCount: Int { repository == nil ? 0 : status.changeCount }
    var isRemote: Bool { runner?.isRemote ?? false }

    // MARK: Ciclo de vida

    func directoryChanged(_ directory: String?) {
        guard directory != self.directory else { return }
        self.directory = directory
        // Dentro del mismo repo no hace falta volver a buscar la raíz.
        if let root = repository?.root, let directory, directory == root || directory.hasPrefix(root + "/") {
            if explorerVisible { refresh() }
            return
        }
        repository = nil
        (status, commits, graph, phase) = (GitStatus(), [], [], .loading)
        // Un refresco en vuelo del repo anterior ya no debe aplicarse.
        generation += 1
        if explorerVisible { refresh() }
    }

    func setVisibility(explorer: Bool, panel: Bool) {
        let wasPanel = panelVisible
        explorerVisible = explorer
        panelVisible = explorer && panel
        if explorer { refresh() }
        if panelVisible, !wasPanel { startPolling() } else if !panelVisible { stopPolling() }
    }

    private func startPolling() {
        pollTask?.cancel()
        let interval: Duration = isRemote ? .seconds(10) : .seconds(4)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.refresh(quiet: true)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Lectura

    /// `quiet`: refresco periódico; no muestra el indicador de carga.
    func refresh(quiet: Bool = false) {
        guard let runner, let directory else {
            phase = runner == nil ? .unavailable : .idle
            return
        }
        // Un refresco a la vez; si llega otro mientras tanto, se repite al terminar.
        guard !refreshing else {
            pendingRefresh = true
            return
        }
        refreshing = true
        generation += 1
        let run = generation
        if !quiet, repository == nil { phase = .loading }
        let withHistory = panelVisible
        Task {
            defer {
                refreshing = false
                if pendingRefresh {
                    pendingRefresh = false
                    refresh(quiet: true)
                }
            }
            do {
                let repository: GitRepository
                if let current = self.repository {
                    repository = current
                } else if let found = try await GitRepository.open(at: directory, runner: runner) {
                    repository = found
                } else {
                    guard run == generation else { return }
                    (self.repository, status, commits, graph, phase) = (nil, GitStatus(), [], [], .notRepository)
                    return
                }
                let status = try await repository.status()
                let commits = withHistory ? try await repository.log(status: status) : self.commits
                guard run == generation else { return }
                self.repository = repository
                self.status = status
                if withHistory, commits != self.commits {
                    self.commits = commits
                    graph = GitGraph.rows(commits)
                }
                phase = .ready
            } catch {
                guard run == generation else { return }
                if quiet, phase == .ready { return }
                phase = .failed(Self.describe(error))
            }
        }
    }

    // MARK: Acciones

    func stage(_ files: [GitFileChange]) {
        perform("Preparando…") { try await $0.stage(files.map(\.path)) }
    }

    func stageAll() {
        perform("Preparando…") { try await $0.stageAll() }
    }

    func unstage(_ files: [GitFileChange]) {
        let hasHead = status.head != nil
        // En un renombrado también el origen: si no, su borrado queda preparado.
        let paths = files.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        perform("Quitando…") { try await $0.unstage(paths, hasHead: hasHead) }
    }

    func discard(_ files: [GitFileChange]) {
        let untracked = files.filter(\.isUntracked)
        let tracked = files.filter { !$0.isUntracked }
        let names = files.count == 1 ? "«\(files[0].name)»" : "\(files.count) archivos"
        var detail = "Los cambios sin preparar de \(names) se pierden; no se pueden recuperar."
        if !untracked.isEmpty {
            detail += untracked.count == files.count
                ? " Los archivos no rastreados se borrarán."
                : " \(untracked.count) archivo(s) no rastreado(s) se borrarán."
        }
        guard confirm("¿Descartar cambios de \(names)?", detail: detail, action: "Descartar") else { return }
        perform("Descartando…") {
            try await $0.discard(tracked: tracked.map(\.path), untracked: untracked.map(\.path))
        }
    }

    var canCommit: Bool {
        busy == nil && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!status.staged.isEmpty || !status.unstaged.isEmpty)
    }

    /// Sin nada preparado, ofrece preparar todo (como VS Code).
    func commit() {
        guard canCommit else { return }
        let text = message
        let stageEverything = status.staged.isEmpty
        if stageEverything {
            guard confirm("No hay cambios preparados", detail: "¿Preparar todos los cambios y confirmarlos?",
                          action: "Preparar y confirmar") else { return }
        }
        perform("Confirmando…") { repository in
            if stageEverything { try await repository.stageAll() }
            try await repository.commit(message: text)
        } then: { [weak self] in
            if self?.message == text { self?.message = "" }
        }
    }

    func fetch() { perform("Obteniendo…", network: true) { try await $0.fetch() } }
    func pull() { perform("Trayendo…", network: true) { try await $0.pull() } }

    func push() {
        let setUpstream = status.upstream == nil
        perform("Enviando…", network: true) { try await $0.push(setUpstream: setUpstream) }
    }

    func copy(_ text: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        self.notice = notice
    }

    func absolutePath(of file: GitFileChange) -> String? {
        repository.map { FilePaths.join($0.root, file.path) }
    }

    // MARK: Diff

    /// Qué comparar según la sección: preparados = HEAD → índice; cambios = índice → archivo;
    /// sin rastrear = nada → archivo; conflicto = HEAD → archivo (con sus marcas).
    func diffRequest(for file: GitFileChange, staged: Bool) -> DiffRequest? {
        guard let repository, let readFile else { return nil }
        let absolute = FilePaths.join(repository.root, file.path)
        let path = file.path
        let original = file.originalPath ?? file.path
        @Sendable func worktree() async throws -> Data { try await readFile(absolute) }
        @Sendable func diff(_ old: () async throws -> Data?, _ new: () async throws -> Data?) async throws -> DiffResult {
            do {
                let before = try await old() ?? Data()
                let after = try await new() ?? Data()
                return LineDiff.unified(old: before, new: after)
            } catch FileSystemError.tooLarge {
                return .tooLarge
            }
        }
        if staged {
            return DiffRequest(path: absolute, subtitle: "Cambios preparados", canOpenFile: file.index != "D") {
                try await diff({ try await repository.contents(of: original, at: .head) },
                               { try await repository.contents(of: path, at: .index) })
            }
        }
        if file.isUntracked {
            return DiffRequest(path: absolute, subtitle: "Sin rastrear", canOpenFile: true) {
                try await diff({ nil }, worktree)
            }
        }
        if file.isConflicted {
            return DiffRequest(path: absolute, subtitle: "Conflicto", canOpenFile: true) {
                try await diff({ try await repository.contents(of: path, at: .head) }, worktree)
            }
        }
        let deleted = file.worktree == "D"
        return DiffRequest(path: absolute, subtitle: "Cambios", canOpenFile: !deleted) {
            try await diff({ try await repository.contents(of: path, at: .index) }, { deleted ? nil : try await worktree() })
        }
    }

    // MARK: Privado

    private func perform(_ label: String, network: Bool = false,
                         _ operation: @escaping @Sendable (GitRepository) async throws -> Void,
                         then success: (@MainActor () -> Void)? = nil) {
        guard busy == nil, let repository else { return }
        busy = label
        actionError = nil
        Task {
            do {
                try await operation(repository)
                success?()
            } catch {
                actionError = Self.describe(error, network: network)
            }
            busy = nil
            refresh(quiet: true)
        }
    }

    private func confirm(_ title: String, detail: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancelar")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func describe(_ error: Error, network: Bool = false) -> String {
        if let git = error as? GitError {
            if network, git.needsCredentials {
                return "git no puede pedir contraseña ni passphrase aquí. Corre el comando en la terminal o carga la llave en el agente."
            }
            let text = git.message.isEmpty ? "git terminó con código \(git.status)." : git.message
            return text.replacingOccurrences(of: "fatal: ", with: "").replacingOccurrences(of: "error: ", with: "")
        }
        if let fs = error as? FileSystemError { return fs.message }
        return error.localizedDescription
    }
}
