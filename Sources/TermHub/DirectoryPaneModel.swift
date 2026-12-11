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
    @Published var showHidden = false {
        didSet {
            pruneSelection()
            // Los resultados se buscaron con o sin ocultos: se repite con el valor nuevo.
            if searchResults != nil, showHidden != oldValue { search(searchQuery) }
        }
    }
    /// Filtra por nombre lo que se ve (la carpeta o los resultados de la búsqueda).
    @Published var filter = "" { didSet { pruneSelection() } }
    @Published var sort = PaneSort.name
    @Published var ascending = true
    /// Resultados de buscar en las subcarpetas; `nil` = se ve la carpeta.
    @Published private(set) var searchResults: FileSearchResult?
    /// Texto de la búsqueda en subcarpetas en curso o mostrada.
    @Published private(set) var searchQuery = ""
    @Published private(set) var isSearching = false
    private(set) var home = ""
    private var generation = 0

    static let searchLimit = 2000

    var visibleEntries: [FileEntry] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = (searchResults?.entries ?? entries).filter {
            (showHidden || !$0.isHidden) && (needle.isEmpty || $0.name.lowercased().contains(needle))
        }
        return shown.sorted(by: order)
    }
    var selectedEntries: [FileEntry] { visibleEntries.filter { selection.contains($0.path) } }

    /// Cambia de sistema de archivos (otro host) y va a su home.
    func attach(_ fileSystem: (any FileSystem)?) {
        // Invalida cargas y búsquedas del sistema anterior, también al soltar el panel.
        let run = nextGeneration()
        self.fileSystem = fileSystem
        (entries, selection, directory, home, error) = ([], [], "", "", nil)
        (filter, searchResults, searchQuery) = ("", nil, "")
        guard let fileSystem else { return }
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
        // Cargar una carpeta siempre sale de la búsqueda (refresh() la repite por su lado).
        if path != directory { filter = "" }
        (searchResults, searchQuery) = (nil, "")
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

    func refresh() {
        guard !directory.isEmpty else { return }
        if searchResults != nil { search(searchQuery) } else { load(directory) }
    }

    /// Busca por nombre en la carpeta actual y sus subcarpetas (en S3, todo el prefijo).
    func search(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespaces)
        // Con una carpeta cargando, la búsqueda sería sobre la anterior.
        guard let fileSystem, !directory.isEmpty, !query.isEmpty, !isLoading else { return }
        let run = nextGeneration()
        let (directory, includeHidden) = (self.directory, showHidden)
        // Mientras busca no queda nada seleccionado que el usuario ya no ve.
        (searchQuery, isSearching, filter, selection) = (query, true, "", [])
        Task {
            do {
                let result = try await fileSystem.search(in: directory, matching: query, includeHidden: includeHidden,
                                                         limit: Self.searchLimit)
                guard run == generation else { return }
                (searchResults, isSearching) = (result, false)
                selection = selection.filter { selected in result.entries.contains { $0.path == selected } }
            } catch {
                guard run == generation else { return }
                operationError = (error as? FileSystemError)?.message ?? error.localizedDescription
                // Resultados viejos (p. ej. tras borrar) no deben seguir seleccionables.
                (searchResults, searchQuery) = (nil, "")
                load(directory)
            }
        }
    }

    /// Vuelve a la carpeta.
    func clearSearch() {
        _ = nextGeneration()
        (searchResults, searchQuery, isSearching) = (nil, "", false)
        selection = []
        load(directory)
    }

    /// Clic en una columna: la misma invierte el orden; otra ordena por ella.
    func sort(by key: PaneSort) {
        if sort == key { ascending.toggle() } else { (sort, ascending) = (key, key == .name) }
    }

    /// Carpetas primero; dentro de cada grupo, por la columna elegida.
    private func order(_ a: FileEntry, _ b: FileEntry) -> Bool {
        let aFolder = a.kind == .directory, bFolder = b.kind == .directory
        if aFolder != bFolder { return aFolder }
        let byName = a.name.localizedStandardCompare(b.name)
        let result: ComparisonResult = switch sort {
        case .name: byName
        case .size: (a.size ?? -1) == (b.size ?? -1) ? byName : ((a.size ?? -1) < (b.size ?? -1) ? .orderedAscending : .orderedDescending)
        case .modified:
            (a.modified ?? .distantPast) == (b.modified ?? .distantPast) ? byName
                : ((a.modified ?? .distantPast) < (b.modified ?? .distantPast) ? .orderedAscending : .orderedDescending)
        }
        if result == .orderedSame { return a.path < b.path }
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }

    func goUp() {
        guard !directory.isEmpty, directory != "/" else { return }
        load(FilePaths.parent(directory))
    }

    /// Doble clic: entra a las carpetas; en local abre el archivo con su app.
    func activate(_ entry: FileEntry) {
        if entry.kind == .directory {
            selection = []
            (searchResults, searchQuery) = (nil, "")
            load(entry.path)
        } else if fileSystem?.isRemote == false {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
        }
    }

    // MARK: Operaciones

    func makeDirectory(named name: String) async {
        guard let fileSystem, FilePaths.isValidName(name) else {
            operationError = "Nombre inválido: sin / ni caracteres de control."
            return
        }
        let path = FilePaths.join(directory, name)
        await perform("Crear carpeta «\(name)»", detail: path) { try await fileSystem.makeDirectory(path) }
    }

    func rename(_ entry: FileEntry, to name: String) async {
        guard let fileSystem, FilePaths.isValidName(name) else {
            operationError = "Nombre inválido: sin / ni caracteres de control."
            return
        }
        guard name != entry.name else { return }
        await perform("Renombrar «\(entry.name)» a «\(name)»", detail: entry.path) {
            try await fileSystem.rename(entry.path, to: FilePaths.join(FilePaths.parent(entry.path), name))
        }
    }

    /// Las carpetas se borran con todo su contenido (la vista ya pidió confirmación).
    func delete(_ targets: [FileEntry]) async {
        guard let fileSystem else { return }
        // Ni /, ni el home, ni una carpeta que lo contenga (p. ej. /Users).
        let protected = targets.filter { FilePaths.isProtectedFromDeletion($0.path, home: home) }
        guard protected.isEmpty else {
            operationError = "TermHub no borra /, tu carpeta home ni las que la contienen."
            return
        }
        let names = targets.count == 1 ? "«\(targets[0].name)»" : "\(targets.count) elementos"
        await perform("Borrar \(names)", detail: targets.map(\.path).joined(separator: "\n")) {
            for entry in targets {
                try await fileSystem.delete(entry.path, recursive: entry.kind == .directory && !entry.isSymlink)
            }
        }
        selection = []
    }

    // MARK: Privado

    /// `action` y `detail` (rutas) van al registro de actividad, nunca el contenido.
    private func perform(_ action: String, detail: String, _ operation: @escaping () async throws -> Void) async {
        let subject = LogService.subject(of: fileSystem)
        do {
            try await operation()
            operationError = nil
            LogService.record(.files, .info, subject: subject, action, detail: detail)
        } catch {
            operationError = (error as? FileSystemError)?.message ?? error.localizedDescription
            LogService.record(.files, .error, subject: subject, "No se pudo: \(action)",
                              detail: detail + "\n" + (operationError ?? ""))
        }
        refresh()
    }

    private func fail(_ error: Error) {
        isLoading = false
        self.error = (error as? FileSystemError)?.message ?? error.localizedDescription
    }

    /// Lo que no se ve no queda seleccionado: una acción posterior no debe tocarlo.
    private func pruneSelection() {
        let visible = Set(visibleEntries.map(\.path))
        if !selection.isSubset(of: visible) { selection = selection.intersection(visible) }
    }

    /// Invalida la carga o búsqueda en curso; quien llama vuelve a marcar la suya.
    private func nextGeneration() -> Int {
        (isLoading, isSearching) = (false, false)
        generation += 1
        return generation
    }
}

/// Columna por la que se ordena un panel.
enum PaneSort: String, CaseIterable {
    case name, size, modified
}
