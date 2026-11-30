import Foundation

/// Archivos de esta Mac.
public struct LocalFileSystem: FileSystem {
    public init() {}

    public var isRemote: Bool { false }

    public func home() async throws -> String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey,
                                      .fileSizeKey, .contentModificationDateKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)
        } catch {
            throw Self.translate(error, path: path)
        }
        let entries = urls.map { item -> FileEntry in
            let values = try? item.resourceValues(forKeys: Set(keys))
            let isSymlink = values?.isSymbolicLink ?? false
            // Un enlace toma el tipo de su destino; uno roto queda como `other`.
            let target = isSymlink ? try? item.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)) : values
            let kind: FileEntry.Kind = target?.isDirectory == true ? .directory
                : target?.isRegularFile == true ? .file : .other
            let attributes = try? FileManager.default.attributesOfItem(atPath: item.path)
            return FileEntry(
                name: item.lastPathComponent, path: FilePaths.join(path, item.lastPathComponent), kind: kind,
                isSymlink: isSymlink, size: target?.fileSize.map(Int64.init), modified: target?.contentModificationDate,
                permissions: (attributes?[.posixPermissions] as? NSNumber)?.intValue)
        }
        return FileEntry.sorted(entries)
    }

    public func read(_ path: String, limit: Int64) async throws -> Data {
        let url = URL(fileURLWithPath: path)
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
            if size > limit { throw FileSystemError.tooLarge(size) }
            return try Data(contentsOf: url)
        } catch let error as FileSystemError {
            throw error
        } catch {
            throw Self.translate(error, path: path)
        }
    }

    public func write(_ data: Data, to path: String, replacing original: Data?) async throws {
        // A través de un enlace se escribe el destino: la escritura atómica reemplazaría el enlace.
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let fileManager = FileManager.default
        if let original {
            guard let current = try? Data(contentsOf: url), current == original else {
                throw FileSystemError.modifiedSinceOpened
            }
        }
        let permissions = (try? fileManager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
        // Temporal en la misma carpeta, con el modo final antes de tener datos, y rename(2):
        // un archivo 600 nunca queda legible y nadie ve el contenido a medias.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).termhub-\(UUID().uuidString.prefix(8))")
        let mode = mode_t(permissions?.uint16Value ?? 0o644)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw Self.translate(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO), path: path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // open(2) aplica la umask: se fija el modo exacto del original.
            fchmod(fd, mode)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw Self.translate(error, path: path)
        }
    }

    public func localCopy(of path: String) async throws -> URL {
        URL(fileURLWithPath: path)
    }

    public func exists(_ path: String) async throws -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    public func makeDirectory(_ path: String) async throws {
        guard mkdir(path, 0o755) == 0 else { throw Self.posix(errno, path: path) }
    }

    /// `renamex_np` con `RENAME_EXCL`: atómico y sin pisar lo que haya en el destino.
    public func rename(_ path: String, to destination: String) async throws {
        guard renamex_np(path, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.posix(errno, path: errno == EEXIST ? destination : path)
        }
    }

    public func delete(_ path: String, recursive: Bool) async throws {
        guard !Self.isProtectedFromDeletion(path) else { throw FileSystemError.failed("TermHub no borra /.") }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Self.posix(errno, path: path) }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        if isDirectory && recursive {
            do { try FileManager.default.removeItem(atPath: path) } catch { throw Self.translate(error, path: path) }
        } else if isDirectory {
            guard rmdir(path) == 0 else { throw Self.posix(errno, path: path) }
        } else {
            guard unlink(path) == 0 else { throw Self.posix(errno, path: path) }
        }
    }

    public func createFile(_ path: String) async throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw Self.posix(errno, path: path) }
        close(fd)
    }

    public func copy(_ path: String, to destination: String) async throws {
        try Self.checkCopy(path, to: destination)
        let fileManager = FileManager.default
        guard try await !exists(destination) else { throw FileSystemError.alreadyExists(destination) }
        // Temporal oculto junto al destino y rename sin pisar: una copia a medias (sin
        // espacio, sin permiso) nunca queda con el nombre final.
        // Nombre acotado: con un nombre largo, el sufijo no debe pasar de NAME_MAX (255).
        let base = (FilePaths.components(destination).last ?? "copia").prefix(100)
        let temporary = FilePaths.join(FilePaths.parent(destination), ".\(base).termhub-\(UUID().uuidString.prefix(8))")
        do {
            // copyItem copia los enlaces como enlaces (no sigue el destino).
            try fileManager.copyItem(atPath: path, toPath: temporary)
        } catch {
            try? fileManager.removeItem(atPath: temporary)
            throw Self.translate(error, path: path)
        }
        guard renamex_np(temporary, destination, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            try? fileManager.removeItem(atPath: temporary)
            throw Self.posix(code, path: code == EEXIST ? destination : path)
        }
    }

    public func search(in directory: String, matching query: String, includeHidden: Bool,
                       limit: Int) async throws -> FileSearchResult {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) else {
            throw FileSystemError.notFound(directory)
        }
        guard isDirectory.boolValue else { throw FileSystemError.notADirectory(directory) }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        // Sin seguir enlaces: el enumerador no entra a una carpeta enlazada (no hay ciclos).
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: includeHidden ? [] : [.skipsHiddenFiles], errorHandler: { _, _ in true }) else {
            throw FileSystemError.failed("No se pudo recorrer \(directory).")
        }
        let needle = query.trimmingCharacters(in: .whitespaces)
        var found: [FileEntry] = []
        var truncated = false
        let prefix = root.standardizedFileURL.path
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isSymlink = values?.isSymbolicLink ?? false
            let isFolder = !isSymlink && values?.isDirectory == true
            if isFolder, Self.searchSkipped.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            guard needle.isEmpty || name.localizedCaseInsensitiveContains(needle) else { continue }
            if found.count == limit {
                truncated = true
                break
            }
            // Ruta bajo `directory` tal como la escribió quien llama (sin resolver /private, etc.).
            let full = url.standardizedFileURL.path
            let relative = full.hasPrefix(prefix + "/") ? String(full.dropFirst(prefix.count + 1)) : name
            let kind: FileEntry.Kind = isSymlink ? .other : isFolder ? .directory
                : values?.isRegularFile == true ? .file : .other
            found.append(FileEntry(name: name, path: FilePaths.join(directory, relative), kind: kind,
                                   isSymlink: isSymlink))
        }
        return FileSearchResult(entries: found, truncated: truncated)
    }

    static func posix(_ code: Int32, path: String) -> FileSystemError {
        switch code {
        case ENOENT: .notFound(path)
        case EEXIST: .alreadyExists(path)
        case ENOTDIR: .notADirectory(path)
        case ENOTEMPTY: .failed("\(path) no está vacía.")
        default: .failed(String(cString: strerror(code)))
        }
    }

    static func translate(_ error: Error, path: String) -> FileSystemError {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError: return .notFound(path)
            default: break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOTDIR) { return .notADirectory(path) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOTDIR) {
            return .notADirectory(path)
        }
        return .failed(nsError.localizedDescription)
    }
}
