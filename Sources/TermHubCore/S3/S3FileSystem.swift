import Foundation

/// Un bucket (o todos los de la cuenta) visto como sistema de archivos: rutas
/// `/<bucket>/<clave>`, carpetas = prefijos terminados en `/`. Sirve al explorador, al
/// editor y al doble panel igual que el disco local o un servidor.
///
/// S3 no tiene renombrar ni copias atómicas de carpetas: `rename` copia y luego borra, y
/// `copy` de una carpeta copia objeto por objeto (si falla a medias, borra lo copiado).
public struct S3FileSystem: FileSystem {
    public let client: S3Client
    /// Bucket fijo de la cuenta: `home` abre ahí y `/` no llama a `ListBuckets` (los tokens
    /// limitados a un bucket no pueden listarlos).
    public let bucket: String?
    let cacheDirectory: URL
    /// Carpeta de la caché para las copias locales (una por cuenta).
    let cacheName: String
    /// Dominio público del bucket fijo (`S3Account.publicBaseURL`).
    public let publicBaseURL: URL?

    /// Objetos que recorre a lo más una búsqueda o un listado recursivo.
    static let scanLimit = 50_000
    /// Entradas que muestra a lo más una carpeta.
    static let listLimit = 10_000

    public init(client: S3Client, bucket: String?, cacheDirectory: URL, cacheName: String, publicBaseURL: URL? = nil) {
        self.client = client
        self.publicBaseURL = bucket == nil ? nil : publicBaseURL
        self.bucket = bucket
        self.cacheDirectory = cacheDirectory
        self.cacheName = cacheName
    }

    public var isRemote: Bool { true }

    /// Bucket y clave de una ruta. `nil` para `/`.
    public static func location(_ path: String) -> (bucket: String, key: String)? {
        let parts = FilePaths.components(path)
        guard let first = parts.first else { return nil }
        return (first, parts.dropFirst().joined(separator: "/"))
    }

    public func home() async throws -> String {
        bucket.map { "/" + $0 } ?? "/"
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        guard let (bucket, key) = Self.location(path) else {
            if let fixed = self.bucket { return [FileEntry(name: fixed, path: "/" + fixed, kind: .directory)] }
            return try await client.listBuckets().map {
                FileEntry(name: $0.name, path: "/" + $0.name, kind: .directory, modified: $0.created)
            }
        }
        let prefix = key.isEmpty ? "" : key + "/"
        let directory = FilePaths.normalized(path)
        let listing = try await client.listAll(bucket: bucket, prefix: prefix, delimiter: "/", limit: Self.listLimit)
        var entries: [FileEntry] = []
        for folder in listing.prefixes {
            let name = String(folder.dropFirst(prefix.count).dropLast())
            guard Self.isListable(name) else { continue }
            entries.append(FileEntry(name: name, path: FilePaths.join(directory, name), kind: .directory))
        }
        for object in listing.objects {
            let name = String(object.key.dropFirst(prefix.count))
            guard Self.isListable(name) else { continue }
            entries.append(FileEntry(name: name, path: FilePaths.join(directory, name), kind: .file,
                                     size: object.size, modified: object.modified))
        }
        if listing.objects.isEmpty, listing.prefixes.isEmpty, !key.isEmpty {
            // Sin nada bajo el prefijo (ni su marcador): o es un archivo, o no existe.
            if try await client.head(bucket: bucket, key: key) != nil { throw FileSystemError.notADirectory(directory) }
            throw FileSystemError.notFound(directory)
        }
        return FileEntry.sorted(entries)
    }

    /// Un nombre que el explorador puede mostrar y volver a convertir en la misma clave.
    static func isListable(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    public func read(_ path: String, limit: Int64) async throws -> Data {
        let (bucket, key) = try object(path)
        guard let head = try await client.head(bucket: bucket, key: key) else { throw notFoundOrFolder(path) }
        if head.size > limit { throw FileSystemError.tooLarge(head.size) }
        let data = try await client.getData(bucket: bucket, key: key)
        // Pudo crecer entre el HEAD y el GET.
        if data.count > limit { throw FileSystemError.tooLarge(Int64(data.count)) }
        return data
    }

    public func write(_ data: Data, to path: String, replacing original: Data?) async throws {
        let (bucket, key) = try object(path)
        if let original {
            let current: Data
            do {
                current = try await read(path, limit: Int64(original.count))
            } catch FileSystemError.notFound, FileSystemError.tooLarge {
                throw FileSystemError.modifiedSinceOpened
            }
            guard current == original else { throw FileSystemError.modifiedSinceOpened }
        }
        try await client.put(bucket: bucket, key: key, data: data)
    }

    public func localCopy(of path: String) async throws -> URL {
        let (bucket, key) = try object(path)
        guard let head = try await client.head(bucket: bucket, key: key) else { throw notFoundOrFolder(path) }
        if head.size > RemoteFileSystem.copyLimit { throw FileSystemError.tooLarge(head.size) }
        let target = cacheDirectory.appendingPathComponent(cacheName)
            .appendingPathComponent(FilePaths.components(path).joined(separator: "/"))
        let directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".termhub-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await client.download(bucket: bucket, key: key, to: temporary)
        _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
        try RemoteFileSystem.quarantine(target)
        return target
    }

    public func exists(_ path: String) async throws -> Bool {
        guard let (bucket, key) = Self.location(path) else { return true }
        do {
            if key.isEmpty {
                _ = try await client.listObjects(bucket: bucket, prefix: "", delimiter: "/", maxKeys: 1)
                return true
            }
            if try await client.head(bucket: bucket, key: key) != nil { return true }
            let page = try await client.listObjects(bucket: bucket, prefix: key + "/", delimiter: "/", maxKeys: 1)
            return !page.objects.isEmpty || !page.prefixes.isEmpty
        } catch FileSystemError.notFound {
            return false
        }
    }

    /// `true` si la ruta es una carpeta (un prefijo con algo, o su marcador).
    public func isDirectory(_ path: String) async throws -> Bool {
        guard let (bucket, key) = Self.location(path), !key.isEmpty else { return true }
        let page = try await client.listObjects(bucket: bucket, prefix: key + "/", delimiter: "/", maxKeys: 1)
        return !page.objects.isEmpty || !page.prefixes.isEmpty
    }

    public func makeDirectory(_ path: String) async throws {
        let (bucket, key) = try object(path)
        if try await exists(path) { throw FileSystemError.alreadyExists(FilePaths.normalized(path)) }
        try await client.put(bucket: bucket, key: key + "/", data: Data())
    }

    public func createFile(_ path: String) async throws {
        let (bucket, key) = try object(path)
        if try await exists(path) { throw FileSystemError.alreadyExists(FilePaths.normalized(path)) }
        do {
            try await client.put(bucket: bucket, key: key, data: Data(), ifNoneMatch: true)
        } catch FileSystemError.failed {
            // Algunos compatibles no aceptan `If-None-Match` en PUT (501); ya se revisó arriba.
            try await client.put(bucket: bucket, key: key, data: Data())
        }
    }

    public func rename(_ path: String, to destination: String) async throws {
        try await copy(path, to: destination)
        try await delete(path, recursive: true)
    }

    public func delete(_ path: String, recursive: Bool) async throws {
        guard let (bucket, key) = Self.location(path), !key.isEmpty else {
            throw FileSystemError.failed("TermHub no borra buckets.")
        }
        if try await client.head(bucket: bucket, key: key) != nil {
            try await client.delete(bucket: bucket, key: key)
            return
        }
        let prefix = key + "/"
        let listing = try await client.listAll(bucket: bucket, prefix: prefix, delimiter: recursive ? nil : "/",
                                               limit: recursive ? .max : 2)
        let keys = listing.objects.map(\.key)
        guard !keys.isEmpty || !listing.prefixes.isEmpty else { throw FileSystemError.notFound(FilePaths.normalized(path)) }
        if !recursive, !listing.prefixes.isEmpty || keys.contains(where: { $0 != prefix }) {
            throw FileSystemError.failed("La carpeta \(FilePaths.normalized(path)) no está vacía.")
        }
        try await client.deleteObjects(bucket: bucket, keys: keys)
    }

    public func copy(_ path: String, to destination: String) async throws {
        let (bucket, key) = try object(path)
        let (targetBucket, targetKey) = try object(destination)
        if bucket == targetBucket { try Self.checkCopy(path, to: destination) }
        if try await exists(destination) { throw FileSystemError.alreadyExists(FilePaths.normalized(destination)) }
        if try await client.head(bucket: bucket, key: key) != nil {
            try await client.copy(bucket: targetBucket, key: targetKey, from: bucket, sourceKey: key)
            return
        }
        let prefix = key + "/"
        let objects = try await client.listAll(bucket: bucket, prefix: prefix, delimiter: nil).objects
        guard !objects.isEmpty else { throw FileSystemError.notFound(FilePaths.normalized(path)) }
        var copied: [String] = []
        do {
            for object in objects {
                try Task.checkCancellation()
                let target = targetKey + "/" + object.key.dropFirst(prefix.count)
                try await client.copy(bucket: targetBucket, key: target, from: bucket, sourceKey: object.key)
                copied.append(target)
            }
        } catch {
            // Sin carpeta a medias con el nombre destino (en otra tarea: esta puede estar cancelada).
            let leftovers = copied
            await Task.detached { try? await client.deleteObjects(bucket: targetBucket, keys: leftovers) }.value
            throw error
        }
    }

    public func search(in directory: String, matching query: String, includeHidden: Bool,
                       limit: Int) async throws -> FileSearchResult {
        guard let (bucket, key) = Self.location(directory) else {
            throw FileSystemError.failed("Abre un bucket para buscar.")
        }
        if !key.isEmpty, !(try await isDirectory(directory)) {
            throw FileSystemError.notADirectory(FilePaths.normalized(directory))
        }
        let prefix = key.isEmpty ? "" : key + "/"
        let base = FilePaths.normalized(directory)
        let listing = try await client.listAll(bucket: bucket, prefix: prefix, delimiter: nil, limit: Self.scanLimit)
        let needle = query.lowercased()
        var found: [FileEntry] = []
        var seen = Set<String>()
        var truncated = listing.truncated
        scan: for object in listing.objects {
            let parts = object.key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            var relative = ""
            for (index, name) in parts.enumerated() {
                let isLast = index == parts.count - 1
                if isLast && name.isEmpty { break }  // marcador de carpeta
                guard Self.isListable(name) else { continue scan }
                if Self.searchSkipped.contains(name) || (!includeHidden && name.hasPrefix(".")) { continue scan }
                relative += (relative.isEmpty ? "" : "/") + name
                guard name.lowercased().contains(needle), seen.insert(relative).inserted else { continue }
                if found.count == limit { truncated = true; break scan }
                found.append(FileEntry(name: name, path: FilePaths.join(base, relative), kind: isLast ? .file : .directory,
                                       size: isLast ? object.size : nil, modified: isLast ? object.modified : nil))
            }
        }
        return FileSearchResult(entries: found, truncated: truncated)
    }

    /// URL prefirmada de un archivo, para compartirlo sin credenciales.
    public func presignedURL(_ path: String, expires: Int) throws -> URL {
        let (bucket, key) = try object(path)
        return client.presignedURL(bucket: bucket, key: key, expires: expires)
    }

    /// URL pública (sin firma) de un archivo del bucket fijo: el dominio público + la clave
    /// codificada por segmento. `nil` si la cuenta no tiene dominio público o es otro bucket.
    public func publicURL(_ path: String) -> URL? {
        guard let base = publicBaseURL, let (bucket, key) = Self.location(path), bucket == self.bucket,
              !key.isEmpty else { return nil }
        return URL(string: base.absoluteString + S3Signer.encodePath(key))
    }

    // MARK: - Ayudas

    /// Bucket y clave de una ruta que debe estar dentro de un bucket.
    private func object(_ path: String) throws -> (String, String) {
        guard let (bucket, key) = Self.location(path), !key.isEmpty else {
            throw FileSystemError.failed("Esta acción no aplica a un bucket completo.")
        }
        return (bucket, key)
    }

    private func notFoundOrFolder(_ path: String) -> FileSystemError {
        .notFound(FilePaths.normalized(path))
    }
}
