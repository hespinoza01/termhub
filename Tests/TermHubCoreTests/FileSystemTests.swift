import Foundation
import Testing
@testable import TermHubCore

@Suite struct LocalFileSystemTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    @Test func listsWithHiddenSymlinksAndDirectoriesFirst() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("zeta"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("a10.txt"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("a2.txt"))
        try Data().write(to: dir.appendingPathComponent(".oculto"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("link-dir").path, withDestinationPath: "zeta")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("link-roto").path, withDestinationPath: "nada")

        let entries = try await LocalFileSystem().list(dir.path)
        #expect(entries.map(\.name) == ["link-dir", "zeta", ".oculto", "a2.txt", "a10.txt", "link-roto"])
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        #expect(byName["link-dir"]?.kind == .directory && byName["link-dir"]?.isSymlink == true)
        #expect(byName["link-roto"]?.kind == .other)
        #expect(byName[".oculto"]?.isHidden == true)
        #expect(byName["a2.txt"]?.path == dir.appendingPathComponent("a2.txt").path)
        #expect(byName["a2.txt"]?.size == 1)
    }

    @Test func listReportsMissingAndNonDirectory() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("f")
        try Data().write(to: file)
        await #expect(throws: FileSystemError.notFound(dir.path + "/no")) {
            try await LocalFileSystem().list(dir.path + "/no")
        }
        await #expect(throws: FileSystemError.notADirectory(file.path)) {
            try await LocalFileSystem().list(file.path)
        }
    }

    @Test func writeKeepsPermissionsAndDetectsConflicts() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("conf")
        try Data("v1".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let fs = LocalFileSystem()
        let original = try await fs.read(file.path, limit: 100)

        try await fs.write(Data("v2".utf8), to: file.path, replacing: original)
        #expect(try Data(contentsOf: file) == Data("v2".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o640)

        // Otro proceso lo cambió: no se pisa sin confirmar.
        await #expect(throws: FileSystemError.modifiedSinceOpened) {
            try await fs.write(Data("v3".utf8), to: file.path, replacing: original)
        }
        try await fs.write(Data("v3".utf8), to: file.path, replacing: nil)
        #expect(try Data(contentsOf: file) == Data("v3".utf8))
    }

    @Test func writeKeepsPrivateModeAndLeavesNoTemporary() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".env")
        try Data("SECRET=1".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        try await LocalFileSystem().write(Data("SECRET=2".utf8), to: file.path, replacing: nil)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [".env"])
    }

    @Test func writeThroughSymlinkKeepsTheLink() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("real")
        let link = dir.appendingPathComponent("link")
        try Data("a".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")

        try await LocalFileSystem().write(Data("b".utf8), to: link.path, replacing: Data("a".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "real")
        #expect(try Data(contentsOf: target) == Data("b".utf8))
    }

    @Test func readEnforcesLimit() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("big")
        try Data(repeating: 65, count: 10).write(to: file)
        await #expect(throws: FileSystemError.tooLarge(10)) { try await LocalFileSystem().read(file.path, limit: 9) }
        #expect(try await LocalFileSystem().read(file.path, limit: 10).count == 10)
    }
}

@Suite struct RemoteListingTests {
    @Test func parsesGNUAndBSDStatWithSymlinks() {
        let output = """
            regular file|9|1793735740|640|a b.txt
            directory|4096|1793735535|755|d [1]
            symbolic link|4|1793735368|777|dirlink
            symbolic link|7|1793735368|777|filelink
            regular empty file|0|1793735535|644|sp  two
            regular file|3|1793735368|644|ñandú.txt
            regular file|2|1793735368|644|pipe|en|nombre
            Directory|64|1704153600|755|bsd-dir
            Regular File|10|1704153600|4755|bsd-file
            fifo|0|1704153600|644|cola
            basura sin formato
            --
            dirlink
            """
        let entries = RemoteFileSystem.parseListing(output, directory: "/tmp/th test")
        #expect(entries.map(\.name) == ["a b.txt", "d [1]", "dirlink", "filelink", "sp  two", "ñandú.txt",
                                         "pipe|en|nombre", "bsd-dir", "bsd-file", "cola"])
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        #expect(byName["a b.txt"]?.path == "/tmp/th test/a b.txt")
        #expect(byName["a b.txt"]?.permissions == 0o640 && byName["a b.txt"]?.size == 9)
        #expect(byName["a b.txt"]?.modified == Date(timeIntervalSince1970: 1_793_735_740))
        #expect(byName["dirlink"]?.kind == .directory && byName["dirlink"]?.isSymlink == true)
        #expect(byName["filelink"]?.kind == .file && byName["filelink"]?.isSymlink == true)
        #expect(byName["bsd-dir"]?.kind == .directory)
        #expect(byName["bsd-file"]?.permissions == 0o4755)
        #expect(byName["cola"]?.kind == .other)
    }

    @Test func listingAtRootAndEmpty() {
        #expect(RemoteFileSystem.parseListing("directory|4096|0|755|etc\n--\n", directory: "/").map(\.path) == ["/etc"])
        #expect(RemoteFileSystem.parseListing("--\n", directory: "/x").isEmpty)
        #expect(RemoteFileSystem.parseListing("", directory: "/x").isEmpty)
    }

    @Test func rejectsControlCharacters() {
        // Un nombre remoto con salto de línea no debe llegar a un comando.
        #expect(!RemoteFileSystem.isCommandSafe("/tmp/a\n; rm -rf ~"))
        #expect(!RemoteFileSystem.isCommandSafe("/tmp/a\rb"))
        #expect(!RemoteFileSystem.isCommandSafe("/tmp/a\u{0}b"))
        #expect(!RemoteFileSystem.isCommandSafe("/tmp/\u{1B}[31m"))
        #expect(RemoteFileSystem.isCommandSafe("/tmp/ñandú q\"uo*te $(x) `y`"))
    }

    /// Corre `command` como lo haría el shell de login remoto (`<shell> -c`) y quita lo
    /// anterior a la marca, igual que `run`.
    private func remote(_ script: String, shell: String = "/bin/sh", input: Data = Data()) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Un rc ruidoso: lo que imprima antes de la marca no debe llegar al contenido.
        process.arguments = ["-c", "echo motd ruidoso; " + RemoteFileSystem.remoteCommand(script)]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let marker = out.range(of: RemoteFileSystem.outputMarker) else { return (process.terminationStatus, "") }
        return (process.terminationStatus, String(decoding: out[marker.upperBound...], as: UTF8.self))
    }

    private func makeTree() throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rfs \(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        // Comillas, `$`, `\` al final y `|`: nada de eso puede romper el quoting.
        let file = dir.appendingPathComponent("it's \"x\" $y|z\\")
        try Data("hola".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("link").path, withDestinationPath: "sub")
        return (dir, file)
    }

    /// Los scripts corren con `/bin/sh` local (rama BSD de `stat`): la misma sintaxis que el servidor.
    @Test func scriptsRunUnderPOSIXShell() throws {
        let (dir, file) = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (status, listing) = try remote(RemoteFileSystem.listScript(dir.path))
        #expect(status == 0)
        let entries = RemoteFileSystem.parseListing(listing, directory: dir.path)
        #expect(Set(entries.map(\.name)) == [file.lastPathComponent, "sub", "link"])
        #expect(entries.first { $0.name == "link" }?.kind == .directory)
        #expect(entries.first { $0.name == file.lastPathComponent }?.permissions == 0o600)

        #expect(try remote(RemoteFileSystem.listScript(file.path)).0 == RemoteFileSystem.Exit.notADirectory)
        #expect(try remote(RemoteFileSystem.listScript(dir.path + "/no")).0 == RemoteFileSystem.Exit.notFound)
        #expect(try remote(RemoteFileSystem.readScript(file.path, limit: 100)) == (0, "hola"))
        #expect(try remote(RemoteFileSystem.readScript(file.path, limit: 3)).0 == RemoteFileSystem.Exit.tooLarge)
        #expect(try remote(RemoteFileSystem.readScript(dir.path, limit: 3)).0 == RemoteFileSystem.Exit.isDirectory)

        #expect(try remote(RemoteFileSystem.writeScript(file.path, size: 4), input: Data("chau".utf8)).0 == 0)
        #expect(try String(contentsOf: file, encoding: .utf8) == "chau")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == [file.lastPathComponent, "sub", "link"])
    }

    @Test func truncatedUploadKeepsOriginal() throws {
        let (dir, file) = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Se esperaban 100 bytes y llegaron 3 (conexión cortada): el original queda intacto.
        #expect(try remote(RemoteFileSystem.writeScript(file.path, size: 100), input: Data("cor".utf8)).0
            == RemoteFileSystem.Exit.incomplete)
        #expect(try String(contentsOf: file, encoding: .utf8) == "hola")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == [file.lastPathComponent, "sub", "link"])
    }

    @Test func writeThroughSymlinkKeepsLink() throws {
        let (dir, file) = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("al-archivo")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.lastPathComponent)
        #expect(try remote(RemoteFileSystem.writeScript(link.path, size: 5), input: Data("nuevo".utf8)).0 == 0)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.lastPathComponent)
        #expect(try String(contentsOf: file, encoding: .utf8) == "nuevo")
    }

    /// El comando externo lo interpreta el shell de login del servidor, no siempre POSIX.
    @Test(arguments: ["/bin/sh", "/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish", "/bin/csh"])
    func remoteCommandSurvivesLoginShells(_ shell: String) throws {
        guard FileManager.default.isExecutableFile(atPath: shell) else { return }
        let (dir, file) = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try remote(RemoteFileSystem.readScript(file.path, limit: 100), shell: shell) == (0, "hola"))
    }
}

@Suite struct PathHelpersTests {
    @Test func escapesLikeGhostty() {
        #expect(ShellEscape.escape("/Users/h/Mis Documentos/a(1).txt") == "/Users/h/Mis\\ Documentos/a\\(1\\).txt")
        #expect(ShellEscape.escape("it's \"x\" $HOME & *") == "it\\'s\\ \\\"x\\\"\\ \\$HOME\\ \\&\\ \\*")
        #expect(ShellEscape.escape("~/ñandú") == "~/ñandú")
        #expect(ShellEscape.escape(paths: ["/a b", "/c"]) == "/a\\ b /c")
        // Con caracteres de control no basta `\`: el salto de línea ejecutaría lo que sigue.
        #expect(ShellEscape.escape("/tmp/a\nrm -rf ~") == "$'/tmp/a\\012rm -rf ~'")
        #expect(ShellEscape.escape("ñ\t'x'\u{1B}") == "$'ñ\\011\\047x\\047\\033'")
    }

    @Test func relativePaths() {
        #expect(FilePaths.relative("/Users/h/Docs/a.txt", to: "/Users/h") == "Docs/a.txt")
        #expect(FilePaths.relative("/Users/h", to: "/Users/h") == ".")
        #expect(FilePaths.relative("/etc/hosts", to: "/Users/h") == "../../etc/hosts")
        #expect(FilePaths.relative("/Users/h/x y/z", to: "/Users/h/x y/") == "z")
        // `~` no es una ruta absoluta: se devuelve tal cual.
        #expect(FilePaths.relative("~/a", to: "/Users/h") == "~/a")
        // Un nombre que empieza con `-` o `~` no debe leerse como opción o expandirse.
        #expect(FilePaths.relative("/home/u/-rf", to: "/home/u") == "./-rf")
        #expect(FilePaths.relative("/home/u/~x", to: "/home/u") == "./~x")
    }

    @Test func joinParentAndNormalize() {
        #expect(FilePaths.join("/", "etc") == "/etc")
        #expect(FilePaths.join("/etc", "hosts") == "/etc/hosts")
        #expect(FilePaths.parent("/etc/hosts") == "/etc")
        #expect(FilePaths.parent("/etc") == "/")
        #expect(FilePaths.parent("/") == "/")
        #expect(FilePaths.normalized("/a/./b/../c//") == "/a/c")
        #expect(FilePaths.normalized("/../../x") == "/x")
    }
}
