import AppKit
import Foundation
import TermHubCore

/// Un panel de la sección SFTP: una carpeta de un `FileSystem` (local o remoto), sin
/// terminal. Navegación, selección múltiple y operaciones de archivo.
@MainActor
final class DirectoryPaneModel: ObservableObject {
    @Published private(set) var fileSystem: (any FileSystem)?
    @Published private(set) var directory = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published private(set) var isLoading = false
    /// Error al listar (reemplaza la lista).
    @Published var error: String?
    /// Error de una operación (crear, renombrar, borrar): se muestra encima de la lista.
    @Published var operationError: String?
    @Published var selection: Set<String> = []
    @Published var showHidden = false
    private(set) var home = ""
    private var generation = 0

    var visibleEntries: [FileEntry] { showHidden ? entries : entries.filter { !$0.isHidden } }
    var selectedEntries: [FileEntry] { visibleEntries.filter { selection.contains($0.path) } }

    /// Cambia de sistema de archivos (otro host) y va a su home.
    func attach(_ fileSystem: (any FileSystem)?) {
        self.fileSystem = fileSystem
        (entries, selection, directory, home, error) = ([], [], "", "", nil)
        guard let fileSystem else { return }
        let run = nextGeneration()
        isLoading = true
        Task {
            do {
                let path = try await fileSystem.home()
                guard run == generation else { return }
                home = path
                load(path)
            } catch {
                guard run == generation else { return }
                fail(error)
            }
        }
    }

    func load(_ path: String) {
        guard let fileSystem else { return }
        let run = nextGeneration()
        isLoading = true
        Task {
            do {
                let listed = try await fileSystem.list(path)
                guard run == generation else { return }
                (directory, entries, isLoading, error) = (path, listed, false, nil)
                selection = selection.filter { selected in listed.contains { $0.path == selected } }
            } catch {
                guard run == generation else { return }
                fail(error)
            }
        }
    }

    func refresh() { if !directory.isEmpty { load(directory) } }

    func goUp() {
        guard !directory.isEmpty, directory != "/" else { return }
        load(FilePaths.parent(directory))
    }

    /// Doble clic: entra a las carpetas; en local abre el archivo con su app.
    func activate(_ entry: FileEntry) {
        if entry.kind == .directory {
            selection = []
            load(entry.path)
        } else if fileSystem?.isRemote == false {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
        }
    }

    // MARK: Operaciones

    func makeDirectory(named name: String) async {
        guard let fileSystem, Self.isValidName(name) else {
            operationError = "Nombre inválido: sin / ni caracteres de control."
            return
        }
        await perform { try await fileSystem.makeDirectory(FilePaths.join(self.directory, name)) }
    }

    func rename(_ entry: FileEntry, to name: String) async {
        guard let fileSystem, Self.isValidName(name) else {
            operationError = "Nombre inválido: sin / ni caracteres de control."
            return
        }
        guard name != entry.name else { return }
        await perform { try await fileSystem.rename(entry.path, to: FilePaths.join(FilePaths.parent(entry.path), name)) }
    }

    /// Las carpetas se borran con todo su contenido (la vista ya pidió confirmación).
    func delete(_ targets: [FileEntry]) async {
        guard let fileSystem else { return }
        // Ni /, ni el home, ni una carpeta que lo contenga (p. ej. /Users).
        let homePath = FilePaths.normalized(home)
        let protected = targets.filter {
            let path = FilePaths.normalized($0.path)
            return path == "/" || path == homePath || homePath.hasPrefix(path + "/")
        }
        guard protected.isEmpty else {
            operationError = "TermHub no borra /, tu carpeta home ni las que la contienen."
            return
        }
        await perform {
            for entry in targets {
                try await fileSystem.delete(entry.path, recursive: entry.kind == .directory && !entry.isSymlink)
            }
        }
        selection = []
    }

    static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed != "." && trimmed != ".." && !name.contains("/")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    // MARK: Privado

    private func perform(_ operation: @escaping () async throws -> Void) async {
        do {
            try await operation()
            operationError = nil
        } catch {
            operationError = (error as? FileSystemError)?.message ?? error.localizedDescription
        }
        refresh()
    }

    private func fail(_ error: Error) {
        isLoading = false
        self.error = (error as? FileSystemError)?.message ?? error.localizedDescription
    }

    private func nextGeneration() -> Int {
        generation += 1
        return generation
    }
}
