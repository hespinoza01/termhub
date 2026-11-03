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
        let permissions = (try? fileManager.attributesOfItem(atPath: url.path))?[.posixPermissions]
        do {
            try data.write(to: url, options: .atomic)
            // La escritura atómica crea un archivo nuevo con permisos por defecto.
            if let permissions { try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
        } catch {
            throw Self.translate(error, path: path)
        }
    }

    public func localCopy(of path: String) async throws -> URL {
        URL(fileURLWithPath: path)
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
