import Foundation
import Testing
@testable import TermHubCore

@Suite struct HostCatalogTests {
    private struct Fixture {
        let dir: URL
        let database: TermHubDatabase
        var libraryURL: URL { dir.appendingPathComponent("library.json") }
        var sshDirectory: URL { dir.appendingPathComponent("ssh") }
        var configURL: URL { sshDirectory.appendingPathComponent("config") }
        var managedFile: ManagedHostsFile { ManagedHostsFile(sshDirectory: sshDirectory) }

        func catalog() -> HostCatalog {
            HostCatalog(openDatabase: { database }, libraryURL: libraryURL, sshDirectory: sshDirectory)
        }

        func writeConfig(_ text: String) throws {
            try text.write(to: configURL, atomically: true, encoding: .utf8)
        }
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("ssh"), withIntermediateDirectories: true)
        return Fixture(dir: dir, database: try TermHubDatabase.inMemory())
    }

    @Test func unavailableDatabaseBlocksWrites() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        struct Broken: Error {}
        let catalog = HostCatalog(openDatabase: { throw Broken() }, libraryURL: fixture.libraryURL,
                                  sshDirectory: fixture.sshDirectory)

        #expect(catalog.takeWarnings()?.contains("No se pudo abrir o migrar") == true)
        #expect(catalog.saveHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil) == HostCatalog.databaseUnavailable)
        #expect(catalog.createGroup(named: "g").error == HostCatalog.databaseUnavailable)
        #expect(!FileManager.default.fileExists(atPath: fixture.managedFile.fileURL.path))
    }

    @Test func freshStartLeavesSSHDirectoryUntouched() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()

        #expect(catalog.takeWarnings() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.sshDirectory.path).isEmpty)
    }

    @Test func saveStoresInDatabaseAndExports() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()
        let host = ManagedHost(alias: "web", hostName: "10.0.0.1", user: "root")

        #expect(catalog.saveHost(host, replacing: nil) == nil)
        #expect(catalog.managedHosts == [host])
        #expect(try fixture.database.snapshot().hosts == [host])
        #expect(try fixture.managedFile.load() == [host])
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8).hasPrefix("Include termhub.conf"))
        #expect(catalog.takeWarnings() == nil)
    }

    @Test func saveReportsValidationAndDuplicates() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()

        #expect(catalog.saveHost(ManagedHost(alias: "a b", hostName: "h"), replacing: nil)?.hasPrefix("Alias inválido") == true)
        #expect(catalog.saveHost(ManagedHost(alias: "a", hostName: "h", port: 0), replacing: nil) == "Puerto inválido (1-65535).")
        #expect(catalog.saveHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil) == nil)
        #expect(catalog.saveHost(ManagedHost(alias: "a", hostName: "x"), replacing: nil) == "Ya existe un host a.")
    }

    @Test func externalAliasesAreReadAtSaveTime() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()
        // Aparece en ~/.ssh/config después de arrancar: no hay recarga de por medio.
        try fixture.writeConfig("Host nuevo\n  HostName 1.2.3.4\n")

        #expect(catalog.saveHost(ManagedHost(alias: "nuevo", hostName: "h"), replacing: nil) == "Ya existe un host nuevo.")
        #expect(catalog.saveHost(ManagedHost(alias: "nuevo", hostName: "h"), replacing: nil, importing: "nuevo") == nil)
    }

    @Test func deletingImportedHostKeepsItsMetadata() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        try fixture.writeConfig("Host srv\n  HostName 1.2.3.4\n")
        let catalog = fixture.catalog()
        let group = try #require(catalog.createGroup(named: "prod").id)
        #expect(catalog.saveHost(ManagedHost(alias: "srv", hostName: "h"), replacing: nil, importing: "srv") == nil)
        #expect(catalog.saveHost(ManagedHost(alias: "solo", hostName: "h"), replacing: nil) == nil)
        #expect(catalog.assign("srv", to: group) == nil)
        #expect(catalog.assign("solo", to: group) == nil)

        #expect(catalog.deleteHost("srv") == nil)
        #expect(catalog.deleteHost("solo") == nil)
        #expect(catalog.managedHosts.isEmpty)
        #expect(catalog.library.metadata(for: "srv").groupID == group)
        #expect(catalog.library.hosts["solo"] == nil)
        #expect(try fixture.managedFile.load().isEmpty)
    }

    @Test func visibleHostsPreferDatabaseOverSSHConfig() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()
        #expect(catalog.saveHost(ManagedHost(alias: "web", hostName: "10.0.0.1"), replacing: nil) == nil)

        let visible = catalog.visibleHosts(adding: [
            SSHHost(alias: "web", hostName: "viejo"), SSHHost(alias: "db", hostName: "db"), SSHHost(alias: "-x"),
        ])
        #expect(visible.map(\.alias) == ["web", "db"])
        #expect(visible.first?.hostName == "10.0.0.1")
    }

    @Test func assignAndSetOSWithSoftDeletedGroup() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = fixture.catalog()
        let group = try #require(catalog.createGroup(named: "g").id)
        #expect(catalog.assign("a", to: group) == nil)
        // Grupo borrado sin desasignar (p. ej. por otro cliente del sync): la metadata lo sigue apuntando.
        try fixture.database.writer.write { db in
            try db.execute(sql: "UPDATE host_group SET deleted_at = '2026-01-01T00:00:00.000Z'")
        }
        #expect(catalog.assign("b", to: group) == "Ese grupo ya no existe.")
        #expect(catalog.library.groups.isEmpty)
        // Cambiar el SO no se bloquea por el grupo colgado: se suelta.
        #expect(catalog.setOS(.debian, for: "a") == nil)
        #expect(catalog.library.metadata(for: "a") == HostMetadata(groupID: nil, os: .debian))
    }

    @Test func migrationWarningsAreReportedOnce() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        try "Host ok\n  HostName 1.2.3.4\nHost roto\n  User x\n"
            .write(to: fixture.managedFile.fileURL, atomically: true, encoding: .utf8)
        let catalog = fixture.catalog()

        #expect(catalog.managedHosts.map(\.alias) == ["ok"])
        #expect(catalog.takeWarnings()?.contains("no migrados (siguen en termhub.conf.premigration): roto.") == true)
        #expect(catalog.takeWarnings() == nil)
        // Arranque con termhub.conf existente: se regenera desde la BD.
        #expect(try fixture.managedFile.load().map(\.alias) == ["ok"])
    }

    @Test(.enabled(if: getuid() != 0, "root escribe en directorios sin permisos"))
    func exportFailureKeepsHostAndWarns() throws {
        let fixture = try makeFixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.sshDirectory.path)
            try? FileManager.default.removeItem(at: fixture.dir)
        }
        let catalog = fixture.catalog()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.sshDirectory.path)

        #expect(catalog.saveHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil) == nil)
        #expect(catalog.managedHosts.map(\.alias) == ["a"])
        #expect(catalog.takeWarnings()?.contains("no se pudo actualizar ~/.ssh/termhub.conf") == true)
    }
}
