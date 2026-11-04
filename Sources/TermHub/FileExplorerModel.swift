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

    init(fileSystem: (any FileSystem)?, terminal: TerminalViewState) {
        self.fileSystem = fileSystem
        self.terminal = terminal
        editor = EditorModel(fileSystem: fileSystem)
        editor.openExternally = { [weak self] entry in self?.openWithDefaultApp(entry) }
        subscription = terminal.$workingDirectory
            .removeDuplicates()
            .sink { [weak self] path in
                MainActor.assumeIsolated { self?.terminalDidChangeDirectory(path) }
            }
    }

    var isRemote: Bool { fileSystem?.isRemote ?? false }

    var visibleEntries: [FileEntry] {
        showHidden ? entries : entries.filter { !$0.isHidden }
    }

    /// Al mostrarse se pone al día con la terminal; si aún no dijo dónde está, el home.
    func appear() {
        isVisible = true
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

    /// Datos para arrastrar: archivo local como file URL (Finder, otras apps y la
    /// terminal lo aceptan); remoto como texto con la ruta ya escapada.
    func itemProvider(for entry: FileEntry) -> NSItemProvider {
        if isRemote { return NSItemProvider(object: ShellEscape.escape(entry.path) as NSString) }
        return NSItemProvider(object: URL(fileURLWithPath: entry.path) as NSURL)
    }
}
