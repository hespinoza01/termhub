import Foundation
import Testing
@testable import TermHubCore

@Suite struct LegacyImportTests {
    private struct Fixture {
        let dir: URL
        var libraryURL: URL { dir.appendingPathComponent("library.json") }
        var sshDirectory: URL { dir.appendingPathComponent("ssh") }
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("ssh"), withIntermediateDirectories: true)
        return Fixture(dir: dir)
    }

    @Test func importsLibraryAndManagedHostsThenRenamesJSON() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let group = HostGroup(name: "prod")
        try Library(groups: [group], hosts: [
            "web": HostMetadata(groupID: group.id, os: .ubuntu),
            "gone": HostMetadata(groupID: UUID(), os: nil),
        ]).save(to: fixture.libraryURL)
        let hosts = [ManagedHost(alias: "web", hostName: "10.0.0.1", user: "root", port: 22)]
        try ManagedHostsFile(sshDirectory: fixture.sshDirectory).save(hosts)

        let database = try TermHubDatabase.inMemory()
        let outcome = try LegacyImport.run(database: database, libraryURL: fixture.libraryURL,
                                           sshDirectory: fixture.sshDirectory)

        #expect(outcome == LegacyImport.Outcome(ran: true, hosts: 1, groups: 1))
        let snapshot = try database.snapshot()
        #expect(snapshot.hosts == hosts)
        #expect(snapshot.library.groups == [group])
        #expect(snapshot.library.hosts["web"] == HostMetadata(groupID: group.id, os: .ubuntu))
        // Grupo inexistente: se descarta la referencia en vez de romper la llave foránea.
        #expect(snapshot.library.hosts["gone"] == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.libraryURL.path))
        #expect(FileManager.default.fileExists(atPath: fixture.dir.appendingPathComponent("library.json.migrated").path))
    }

    @Test func keepsPremigrationCopyOfManagedFile() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let file = ManagedHostsFile(sshDirectory: fixture.sshDirectory)
        try file.save([ManagedHost(alias: "a", hostName: "h")])
        let original = try String(contentsOf: file.fileURL, encoding: .utf8) + "  ProxyJump bastion\n"
        try original.write(to: file.fileURL, atomically: true, encoding: .utf8)

        _ = try LegacyImport.run(database: TermHubDatabase.inMemory(), libraryURL: fixture.libraryURL,
                                 sshDirectory: fixture.sshDirectory)
        #expect(try String(contentsOf: file.premigrationURL, encoding: .utf8) == original)
    }

    @Test func corruptLibraryIsKeptWhenManagedFileIsUnreadable() throws {
        let fixture = try makeFixture()
        let file = ManagedHostsFile(sshDirectory: fixture.sshDirectory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.fileURL.path)
            try? FileManager.default.removeItem(at: fixture.dir)
        }
        try Data("{ roto".utf8).write(to: fixture.libraryURL)
        try file.save([ManagedHost(alias: "a", hostName: "h")])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.fileURL.path)

        #expect(throws: (any Error).self) {
            try LegacyImport.run(database: TermHubDatabase.inMemory(), libraryURL: fixture.libraryURL,
                                 sshDirectory: fixture.sshDirectory)
        }
        // Sin migración no se aparta nada: el siguiente arranque vuelve a intentarlo.
        #expect(try Data(contentsOf: fixture.libraryURL) == Data("{ roto".utf8))
    }

    @Test func corruptLibraryIsQuarantinedAfterCommit() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        try Data("{ roto".utf8).write(to: fixture.libraryURL)
        try ManagedHostsFile(sshDirectory: fixture.sshDirectory).save([ManagedHost(alias: "a", hostName: "h")])

        let database = try TermHubDatabase.inMemory()
        let outcome = try LegacyImport.run(database: database, libraryURL: fixture.libraryURL,
                                           sshDirectory: fixture.sshDirectory)
        #expect(outcome.hosts == 1)
        #expect(outcome.quarantinedLibrary?.lastPathComponent.hasPrefix("library.json.corrupt-") == true)
        #expect(!FileManager.default.fileExists(atPath: fixture.libraryURL.path))
    }

    @Test func skipsInvalidAndDuplicateHosts() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let text = """
            Host ok
              HostName 10.0.0.1
            Host sin-hostname
              User root
            Host ok
              HostName 10.0.0.2
            """
        try text.write(to: ManagedHostsFile(sshDirectory: fixture.sshDirectory).fileURL, atomically: true, encoding: .utf8)

        let database = try TermHubDatabase.inMemory()
        let outcome = try LegacyImport.run(database: database, libraryURL: fixture.libraryURL,
                                           sshDirectory: fixture.sshDirectory)
        #expect(outcome.skippedHosts == ["sin-hostname", "ok"])
        #expect(try database.snapshot().hosts == [ManagedHost(alias: "ok", hostName: "10.0.0.1", useBitwardenAgent: false)])
    }

    @Test func secondRunIsNoOp() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        try ManagedHostsFile(sshDirectory: fixture.sshDirectory).save([ManagedHost(alias: "a", hostName: "h")])
        let database = try TermHubDatabase.inMemory()

        _ = try LegacyImport.run(database: database, libraryURL: fixture.libraryURL, sshDirectory: fixture.sshDirectory)
        try ManagedHostsFile(sshDirectory: fixture.sshDirectory).save([ManagedHost(alias: "b", hostName: "h")])
        let second = try LegacyImport.run(database: database, libraryURL: fixture.libraryURL,
                                          sshDirectory: fixture.sshDirectory)

        #expect(second.ran == false)
        #expect(try database.snapshot().hosts.map(\.alias) == ["a"])
    }

    @Test func unreadableManagedFileAbortsWithoutWriting() throws {
        let fixture = try makeFixture()
        let file = ManagedHostsFile(sshDirectory: fixture.sshDirectory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.fileURL.path)
            try? FileManager.default.removeItem(at: fixture.dir)
        }
        try Library(groups: [HostGroup(name: "g")]).save(to: fixture.libraryURL)
        try file.save([ManagedHost(alias: "a", hostName: "h")])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.fileURL.path)

        let database = try TermHubDatabase.inMemory()
        #expect(throws: (any Error).self) {
            try LegacyImport.run(database: database, libraryURL: fixture.libraryURL, sshDirectory: fixture.sshDirectory)
        }
        let snapshot = try database.snapshot()
        #expect(snapshot.hosts.isEmpty && snapshot.library.groups.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.libraryURL.path))
        // Sin marca: el siguiente arranque reintenta.
        let marked = try database.writer.read { db in try TermHubDatabase.meta(db, LegacyImport.doneKey) }
        #expect(marked == nil)
    }
}
