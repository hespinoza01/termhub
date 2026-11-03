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

@Suite struct SFTPListingTests {
    private let now = ISO8601DateFormatter().date(from: "2026-11-03T12:00:00Z")!

    @Test func parsesListingWithSpacesSymlinksAndUTF8() {
        let lines = [
            "sftp> ls -la \"/tmp/th test\"",
            "drwxr-xr-x    ? root     root         4096 Nov  3 13:49 /tmp/th test/.",
            "drwxrwxrwt    ? root     root        69632 Nov  3 13:49 /tmp/th test/..",
            "-rw-r-----    ? root     root            5 Nov  3 13:49 /tmp/th test/a b.txt",
            "lrwxrwxrwx    ? root     root            4 Nov  3 13:49 /tmp/th test/dirlink",
            "-rw-r--r--    ? root     root            0 Nov  3 13:52 /tmp/th test/sp  two",
            "-rw-r--r--    ? root     root            3 Nov  3 13:49 /tmp/th test/ñandú.txt",
            "drwxr-xr-x    ? otelcol-agent otelcol-agent     4096 Aug 21 11:25 /tmp/th test/otel",
            "-rw-r--r--    ? root     root            0 Jan  1  2024 /tmp/th test/viejo.txt",
            "basura sin formato",
        ]
        let entries = RemoteFileSystem.parseListing(lines, directory: "/tmp/th test")
        #expect(entries.map(\.name) == ["a b.txt", "dirlink", "sp  two", "ñandú.txt", "otel", "viejo.txt"])
        #expect(entries[0].path == "/tmp/th test/a b.txt")
        #expect(entries[0].permissions == 0o640 && entries[0].size == 5 && entries[0].kind == .file)
        #expect(entries[1].isSymlink && entries[1].kind == .other)
        #expect(entries[4].kind == .directory)
    }

    @Test func parsesRootListing() {
        let entries = RemoteFileSystem.parseListing(["drwxr-xr-x    ? root root 4096 Oct 28 00:53 /etc"], directory: "/")
        #expect(entries.map(\.path) == ["/etc"])
    }

    @Test func parsesDatesWithAndWithoutYear() throws {
        let recent = try #require(RemoteFileSystem.parseDate(month: "Nov", day: "3", timeOrYear: "13:49", now: now))
        #expect(Calendar.current.component(.year, from: recent) == 2026)
        // "Dec 20" sin año, visto en noviembre: es del año pasado.
        let lastYear = try #require(RemoteFileSystem.parseDate(month: "Dec", day: "20", timeOrYear: "10:00", now: now))
        #expect(Calendar.current.component(.year, from: lastYear) == 2025)
        let old = try #require(RemoteFileSystem.parseDate(month: "Jan", day: "1", timeOrYear: "2024", now: now))
        #expect(Calendar.current.component(.year, from: old) == 2024)
        #expect(RemoteFileSystem.parseDate(month: "Foo", day: "1", timeOrYear: "2024", now: now) == nil)
    }

    @Test func parsesPermissionsWithSpecialBits() {
        #expect(RemoteFileSystem.parsePermissions("-rwxr-xr-x") == 0o755)
        #expect(RemoteFileSystem.parsePermissions("-rwsr-xr-x") == 0o4755)
        #expect(RemoteFileSystem.parsePermissions("drwxrwxrwt") == 0o1777)
        #expect(RemoteFileSystem.parsePermissions("-rw-r-S---") == 0o2640)
        #expect(RemoteFileSystem.parsePermissions("-rw?") == nil)
    }

    @Test func statDistinguishesFileAndDirectory() {
        let file = ["-rw-r--r--    ? root root 11 Oct 23  2025 /etc/hostname"]
        #expect(RemoteFileSystem.statEntry(file, path: "/etc/hostname")?.kind == .file)
        let dir = ["drwxr-xr-x    ? root root 4096 Oct 28 00:53 /etc/./.",
                   "drwxr-xr-x    ? root root 4096 Oct 28 00:53 /etc/.",
                   "-rw-r--r--    ? root root 11 Oct 23  2025 /etc/hostname"]
        #expect(RemoteFileSystem.statEntry(dir, path: "/etc")?.kind == .directory)
    }

    @Test func batchRejectsControlCharacters() {
        // Un nombre remoto con salto de línea podría colar `!cmd` (corre en la Mac).
        #expect(!RemoteFileSystem.isBatchSafe("get \"/tmp/a\"\n!open -a Calculator\n\""))
        #expect(!RemoteFileSystem.isBatchSafe("/tmp/a\rb"))
        #expect(!RemoteFileSystem.isBatchSafe("/tmp/a\u{0}b"))
        #expect(!RemoteFileSystem.isBatchSafe("/tmp/\u{1B}[31m"))
        #expect(RemoteFileSystem.isBatchSafe("get \"/tmp/ñandú q\\\"uo*te\""))
    }

    @Test func quotesForSFTPBatch() {
        #expect(RemoteFileSystem.quoted("/tmp/a b") == "\"/tmp/a b\"")
        #expect(RemoteFileSystem.quoted("/tmp/q\"uo*te") == "\"/tmp/q\\\"uo*te\"")
        #expect(RemoteFileSystem.quoted("/tmp/back\\slash") == "\"/tmp/back\\\\slash\"")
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
