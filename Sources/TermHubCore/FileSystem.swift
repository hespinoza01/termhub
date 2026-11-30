import Foundation

/// Una entrada de un directorio, local o del servidor.
public struct FileEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case directory, file, other }

    public var id: String { path }
    public let name: String
    /// Ruta absoluta (POSIX).
    public let path: String
    /// Para un enlace simbólico, el tipo del destino cuando se conoce (`other` si no).
    public let kind: Kind
    public let isSymlink: Bool
    public let size: Int64?
    public let modified: Date?
    /// Permisos POSIX (`0o644`), si se conocen.
    public let permissions: Int?

    public init(name: String, path: String, kind: Kind, isSymlink: Bool = false,
                size: Int64? = nil, modified: Date? = nil, permissions: Int? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }

    public var isHidden: Bool { name.hasPrefix(".") }

    /// Carpetas primero; dentro de cada grupo, orden natural ("a2" antes que "a10").
    public static func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { lhs, rhs in
            let (l, r) = (lhs.kind == .directory, rhs.kind == .directory)
            if l != r { return l }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

public enum FileSystemError: Error, Equatable, Sendable {
    /// El archivo cambió (o desapareció) desde que se abrió.
    case modifiedSinceOpened
    case tooLarge(Int64)
    case notFound(String)
    case notADirectory(String)
    /// El destino de crear o renombrar ya existe (no se pisa).
    case alreadyExists(String)
    /// Sin conexión: la sesión SSH aún no autenticó o ya se cerró.
    case unavailable
    /// Mensaje del sistema o de `sftp`.
    case failed(String)

    public var message: String {
        switch self {
        case .modifiedSinceOpened: "El archivo cambió desde que se abrió."
        case .tooLarge(let size):
            "El archivo pesa \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)); es demasiado grande para el editor."
        case .notFound(let path): "No existe \(path)."
        case .notADirectory(let path): "\(path) no es una carpeta."
        case .alreadyExists(let path): "Ya existe \(path)."
        case .unavailable: "La conexión con el servidor no está disponible."
        case .failed(let message): message
        }
    }
}

/// Acceso a archivos para el explorador y el editor. Rutas absolutas POSIX.
public protocol FileSystem: Sendable {
    var isRemote: Bool { get }
    /// Directorio inicial cuando la terminal aún no reportó su cwd.
    func home() async throws -> String
    /// Contenido del directorio, sin `.` ni `..`, ordenado con `FileEntry.sorted`.
    func list(_ path: String) async throws -> [FileEntry]
    /// Contenido completo. Lanza `tooLarge` si supera `limit` bytes.
    func read(_ path: String, limit: Int64) async throws -> Data
    /// Reemplaza el contenido conservando los permisos. Con `original`, lanza
    /// `modifiedSinceOpened` si el archivo ya no tiene ese contenido.
    func write(_ data: Data, to path: String, replacing original: Data?) async throws
    /// Archivo local para abrir con otra app (en remoto, una copia descargada).
    func localCopy(of path: String) async throws -> URL
    /// `true` si hay algo en la ruta (también un enlace roto).
    func exists(_ path: String) async throws -> Bool
    /// Crea una carpeta; lanza `alreadyExists` si ya hay algo con ese nombre.
    func makeDirectory(_ path: String) async throws
    /// Mueve o renombra sin reemplazar: lanza `alreadyExists` si el destino existe.
    func rename(_ path: String, to destination: String) async throws
    /// Borra un archivo o enlace; una carpeta solo si está vacía, salvo con `recursive`.
    /// Nunca borra `/`.
    func delete(_ path: String, recursive: Bool) async throws
    /// Crea un archivo vacío; lanza `alreadyExists` si ya hay algo con ese nombre.
    func createFile(_ path: String) async throws
    /// Copia un archivo o una carpeta (con todo su contenido) sin pisar: lanza
    /// `alreadyExists` si el destino existe. Los enlaces se copian como enlaces, nunca lo
    /// que apuntan. Se copia a un temporal y se renombra al final: si falla a medias, no
    /// queda nada con el nombre destino.
    func copy(_ path: String, to destination: String) async throws
    /// Busca por nombre (subcadena, sin distinguir mayúsculas) en `directory` y sus
    /// subcarpetas. Nunca entra a `.git` ni `node_modules`, ni a ocultos salvo con
    /// `includeHidden`. A lo más `limit` resultados; `truncated` si había más.
    func search(in directory: String, matching query: String, includeHidden: Bool,
                limit: Int) async throws -> FileSearchResult
}

/// Resultado de `FileSystem.search`.
public struct FileSearchResult: Equatable, Sendable {
    public let entries: [FileEntry]
    public let truncated: Bool

    public init(entries: [FileEntry], truncated: Bool) {
        self.entries = entries
        self.truncated = truncated
    }
}

extension FileSystem {
    /// `/` o una ruta vacía: ningún borrado la acepta.
    static func isProtectedFromDeletion(_ path: String) -> Bool {
        FilePaths.normalized(path) == "/" || path.isEmpty
    }

    /// Carpetas que la búsqueda nunca recorre (enormes y sin interés al buscar por nombre).
    static var searchSkipped: Set<String> { [".git", "node_modules"] }

    /// Copiar una carpeta dentro de sí misma no terminaría nunca.
    static func checkCopy(_ path: String, to destination: String) throws {
        let (source, target) = (FilePaths.normalized(path), FilePaths.normalized(destination))
        if target == source || target.hasPrefix(source == "/" ? "/" : source + "/") {
            throw FileSystemError.failed("No se puede copiar una carpeta dentro de sí misma.")
        }
    }
}
