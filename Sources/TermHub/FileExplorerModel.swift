import AppKit
import Combine
import Foundation
import GhosttyTerminal
import TermHubCore

/// Estado del explorador de una pestaña: sigue el cwd que reporta la terminal (OSC 7)
/// y lista sus archivos, locales o del servidor por sftp.
@MainActor
final class FileExplorerModel: ObservableObject {
    /// `nil`: la sesión no permite explorar (p. ej. conexión rápida sin ControlMaster).
    let fileSystem: (any FileSystem)?
    private weak var terminal: TerminalViewState?

    @Published private(set) var directory: String?
    @Published private(set) var entries: [FileEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    /// Aviso pasajero (p. ej. "ruta copiada").
    @Published var notice: String?
    /// Navegar a mano pausa el seguimiento hasta que se pida retomarlo.
    @Published private(set) var followsTerminal = true
    @Published var showHidden = UserDefaults.standard.bool(forKey: "explorerShowHidden") {
        didSet { UserDefaults.standard.set(showHidden, forKey: "explorerShowHidden") }
    }
    @Published var selection: FileEntry.ID?

    /// Último cwd reportado por la terminal; base de las rutas relativas.
    private(set) var terminalDirectory: String?
    private var generation = 0
    private var subscription: AnyCancellable?
    private var retryTask: Task<Void, Never>?
    /// Con el panel oculto no se lista: en remoto cada `cd` costaría un sftp.
    private var isVisible = false

    /// Editor del panel derecho de la misma pestaña, sobre el mismo `FileSystem`.
    let editor: EditorModel

    /// Subtabs del panel: archivos o Source Control.
    enum Panel { case files, git }
    @Published var panel: Panel = .files {
        didSet { git.setVisibility(explorer: isVisible, panel: panel == .git) }
    }
    /// Git del repo que contiene `directory` (en este Mac o en el servidor).
    let git: GitPanelModel
    private var gitSubscription: AnyCancellable?

    init(fileSystem: (any FileSystem)?, terminal: TerminalViewState) {
        self.fileSystem = fileSystem
        self.terminal = terminal
        editor = EditorModel(fileSystem: fileSystem)
        git = GitPanelModel(runner: fileSystem.flatMap(Self.gitRunner))
        editor.openExternally = { [weak self] entry in self?.openWithDefaultApp(entry) }
        git.openFile = { [weak self] path in
            self?.editor.open(FileEntry(name: FilePaths.components(path).last ?? path, path: path, kind: .file))
        }
        if let fileSystem {
            git.readFile = { path in try await fileSystem.read(path, limit: TextDocument.sizeLimit) }
        }
        git.showChanges = { [weak self] file, staged in
            guard let self, let request = git.diffRequest(for: file, staged: staged) else { return }
            editor.openDiff(path: request.path, subtitle: request.subtitle, canOpenFile: request.canOpenFile,
                            load: request.load)
        }
        gitSubscription = $directory
            .removeDuplicates()
            .sink { [weak git] path in
                MainActor.assumeIsolated { git?.directoryChanged(path) }
            }
        subscription = terminal.$workingDirectory
            .removeDuplicates()
            .sink { [weak self] path in
                MainActor.assumeIsolated { self?.terminalDidChangeDirectory(path) }
            }
    }

    var isRemote: Bool { fileSystem?.isRemote ?? false }

    private static func gitRunner(_ fileSystem: any FileSystem) -> (any GitRunner)? {
        if let remote = fileSystem as? RemoteFileSystem { return RemoteGitRunner(fileSystem: remote) }
        if fileSystem is LocalFileSystem { return LocalGitRunner() }
        return nil
    }

    var visibleEntries: [FileEntry] {
        showHidden ? entries : entries.filter { !$0.isHidden }
    }

    /// Al mostrarse se pone al día con la terminal; si aún no dijo dónde está, el home.
    func appear() {
        isVisible = true
        defer { git.setVisibility(explorer: true, panel: panel == .git) }
        guard fileSystem != nil else { return }
        if error != nil {
            // Quedó esperando la conexión (o falló) mientras estaba oculto: reintenta.
            if directory == nil { loadHome() } else { refresh() }
        } else if followsTerminal, let terminalDirectory {
            if terminalDirectory != directory { load(terminalDirectory) }
        } else if directory == nil {
            loadHome()
        }
    }

    func disappear() {
        isVisible = false
        git.setVisibility(explorer: false, panel: false)
        retryTask?.cancel()
    }

    // MARK: - Navegación

    private func terminalDidChangeDirectory(_ path: String?) {
        guard let reported = path, !reported.isEmpty else { return }
        // Se lista exactamente lo que se validó: con `a/../b` crudo el kernel recorrería `a`.
        let path = FilePaths.normalized(reported)
        // En local, OSC 7 puede venir de cualquier salida (un ssh anidado, un `cat`):
        // solo cuenta si un shell de la app está de verdad en esa carpeta.
        if !isRemote, !LocalProcesses.matches(path, anyOf: LocalProcesses.workingDirectories()) { return }
        terminalDirectory = path
        if followsTerminal, isVisible { load(path) }
    }

    func navigate(to path: String) {
        followsTerminal = false
        load(path)
    }

    func goUp() {
        guard let directory, directory != "/" else { return }
        navigate(to: FilePaths.parent(directory))
    }

    func followTerminal() {
        followsTerminal = true
        if let terminalDirectory { load(terminalDirectory) } else { loadHome() }
    }

    func refresh() {
        if let directory { load(directory) } else { loadHome() }
    }

    /// Doble clic: carpeta → entra; archivo → editor. Un enlace remoto sin tipo
    /// conocido se intenta listar y, si no es carpeta, se abre como archivo.
    func activate(_ entry: FileEntry) {
        switch entry.kind {
        case .directory: navigate(to: entry.path)
        case .file: editor.open(entry)
        case .other:
            guard entry.isSymlink, let fileSystem else { return }
            Task {
                do {
                    _ = try await fileSystem.list(entry.path)
                    navigate(to: entry.path)
                } catch FileSystemError.notADirectory, FileSystemError.notFound {
                    editor.open(entry)
                } catch {
                    self.error = (error as? FileSystemError)?.message ?? error.localizedDescription
                }
            }
        }
    }

    private func loadHome() {
        guard let fileSystem else { return }
        let generation = nextGeneration()
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let home = try await fileSystem.home()
                guard generation == self.generation, self.directory == nil else { return }
                self.load(home)
            } catch {
                guard generation == self.generation else { return }
                self.handle(error) { [weak self] in self?.loadHome() }
            }
        }
    }

    private func load(_ path: String) {
        guard let fileSystem else { return }
        let generation = nextGeneration()
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let listed = try await fileSystem.list(path)
                // Una carga vieja que termina tarde no pisa a una más nueva.
                guard generation == self.generation else { return }
                self.directory = path
                self.entries = listed
                self.error = nil
                self.isLoading = false
                if let selection = self.selection, !listed.contains(where: { $0.id == selection }) { self.selection = nil }
            } catch {
                guard generation == self.generation else { return }
                self.directory = path
                self.entries = []
                self.handle(error) { [weak self] in self?.load(path) }
            }
        }
    }

    private func nextGeneration() -> Int {
        retryTask?.cancel()
        generation += 1
        return generation
    }

    /// La conexión SSH tarda en autenticar (aprobación en Bitwarden incluida): sin
    /// socket todavía se reintenta solo, hasta 3 minutos.
    private func handle(_ error: Error, retry: @escaping @MainActor () -> Void) {
        isLoading = false
        let failure = error as? FileSystemError
        if failure == .unavailable {
            self.error = "Esperando la conexión con el servidor…"
            retryTask = Task { [weak self] in
                for _ in 0..<120 {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled, let self else { return }
                    if let remote = self.fileSystem as? RemoteFileSystem,
                       FileManager.default.fileExists(atPath: remote.controlPath) {
                        retry()
                        return
                    }
                }
                self?.error = FileSystemError.unavailable.message
            }
            return
        }
        self.error = failure?.message ?? error.localizedDescription
    }

    // MARK: - Acciones

    /// Relativa al cwd del shell; sin integración de shell no se sabe cuál es (`nil`).
    func relativePath(of entry: FileEntry) -> String? {
        terminalDirectory.map { FilePaths.relative(entry.path, to: $0) }
    }

    func copy(_ text: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        self.notice = notice
    }

    /// Escribe la ruta escapada en el prompt, sin ejecutar: relativa si está debajo del
    /// cwd de la terminal, absoluta si no.
    func insertIntoTerminal(_ entry: FileEntry) {
        guard let terminal else { return }
        let path = relativePath(of: entry).flatMap { $0.hasPrefix("..") ? nil : $0 } ?? entry.path
        terminal.paste(text: ShellEscape.escape(path) + " ")
        focusTerminal()
    }

    func changeTerminalDirectory(to entry: FileEntry) {
        guard let terminal else { return }
        terminal.paste(text: "cd " + ShellEscape.escape(entry.path))
        _ = terminal.sendKey(.enter)
        followTerminal()
        focusTerminal()
    }

    func revealInFinder(_ entry: FileEntry) {
        guard !isRemote else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
    }

    /// En remoto se descarga una copia a la caché: lo que se edite ahí no se sube.
    func openWithDefaultApp(_ entry: FileEntry) {
        guard let fileSystem else { return }
        if isRemote, !OpenPolicy.isInert(fileNamed: entry.name), !confirmOpening(entry) { return }
        Task {
            do {
                let url = try await fileSystem.localCopy(of: entry.path)
                NSWorkspace.shared.open(url)
                if isRemote { notice = "Copia local de solo lectura: los cambios no se suben al servidor." }
            } catch {
                self.error = (error as? FileSystemError)?.message ?? error.localizedDescription
            }
        }
    }

    /// El servidor eligió el tipo: algunos ejecutan algo al abrirse.
    private func confirmOpening(_ entry: FileEntry) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "¿Abrir \(entry.name) con la app por defecto?"
        alert.informativeText = "Viene del servidor y no es un documento de texto, imagen o PDF. "
            + "Algunos tipos (.terminal, .command, .jar, .fileloc) ejecutan acciones al abrirse. "
            + "Ábrelo solo si confías en el servidor."
        alert.addButton(withTitle: "Cancelar")
        alert.addButton(withTitle: "Abrir")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func focusTerminal() {
        DispatchQueue.main.async { [weak terminal] in
            _ = terminal?.attachedPlatformView?.acquireProgrammaticFocus()
        }
    }

    // MARK: - Transferencias (pestañas remotas)

    /// Cola compartida con la sección SFTP; solo en pestañas remotas con ControlMaster.
    private(set) var sftp: SFTPService?
    private(set) var endpoint: TransferEndpoint?
    /// Abre la sección SFTP para ver toda la cola.
    var showAllTransfers: (() -> Void)?
    /// Bajadas que al terminar se muestran en Finder (rutas de origen).
    private var revealOnFinish: Set<String> = []
    private var finishedSubscription: AnyCancellable?

    var canTransfer: Bool { sftp != nil && endpoint != nil }

    func enableTransfers(_ sftp: SFTPService, endpoint: TransferEndpoint) {
        self.sftp = sftp
        self.endpoint = endpoint
        finishedSubscription = sftp.finished.sink { [weak self] job in
            MainActor.assumeIsolated { self?.transferFinished(job) }
        }
    }

    /// Sube archivos o carpetas de este Mac a `directory` (por defecto, la carpeta a la vista).
    func upload(_ urls: [URL], to directory: String? = nil) {
        guard let sftp, let endpoint, let target = directory ?? self.directory, !urls.isEmpty else { return }
        sftp.transfer(urls.map(FileEntry.local), from: .local, to: endpoint, directory: target)
        notice = urls.count == 1 ? "Subiendo \(urls[0].lastPathComponent)…" : "Subiendo \(urls.count) elementos…"
    }

    func chooseAndUpload(to directory: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Subir"
        panel.message = "Se sube a \(directory ?? self.directory ?? "la carpeta actual") del servidor."
        guard panel.runModal() == .OK else { return }
        upload(panel.urls, to: directory)
    }

    /// Baja a Descargas (o a `folder`) y al terminar lo muestra en Finder.
    func download(_ entry: FileEntry, to folder: URL? = nil) {
        guard let sftp, let endpoint,
              let target = folder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        revealOnFinish.insert(entry.path)
        sftp.transfer([entry], from: endpoint, to: .local, directory: target.path)
        notice = "Bajando \(entry.name) a \(target.lastPathComponent)…"
    }

    func chooseFolderAndDownload(_ entry: FileEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Descargar aquí"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        download(entry, to: folder)
    }

    private func transferFinished(_ job: TransferJob) {
        if job.to == endpoint, job.destinationDirectory == directory { refresh() }
        if job.from == endpoint, job.to.isLocal, revealOnFinish.remove(job.source) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: job.destination)])
        }
    }

    /// Datos para arrastrar: archivo local como file URL (Finder, otras apps y la
    /// terminal lo aceptan); remoto como texto con la ruta ya escapada.
    func itemProvider(for entry: FileEntry) -> NSItemProvider {
        if isRemote { return NSItemProvider(object: ShellEscape.escape(entry.path) as NSString) }
        return NSItemProvider(object: URL(fileURLWithPath: entry.path) as NSURL)
    }
}
