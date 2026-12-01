import Foundation

/// Transferencias en las que al menos un lado es S3: Mac ↔ bucket, servidor ↔ bucket y
/// bucket ↔ bucket. Mismas garantías que `FileTransfer` donde S3 lo permite:
///
/// - Un objeto aparece en S3 solo cuando terminó de subirse (PUT o multipart completado);
///   si algo falla o se cancela, el multipart se aborta.
/// - Las bajadas van a un temporal junto al destino, en cuarentena, y se mueven al final.
/// - Hacia un servidor, el archivo llega a un temporal que se verifica con `wc -c` antes
///   de moverlo.
/// - Una carpeta en S3 es un conjunto de objetos y no se puede publicar de una vez: si una
///   subida sin reemplazo falla a medias, se borran los objetos ya subidos; con reemplazo,
///   al final se borran los que sobraban de la carpeta anterior.
///
/// Las carpetas entre un servidor y S3 pasan por una carpeta temporal de este Mac (tar de
/// un lado, objetos del otro); los archivos van en streaming sin tocar el disco.
public enum S3Transfer {
    /// Un extremo ya resuelto.
    public enum Side: Sendable {
        case local
        case remote(RemoteFileSystem)
        case s3(S3FileSystem)
    }

    public static func transfer(from source: Side, path: String, isDirectory: Bool, size: Int64?,
                                to destination: Side, path target: String, replace: Bool,
                                progress: @escaping FileTransfer.Progress) async throws {
        switch (source, destination) {
        case (.local, .s3(let s3)):
            try await upload(URL(fileURLWithPath: path), to: s3, path: target, replace: replace, progress: progress)
        case (.s3(let s3), .local):
            try await download(from: s3, path: path, isDirectory: isDirectory, to: URL(fileURLWithPath: target),
                               replace: replace, progress: progress)
        case (.remote(let remote), .s3(let s3)):
            if isDirectory {
                try await viaLocalFolder(name: FilePaths.components(path).last ?? "carpeta", progress: progress) { folder, half in
                    try await FileTransfer.download(from: remote, path: path, isDirectory: true, to: folder, replace: false,
                                                    progress: half)
                } finish: { folder, half in
                    try await upload(folder, to: s3, path: target, replace: replace, progress: half)
                }
            } else {
                try await serverFileToS3(remote, path: path, size: size, s3: s3, target: target, replace: replace,
                                         progress: progress)
            }
        case (.s3(let s3), .remote(let remote)):
            if isDirectory {
                try await viaLocalFolder(name: FilePaths.components(path).last ?? "carpeta", progress: progress) { folder, half in
                    try await download(from: s3, path: path, isDirectory: true, to: folder, replace: false, progress: half)
                } finish: { folder, half in
                    try await FileTransfer.upload(folder, to: remote, path: target, replace: replace, progress: half)
                }
            } else {
                try await s3FileToServer(s3, path: path, remote: remote, target: target, replace: replace, progress: progress)
            }
        case (.s3(let from), .s3(let to)):
            try await between(from, path: path, isDirectory: isDirectory, to: to, path: target, replace: replace,
                              progress: progress)
        default:
            throw FileSystemError.failed("Esta transferencia no incluye S3.")
        }
    }

    /// Bytes de una carpeta de S3 (suma de sus objetos), para el progreso.
    public static func size(of path: String, in s3: S3FileSystem) async -> Int64? {
        guard let (bucket, key) = S3FileSystem.location(path), !key.isEmpty,
              let listing = try? await s3.client.listAll(bucket: bucket, prefix: key + "/", delimiter: nil,
                                                         limit: S3FileSystem.scanLimit) else { return nil }
        return listing.objects.reduce(0) { $0 + $1.size }
    }

    // MARK: - Mac ↔ S3

    static func upload(_ url: URL, to s3: S3FileSystem, path: String, replace: Bool,
                       progress: @escaping FileTransfer.Progress) async throws {
        let (bucket, key) = try objectLocation(path)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw FileSystemError.notFound(url.path) }
        if !replace, try await s3.exists(path) { throw FileSystemError.alreadyExists(FilePaths.normalized(path)) }
        let counter = ByteCounter(progress)
        if info.st_mode & S_IFMT != S_IFDIR {
            guard info.st_mode & S_IFMT == S_IFREG else { throw FileSystemError.failed("\(url.path) no es un archivo normal.") }
            let clearFolder = try await replacesFolder(s3.client, bucket: bucket, key: key, replace: replace)
            try await uploadFile(url, client: s3.client, bucket: bucket, key: key, counter: counter)
            if clearFolder { try await removeFolder(s3.client, bucket: bucket, key: key) }
            return
        }
        // Archivos normales (los enlaces no se siguen) y carpetas vacías como marcadores.
        var entries: [(relative: String, url: URL?)] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let unreadable = UnreadablePaths()
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) { item, _ in
            unreadable.add(item.path)
            return true
        }
        let base = url.standardizedFileURL.path
        while let item = enumerator?.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: Set(keys))
            guard values?.isSymbolicLink != true else { continue }
            let relative = String(item.standardizedFileURL.path.dropFirst(base.count + 1))
            if values?.isRegularFile == true {
                entries.append((relative, item))
            } else if values?.isDirectory == true,
                      (try? FileManager.default.contentsOfDirectory(atPath: item.path).isEmpty) == true {
                entries.append((relative + "/", nil))
            }
        }
        // Algo que no se pudo leer no se sube; con reemplazo además se borraría del bucket.
        if let first = unreadable.first {
            throw FileSystemError.failed("No se pudo leer \(first); no se subió nada.")
        }
        if entries.isEmpty { entries.append(("", nil)) }  // carpeta vacía: solo su marcador
        try await putTree(s3.client, bucket: bucket, key: key, replace: replace, relatives: entries.map(\.relative)) { index, objectKey in
            if let file = entries[index].url {
                try await uploadFile(file, client: s3.client, bucket: bucket, key: objectKey, counter: counter)
            } else {
                try await s3.client.put(bucket: bucket, key: objectKey, data: Data())
            }
        }
    }

    static func uploadFile(_ url: URL, client: S3Client, bucket: String, key: String, counter: ByteCounter) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let source = HandleSource(handle, expected: nil, counter: counter)
        try await client.upload(bucket: bucket, key: key, read: source.read)
    }

    static func download(from s3: S3FileSystem, path: String, isDirectory: Bool, to destination: URL, replace: Bool,
                         progress: @escaping FileTransfer.Progress) async throws {
        let (bucket, key) = try objectLocation(path)
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".\(destination.lastPathComponent).termhub-part-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: staging) }
        let counter = ByteCounter(progress)
        let mode = 0o666 & ~FileTransfer.currentUmask()
        if !isDirectory {
            try await s3.client.download(bucket: bucket, key: key, to: staging, progress: counter.add)
            chmod(staging.path, mode_t(mode))
            try RemoteFileSystem.quarantine(staging)
            try FileTransfer.place(staging, at: destination, replace: replace)
            return
        }
        let prefix = key + "/"
        let objects = try await s3.client.listAll(bucket: bucket, prefix: prefix, delimiter: nil).objects
        guard !objects.isEmpty else { throw FileSystemError.notFound(FilePaths.normalized(path)) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        for object in objects {
            try Task.checkCancellation()
            // Cada componente se valida: una clave con `..` no puede salir del temporal.
            guard let parts = safeComponents(String(object.key.dropFirst(prefix.count))) else { continue }
            if parts.components.isEmpty { continue }
            let file = parts.components.reduce(staging) { $0.appendingPathComponent($1) }
            if parts.isFolder {
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await s3.client.download(bucket: bucket, key: object.key, to: file, progress: counter.add)
            chmod(file.path, mode_t(mode))
        }
        try FileTransfer.quarantineTree(staging)
        try FileTransfer.place(staging, at: destination, replace: replace)
    }

    /// Componentes de una clave relativa, o `nil` si alguno es `.`, `..` o vacío en medio.
    static func safeComponents(_ relative: String) -> (components: [String], isFolder: Bool)? {
        let isFolder = relative.hasSuffix("/")
        let parts = (isFolder ? String(relative.dropLast()) : relative)
            .split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts == [""] { return ([], isFolder) }
        guard parts.allSatisfy(S3FileSystem.isListable) else { return nil }
        return (parts, isFolder)
    }

    // MARK: - Servidor ↔ S3

    static func serverFileToS3(_ remote: RemoteFileSystem, path: String, size: Int64?, s3: S3FileSystem,
                               target: String, replace: Bool, progress: @escaping FileTransfer.Progress) async throws {
        let (bucket, key) = try objectLocation(target)
        guard let size else { throw FileSystemError.failed("No se conoce el tamaño de \(path).") }
        if !replace, try await s3.exists(target) { throw FileSystemError.alreadyExists(FilePaths.normalized(target)) }
        let counter = ByteCounter(progress)
        let clearFolder = try await replacesFolder(s3.client, bucket: bucket, key: key, replace: replace)
        try await bytePipe { sink in
            try await FileTransfer.stream(remote, script: FileTransfer.sendFileScript(path), paths: [path], sink: sink,
                                          direction: .download, progress: { _ in })
        } consume: { input in
            let source = HandleSource(input, expected: size, counter: counter)
            try await s3.client.upload(bucket: bucket, key: key, read: source.read)
        }
        if clearFolder { try await removeFolder(s3.client, bucket: bucket, key: key) }
    }

    static func s3FileToServer(_ s3: S3FileSystem, path: String, remote: RemoteFileSystem, target rawTarget: String,
                               replace: Bool, progress: @escaping FileTransfer.Progress) async throws {
        let (bucket, key) = try objectLocation(path)
        let target = try FileTransfer.validDestination(rawTarget)
        guard let head = try await s3.client.head(bucket: bucket, key: key) else {
            throw FileSystemError.notFound(FilePaths.normalized(path))
        }
        try await bytePipe { sink in
            try await s3.client.download(bucket: bucket, key: key) { try await write($0, to: sink) }
        } consume: { input in
            // `receiveFileScript` comprueba con `wc -c` que llegó todo antes de mover el temporal.
            try await FileTransfer.stream(remote, script: FileTransfer.receiveFileScript(target, size: head.size, replace: replace),
                                          paths: [target], source: input, direction: .upload, progress: progress)
        }
    }

    /// Carpeta servidor ↔ S3: primero a una carpeta temporal de este Mac y de ahí al destino.
    /// El progreso se reparte: la primera mitad es traer, la segunda es mandar.
    static func viaLocalFolder(name: String, progress: @escaping FileTransfer.Progress,
                               fetch: (URL, @escaping FileTransfer.Progress) async throws -> Void,
                               finish: (URL, @escaping FileTransfer.Progress) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("termhub-s3-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent(name)
        let fetched = ByteCounter { _ in }
        try await fetch(folder) { bytes in
            fetched.set(bytes)
            progress(bytes / 2)
        }
        let half = fetched.value / 2
        try await finish(folder) { bytes in progress(half + bytes / 2) }
    }

    // MARK: - S3 ↔ S3

    static func between(_ source: S3FileSystem, path: String, isDirectory: Bool, to destination: S3FileSystem,
                        path target: String, replace: Bool, progress: @escaping FileTransfer.Progress) async throws {
        let (bucket, key) = try objectLocation(path)
        let (targetBucket, targetKey) = try objectLocation(target)
        if bucket == targetBucket, source.cacheName == destination.cacheName {
            try S3FileSystem.checkCopy(path, to: target)
            // Reemplazar una carpeta que contiene al origen lo borraría al limpiar lo sobrante.
            if replace, key.hasPrefix(targetKey + "/") {
                throw FileSystemError.failed("No se puede reemplazar una carpeta con algo que está dentro de ella.")
            }
        }
        if !replace, try await destination.exists(target) { throw FileSystemError.alreadyExists(FilePaths.normalized(target)) }
        let counter = ByteCounter(progress)
        // Misma cuenta: copia dentro del servidor (sin pasar los bytes por este Mac) hasta 5 GB.
        let sameAccount = source.cacheName == destination.cacheName
        let copyObject: (S3Object, String) async throws -> Void = { object, targetKey in
            if sameAccount, object.size <= 5 * 1024 * 1024 * 1024 {
                try await destination.client.copy(bucket: targetBucket, key: targetKey, from: bucket, sourceKey: object.key)
                counter.add(object.size)
            } else {
                try await bytePipe { sink in
                    try await source.client.download(bucket: bucket, key: object.key) { try await write($0, to: sink) }
                } consume: { input in
                    let reader = HandleSource(input, expected: object.size, counter: counter)
                    try await destination.client.upload(bucket: targetBucket, key: targetKey, read: reader.read)
                }
            }
        }
        if !isDirectory {
            guard let head = try await source.client.head(bucket: bucket, key: key) else {
                throw FileSystemError.notFound(FilePaths.normalized(path))
            }
            let clearFolder = try await replacesFolder(destination.client, bucket: targetBucket, key: targetKey,
                                                       replace: replace)
            try await copyObject(head, targetKey)
            if clearFolder { try await removeFolder(destination.client, bucket: targetBucket, key: targetKey) }
            return
        }
        let prefix = key + "/"
        let objects = try await source.client.listAll(bucket: bucket, prefix: prefix, delimiter: nil).objects
            .filter { safeComponents(String($0.key.dropFirst(prefix.count))) != nil }
        guard !objects.isEmpty else { throw FileSystemError.notFound(FilePaths.normalized(path)) }
        try await putTree(destination.client, bucket: targetBucket, key: targetKey, replace: replace,
                          relatives: objects.map { String($0.key.dropFirst(prefix.count)) }) { index, objectKey in
            try await copyObject(objects[index], objectKey)
        }
    }

    // MARK: - Ayudas

    /// Sube una carpeta objeto por objeto bajo `key/`. Sin reemplazo, si falla borra lo ya
    /// subido; con reemplazo, al terminar borra lo que sobraba de la carpeta anterior (y un
    /// archivo con el mismo nombre que la carpeta).
    static func putTree(_ client: S3Client, bucket: String, key: String, replace: Bool, relatives: [String],
                        send: (Int, String) async throws -> Void) async throws {
        var written: [String] = []
        do {
            for (index, relative) in relatives.enumerated() {
                try Task.checkCancellation()
                let objectKey = key + "/" + relative
                try await send(index, objectKey)
                written.append(objectKey)
            }
        } catch {
            if !replace {
                let leftovers = written
                await Task.detached { try? await client.deleteObjects(bucket: bucket, keys: leftovers) }.value
            }
            throw error
        }
        guard replace else { return }
        let current = Set(written)
        var stale = try await client.listAll(bucket: bucket, prefix: key + "/", delimiter: nil).objects
            .map(\.key).filter { !current.contains($0) }
        if try await client.head(bucket: bucket, key: key) != nil { stale.append(key) }
        try await client.deleteObjects(bucket: bucket, keys: stale)
    }

    /// Un archivo reemplaza una carpeta solo si lo que el usuario vio y confirmó era la
    /// carpeta: si ya hay un objeto con ese nombre, se reemplaza el objeto y la carpeta
    /// homónima (S3 permite ambos) no se toca.
    static func replacesFolder(_ client: S3Client, bucket: String, key: String, replace: Bool) async throws -> Bool {
        guard replace else { return false }
        do {
            return try await client.head(bucket: bucket, key: key) == nil
        } catch FileSystemError.failed {
            // Sin permiso de lectura (403) no se sabe qué había: la carpeta se conserva.
            return false
        }
    }

    /// Tras reemplazar una carpeta con un archivo: lo que había bajo `key/` se borra.
    static func removeFolder(_ client: S3Client, bucket: String, key: String) async throws {
        let keys = try await client.listAll(bucket: bucket, prefix: key + "/", delimiter: nil).objects.map(\.key)
        try await client.deleteObjects(bucket: bucket, keys: keys)
    }

    static func objectLocation(_ path: String) throws -> (String, String) {
        guard let (bucket, key) = S3FileSystem.location(path), !key.isEmpty else {
            throw FileSystemError.failed("Elige una carpeta dentro de un bucket.")
        }
        return (bucket, key)
    }

    /// Productor y consumidor unidos por una tubería del sistema, como `FileTransfer.pipe`:
    /// si uno falla o se cancela, el otro se corta y se informa el primer error. El
    /// productor no cierra la escritura al fallar: un EOF "limpio" haría creer al
    /// consumidor que llegó todo.
    static func bytePipe(produce: @escaping @Sendable (FileHandle) async throws -> Void,
                         consume: @escaping @Sendable (FileHandle) async throws -> Void) async throws {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let first = FirstError()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await produce(pipe.fileHandleForWriting)
                } catch {
                    first.record(error)
                    throw error
                }
                try? pipe.fileHandleForWriting.close()
            }
            group.addTask {
                do {
                    try await consume(pipe.fileHandleForReading)
                } catch {
                    first.record(error)
                    try? pipe.fileHandleForReading.close()
                    throw error
                }
                await FileTransfer.drain(pipe.fileHandleForReading)
                try? pipe.fileHandleForReading.close()
            }
            do {
                while try await group.next() != nil {}
            } catch {
                group.cancelAll()
                try? pipe.fileHandleForWriting.close()
                while (try? await group.next()) != nil {}
                throw first.error ?? error
            }
        }
    }

    /// Escribe en un hilo propio: con la tubería llena, la escritura bloquea.
    static func write(_ data: Data, to handle: FileHandle) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Thread.detachNewThread {
                continuation.resume(with: Result { try handle.write(contentsOf: data) })
            }
        }
    }
}

/// Lee de un `FileHandle` para `S3Client.upload`: hasta `count` bytes por llamada, en un
/// hilo propio. Al llegar al fin comprueba que llegó todo lo esperado (si se conoce) y que
/// no se canceló: un flujo cortado nunca termina como objeto.
final class HandleSource: @unchecked Sendable {
    private let handle: FileHandle
    private let expected: Int64?
    private let counter: ByteCounter
    private var total: Int64 = 0

    init(_ handle: FileHandle, expected: Int64?, counter: ByteCounter) {
        (self.handle, self.expected, self.counter) = (handle, expected, counter)
    }

    func read(_ count: Int) async throws -> Data {
        let handle = handle
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            Thread.detachNewThread {
                continuation.resume(with: Result {
                    var data = Data()
                    while data.count < count {
                        guard let piece = try handle.read(upToCount: count - data.count), !piece.isEmpty else { break }
                        data.append(piece)
                    }
                    return data
                })
            }
        }
        if data.count < count {
            try Task.checkCancellation()
            let final = total + Int64(data.count)
            if let expected, final != expected {
                throw FileSystemError.failed("La transferencia se cortó: llegaron \(final) de \(expected) bytes.")
            }
        }
        total += Int64(data.count)
        if let expected, total > expected {
            throw FileSystemError.failed("El archivo cambió mientras se copiaba.")
        }
        if !data.isEmpty { counter.add(Int64(data.count)) }
        return data
    }
}

/// Bytes acumulados de una transferencia, avisados como total.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    private let progress: FileTransfer.Progress

    init(_ progress: @escaping FileTransfer.Progress) { self.progress = progress }

    func add(_ bytes: Int64) {
        let value = lock.withLock { total += bytes; return total }
        progress(value)
    }

    func set(_ bytes: Int64) { lock.withLock { total = bytes } }

    var value: Int64 { lock.withLock { total } }
}

/// Rutas que el enumerador local no pudo leer.
final class UnreadablePaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    func add(_ path: String) { lock.withLock { paths.append(path) } }
    var first: String? { lock.withLock { paths.first } }
}
