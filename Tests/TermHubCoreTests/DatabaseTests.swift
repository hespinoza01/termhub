import Foundation
import GRDB
import Testing
@testable import TermHubCore

@Suite struct DatabaseTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func v1CreatesTablesAndPartialUniqueIndex() throws {
        let database = try TermHubDatabase.inMemory()
        let (tables, indexSQL) = try database.writer.read { db in
            (try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'grdb_%' AND name NOT LIKE 'sqlite_%' ORDER BY name"),
             try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'host_alias_live'"))
        }
        #expect(tables == ["activity_log", "app_meta", "host", "host_group", "host_metadata", "port_forward", "s3_account"])
        #expect(indexSQL?.contains("WHERE deleted_at IS NULL") == true)
    }

    @Test func upsertRoundTripsAllFields() throws {
        let database = try TermHubDatabase.inMemory()
        let hosts = [
            ManagedHost(alias: "web-1", hostName: "10.0.0.5", user: "root", port: 2222, useBitwardenAgent: true),
            ManagedHost(alias: "db", hostName: "db.example.com", useBitwardenAgent: false),
        ]
        for host in hosts { try database.upsertHost(host, replacing: nil, externalAliases: [], now: now) }
        #expect(try database.snapshot().hosts == hosts)
    }

    @Test func duplicateAliasRules() throws {
        let database = try TermHubDatabase.inMemory()
        try database.upsertHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil, externalAliases: [])

        #expect(throws: TermHubDatabase.Failure.duplicateAlias("a")) {
            try database.upsertHost(ManagedHost(alias: "a", hostName: "x"), replacing: nil, externalAliases: [])
        }
        #expect(throws: TermHubDatabase.Failure.duplicateAlias("ext")) {
            try database.upsertHost(ManagedHost(alias: "ext", hostName: "x"), replacing: nil, externalAliases: ["ext"])
        }
        // Editar sin renombrar no choca consigo mismo.
        try database.upsertHost(ManagedHost(alias: "a", hostName: "h2"), replacing: "a", externalAliases: [])

        try database.deleteHost("a")
        try database.upsertHost(ManagedHost(alias: "a", hostName: "nuevo"), replacing: nil, externalAliases: [])
        #expect(try database.snapshot().hosts.map(\.hostName) == ["nuevo"])
    }

    @Test func deleteIsSoftAndHiddenFromSnapshot() throws {
        let database = try TermHubDatabase.inMemory()
        try database.upsertHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil, externalAliases: [])
        try database.setMetadata(HostMetadata(os: .ubuntu), for: "a")
        try database.deleteHost("a", now: now)

        let snapshot = try database.snapshot()
        #expect(snapshot.hosts.isEmpty)
        // Sin keepMetadata, el grupo y SO se van con el host.
        #expect(snapshot.library.hosts["a"] == nil)
        let deletedAt = try database.writer.read { db in
            try String.fetchOne(db, sql: "SELECT deleted_at FROM host WHERE alias = 'a'")
        }
        #expect(deletedAt == TermHubDatabase.timestamp(now))
    }

    @Test func deleteCanKeepMetadataOfExternalAlias() throws {
        let database = try TermHubDatabase.inMemory()
        try database.upsertHost(ManagedHost(alias: "a", hostName: "h"), replacing: nil, externalAliases: [])
        try database.setMetadata(HostMetadata(os: .debian), for: "a")
        try database.deleteHost("a", keepMetadata: true)

        let snapshot = try database.snapshot()
        #expect(snapshot.hosts.isEmpty)
        #expect(snapshot.library.hosts["a"] == HostMetadata(os: .debian))
    }

    @Test func setMetadataRejectsDeletedGroup() throws {
        let database = try TermHubDatabase.inMemory()
        let group = try database.createGroup(named: "g")
        try database.deleteGroup(group.id)

        #expect(throws: TermHubDatabase.Failure.unknownGroup(group.id)) {
            try database.setMetadata(HostMetadata(groupID: group.id), for: "a")
        }
        let missing = UUID()
        #expect(throws: TermHubDatabase.Failure.unknownGroup(missing)) {
            try database.setMetadata(HostMetadata(groupID: missing), for: "a")
        }
        #expect(try database.snapshot().library.hosts["a"] == nil)
    }

    @Test func deleteGroupUnassignsHosts() throws {
        let database = try TermHubDatabase.inMemory()
        let group = try database.createGroup(named: "prod")
        try database.setMetadata(HostMetadata(groupID: group.id, os: .debian), for: "a")
        try database.deleteGroup(group.id)

        let library = try database.snapshot().library
        #expect(library.groups.isEmpty)
        #expect(library.hosts["a"] == HostMetadata(groupID: nil, os: .debian))
    }

    @Test func renameMovesMetadata() throws {
        let database = try TermHubDatabase.inMemory()
        let group = try database.createGroup(named: "g")
        try database.upsertHost(ManagedHost(alias: "old", hostName: "h"), replacing: nil, externalAliases: [])
        try database.setMetadata(HostMetadata(groupID: group.id, os: .alpine), for: "old")

        try database.upsertHost(ManagedHost(alias: "new", hostName: "h"), replacing: "old", externalAliases: [])
        let snapshot = try database.snapshot()
        #expect(snapshot.hosts.map(\.alias) == ["new"])
        #expect(snapshot.library.hosts["old"] == nil)
        #expect(snapshot.library.hosts["new"] == HostMetadata(groupID: group.id, os: .alpine))
    }

    @Test func storedValuesAreNeutral() throws {
        let database = try TermHubDatabase.inMemory()
        try database.upsertHost(ManagedHost(alias: "a", hostName: "h", useBitwardenAgent: true),
                                replacing: nil, externalAliases: [], now: now)
        let row = try database.writer.read { db in
            try Row.fetchOne(db, sql: """
                SELECT id, typeof(id) AS id_type, use_bitwarden_agent, typeof(use_bitwarden_agent) AS bool_type,
                       created_at FROM host
                """)
        }
        let id: String = try #require(row)["id"]
        #expect(row?["id_type"] == "text")
        #expect(id == id.lowercased() && UUID(uuidString: id) != nil)
        #expect(row?["bool_type"] == "integer")
        #expect(row?["use_bitwarden_agent"] == 1)
        #expect(row?["created_at"] == "2023-11-14T22:13:20.000Z")
    }
}
