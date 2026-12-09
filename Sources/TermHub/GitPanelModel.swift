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
    /// Falló un refresco periódico con datos ya en pantalla: se avisa sin borrarlos.
    @Published private(set) var refreshError: String?
    /// El que el usuario cerró: no se vuelve a mostrar mientras siga siendo el mismo error.
    private var dismissedRefreshError: String?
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
        refreshError = nil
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
                guard !Task.isCancelled, let self else { return }
                // Si el anterior sigue en curso (servidor lento), se salta este ciclo.
                if !self.refreshing { self.refresh(quiet: true) }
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
            // El que está en curso puede traer datos de antes de esta petición (p. ej. de antes
            // de un commit): se descarta y se repite al terminar.
            pendingRefresh = true
            generation += 1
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
                    refreshError = nil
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
                (refreshError, dismissedRefreshError) = (nil, nil)
            } catch {
                guard run == generation else { return }
                if quiet, phase == .ready {
                    let text = "No se pudo actualizar: " + Self.describe(error)
                    if text != dismissedRefreshError { refreshError = text }
                    return
                }
                refreshError = nil
                phase = .failed(Self.describe(error))
            }
        }
    }

    func dismissRefreshError() {
        dismissedRefreshError = refreshError
        refreshError = nil
    }

    // MARK: Acciones

    func stage(_ files: [GitFileChange]) {
        perform("Preparando…", log: "Preparar \(Self.describe(files))") { try await $0.stage(files.map(\.path)) }
    }

    func stageAll() {
        perform("Preparando…", log: "Preparar todos los cambios") { try await $0.stageAll() }
    }

    func unstage(_ files: [GitFileChange]) {
        let hasHead = status.head != nil
        // En un renombrado también el origen: si no, su borrado queda preparado.
        let paths = files.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        perform("Quitando…", log: "Quitar de preparados \(Self.describe(files))") { try await $0.unstage(paths, hasHead: hasHead) }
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
        perform("Descartando…", log: "Descartar cambios de \(names)") {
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
        perform("Confirmando…", log: "Commit «\(Self.firstLine(text))»") { repository in
            if stageEverything { try await repository.stageAll() }
            try await repository.commit(message: text)
        } then: { [weak self] in
            if self?.message == text { self?.message = "" }
        }
    }

    func fetch() { perform("Obteniendo…", log: "Fetch", network: true) { try await $0.fetch() } }
    func pull() { perform("Trayendo…", log: "Pull", network: true) { try await $0.pull() } }

    func push() {
        let setUpstream = status.upstream == nil
        perform("Enviando…", log: "Push", network: true) { try await $0.push(setUpstream: setUpstream) }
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

    /// Qué comparar según la sección (ver `GitDiffPlan`).
    func diffRequest(for file: GitFileChange, staged: Bool) -> DiffRequest? {
        guard let repository, let readFile else { return nil }
        let absolute = FilePaths.join(repository.root, file.path)
        let plan = GitDiffPlan.plan(for: file, staged: staged)
        @Sendable func load(_ source: GitDiffSource) async throws -> Data {
            switch source {
            case .empty: Data()
            case .head(let path): try await repository.contents(of: path, at: .head) ?? Data()
            case .index(let path): try await repository.contents(of: path, at: .index) ?? Data()
            case .worktree: try await readFile(absolute)
            }
        }
        return DiffRequest(path: absolute, subtitle: plan.subtitle, canOpenFile: plan.canOpenFile) {
            do {
                return LineDiff.unified(old: try await load(plan.old), new: try await load(plan.new))
            } catch FileSystemError.tooLarge {
                return .tooLarge
            }
        }
    }

    // MARK: Privado

    /// `log` va al registro de actividad con la carpeta del repo (nunca el diff ni el contenido).
    private func perform(_ label: String, log: String, network: Bool = false,
                         _ operation: @escaping @Sendable (GitRepository) async throws -> Void,
                         then success: (@MainActor () -> Void)? = nil) {
        guard busy == nil, let repository else { return }
        busy = label
        actionError = nil
        let subject = (runner as? RemoteGitRunner)?.alias ?? "este Mac"
        Task {
            do {
                try await operation(repository)
                success?()
                LogService.record(.git, .info, subject: subject, log, detail: repository.root)
            } catch {
                actionError = Self.describe(error, network: network)
                LogService.record(.git, .error, subject: subject, "Falló: \(log)",
                                  detail: repository.root + "\n" + (actionError ?? ""))
            }
            busy = nil
            refresh(quiet: true)
        }
    }

    private static func describe(_ files: [GitFileChange]) -> String {
        files.count == 1 ? "«\(files[0].name)»" : "\(files.count) archivos"
    }

    private static func firstLine(_ text: String) -> String {
        // Solo el título y recortado: el mensaje es texto libre del usuario.
        String((text.split(separator: "\n", omittingEmptySubsequences: true).first ?? "").prefix(100))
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
