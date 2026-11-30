import Foundation
import Testing
@testable import TermHubCore

@Suite struct FileNamingTests {
    @Test func copyNames() {
        #expect(FileNaming.copyName(for: "a.txt", isDirectory: false, existing: []) == "a copia.txt")
        #expect(FileNaming.copyName(for: "a.txt", isDirectory: false, existing: ["a copia.txt", "a copia 2.txt"])
            == "a copia 3.txt")
        #expect(FileNaming.copyName(for: "archivo.tar.gz", isDirectory: false, existing: []) == "archivo.tar copia.gz")
        #expect(FileNaming.copyName(for: "Makefile", isDirectory: false, existing: []) == "Makefile copia")
        #expect(FileNaming.copyName(for: ".env", isDirectory: false, existing: []) == ".env copia")
        #expect(FileNaming.copyName(for: "v1.2", isDirectory: true, existing: ["v1.2 copia"]) == "v1.2 copia 2")
    }

    @Test func namesAndProtectedPaths() {
        #expect(FilePaths.isValidName("nuevo archivo.txt"))
        for bad in ["", "  ", ".", "..", "a/b", "a\nb"] { #expect(!FilePaths.isValidName(bad)) }
        #expect(FilePaths.isProtectedFromDeletion("/", home: "/Users/yo"))
        #expect(FilePaths.isProtectedFromDeletion("/Users/yo/", home: "/Users/yo"))
        #expect(FilePaths.isProtectedFromDeletion("/Users", home: "/Users/yo"))
        #expect(!FilePaths.isProtectedFromDeletion("/Users/yo/proyecto", home: "/Users/yo"))
        #expect(!FilePaths.isProtectedFromDeletion("/Users/yoyo", home: "/Users/yo"))
    }
}

/// Mismo escenario para el sistema de archivos local y el del servidor.
enum FileOperationScenario {
    static func write(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    static func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    static func names(_ directory: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
    }

    static func createAndCopy(_ fs: any FileSystem, root: String) async throws {
        // Crear: vacío y sin pisar.
        let file = FilePaths.join(root, "it's nuevo.txt")
        try await fs.createFile(file)
        #expect(try read(file) == "")
        try write("contenido", file)
        await #expect(throws: FileSystemError.alreadyExists(file)) { try await fs.createFile(file) }
        #expect(try read(file) == "contenido")

        // Copiar un archivo, sin pisar.
        let copy = FilePaths.join(root, "it's nuevo copia.txt")
        try await fs.copy(file, to: copy)
        #expect(try read(copy) == "contenido")
        try write("otro", copy)
        await #expect(throws: FileSystemError.alreadyExists(copy)) { try await fs.copy(file, to: copy) }
        #expect(try read(copy) == "otro")

        // Carpeta recursiva con un enlace adentro: el enlace se copia como enlace.
        let folder = FilePaths.join(root, "carpeta")
        try FileManager.default.createDirectory(atPath: FilePaths.join(folder, "sub"), withIntermediateDirectories: true)
        try write("hondo", FilePaths.join(folder, "sub/a.txt"))
        try FileManager.default.createSymbolicLink(atPath: FilePaths.join(folder, "enlace"),
                                                   withDestinationPath: "sub/a.txt")
        let folderCopy = FilePaths.join(root, "carpeta copia")
        try await fs.copy(folder, to: folderCopy)
        #expect(try read(FilePaths.join(folderCopy, "sub/a.txt")) == "hondo")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: FilePaths.join(folderCopy, "enlace"))
            == "sub/a.txt")

        // Dentro de sí misma: rechazado sin crear nada.
        let inside = FilePaths.join(folder, "sub/copia")
        await #expect(throws: (any Error).self) { try await fs.copy(folder, to: inside) }
        #expect(!FileManager.default.fileExists(atPath: inside))
        // Origen inexistente: error y sin temporales sueltos.
        await #expect(throws: (any Error).self) {
            try await fs.copy(FilePaths.join(root, "no-existe"), to: FilePaths.join(root, "destino"))
        }
        #expect(try names(root) == ["carpeta", "carpeta copia", "it's nuevo copia.txt", "it's nuevo.txt"])

        // Falla a mitad (un archivo ilegible): ni destino ni temporal sueltos.
        let broken = FilePaths.join(root, "rota")
        try FileManager.default.createDirectory(atPath: broken, withIntermediateDirectories: true)
        try write("a", FilePaths.join(broken, "a.txt"))
        try write("secreto", FilePaths.join(broken, "secreto.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: FilePaths.join(broken, "secreto.txt"))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                      ofItemAtPath: FilePaths.join(broken, "secreto.txt")) }
        await #expect(throws: (any Error).self) { try await fs.copy(broken, to: FilePaths.join(root, "rota copia")) }
        #expect(try names(root) == ["carpeta", "carpeta copia", "it's nuevo copia.txt", "it's nuevo.txt", "rota"])

        // Nombre largo (240): el temporal no debe pasar de NAME_MAX.
        let long = FilePaths.join(root, String(repeating: "n", count: 236) + ".txt")
        try write("largo", long)
        let longCopy = FilePaths.join(root, String(repeating: "m", count: 236) + ".txt")
        try await fs.copy(long, to: longCopy)
        #expect(try read(longCopy) == "largo")
    }

    static func search(_ fs: any FileSystem, root: String) async throws {
        let tree = ["src/Main.swift", "src/util/mainHelper.swift", "docs/MAIN.md", ".oculto/main.txt",
                    ".git/main", "node_modules/pkg/main.js", "otra/nada.txt", "star*main.txt", "starXmain.txt"]
        for path in tree {
            let full = FilePaths.join(root, path)
            try FileManager.default.createDirectory(atPath: FilePaths.parent(full), withIntermediateDirectories: true)
            try write("x", full)
        }
        let result = try await fs.search(in: root, matching: "main", includeHidden: false, limit: 50)
        let found = Set(result.entries.map { String($0.path.dropFirst(root.count + 1)) })
        #expect(found == ["src/Main.swift", "src/util/mainHelper.swift", "docs/MAIN.md", "star*main.txt",
                          "starXmain.txt"])
        #expect(!result.truncated)
        #expect(result.entries.first { $0.name == "Main.swift" }?.kind == .file)

        let hidden = try await fs.search(in: root, matching: "main", includeHidden: true, limit: 50)
        #expect(hidden.entries.contains { $0.path.hasSuffix(".oculto/main.txt") })
        #expect(!hidden.entries.contains { $0.path.contains(".git/") || $0.path.contains("node_modules/") })

        // Comodines como texto: `*` solo encuentra el nombre que lo tiene.
        let star = try await fs.search(in: root, matching: "r*m", includeHidden: false, limit: 50)
        #expect(star.entries.map(\.name) == ["star*main.txt"])

        let folders = try await fs.search(in: root, matching: "util", includeHidden: false, limit: 50)
        #expect(folders.entries.map(\.kind) == [.directory])

        let limited = try await fs.search(in: root, matching: "main", includeHidden: false, limit: 2)
        #expect(limited.entries.count == 2 && limited.truncated)

        await #expect(throws: FileSystemError.notADirectory(FilePaths.join(root, "starXmain.txt"))) {
            _ = try await fs.search(in: FilePaths.join(root, "starXmain.txt"), matching: "x",
                                    includeHidden: false, limit: 5)
        }
    }
}

@Suite struct LocalFileOperationsTests {
    private func root() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("th-ops-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    @Test func createAndCopy() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await FileOperationScenario.createAndCopy(LocalFileSystem(), root: root)
    }

    @Test func search() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await FileOperationScenario.search(LocalFileSystem(), root: root)
    }
}

@Suite(.serialized) struct RemoteFileOperationsTests {
    private func withRemote(_ body: (RemoteFileSystem, String) async throws -> Void) async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-ops-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let sshd = try TestSSHD.start(in: dir) else {
            Issue.record("sshd local no arrancó")
            return
        }
        defer { sshd.stop() }
        let socket = dir.appendingPathComponent("m.sock").path
        let master = MasterConnection(alias: "t", controlPath: socket, environment: ProcessInfo.processInfo.environment,
                                      extraArguments: ["-F", sshd.config.path])
        defer { master.close() }
        let state = await master.open(passwordAuth: false)
        try #require(state == .ready, "\(state)")
        let root = dir.appendingPathComponent("server")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await body(RemoteFileSystem(alias: "t", controlPath: socket, cacheDirectory: dir.appendingPathComponent("cache")),
                       root.path)
    }

    @Test func createAndCopy() async throws {
        try await withRemote { fs, root in try await FileOperationScenario.createAndCopy(fs, root: root) }
    }

    @Test func search() async throws {
        try await withRemote { fs, root in try await FileOperationScenario.search(fs, root: root) }
    }
}
