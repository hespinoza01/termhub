import Foundation
import GRDB

/// Fuente de verdad de TermHub: hosts propios, grupos y metadatos.
///
/// El esquema es neutral a propósito (ver `docs/design/esquema-bd.md`): UUID y
/// fechas ISO-8601 como TEXT, booleanos 0/1. Una versión de la app en otra
/// plataforma debe poder leer este archivo con cualquier driver de SQLite.
public final class TermHubDatabase: Sendable {
    public enum Failure: Error, Equatable {
        /// El alias ya lo usa otro host vivo de la BD o un host de `~/.ssh/config`.
        case duplicateAlias(String)
        /// El grupo no existe o ya se borró.
        case unknownGroup(UUID)
    }

    let writer: any DatabaseWriter

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// Abre (o crea) la BD en disco, en modo WAL. Si hay migraciones pendientes sobre
    /// una BD con datos, antes guarda una copia (ver `backupBeforeMigrating`).
    public static func open(at url: URL) throws -> TermHubDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try backupBeforeMigrating(pool, at: url)
        return try TermHubDatabase(writer: pool)
    }

    /// GRDB no tiene `down()`: volver atrás es restaurar esta copia. Se toma con la API
    /// de backup de SQLite (consistente aunque haya WAL) como
    /// `termhub.sqlite.<última versión aplicada>-<fecha>.bak`. Se escribe en un `.tmp`
    /// creado 0600 y se renombra al final: un fallo a mitad no deja una copia truncada
    /// que parezca buena, ni una legible por otros usuarios.
    static func backupBeforeMigrating(_ pool: DatabasePool, at url: URL, now: Date = Date()) throws {
        let applied = try pool.read { db in try migrator.appliedMigrations(db) }
        guard let current = applied.last, try !pool.read({ db in try migrator.hasCompletedMigrations(db) }) else { return }
        let stamp = now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateSeparator(.omitted).timeSeparator(.omitted))
        let backup = url.appendingPathExtension("\(current)-\(stamp).bak")
        let temporary = backup.appendingPathExtension("tmp")
        let fm = FileManager.default
        try? fm.removeItem(at: temporary)
        guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        do {
            let destination = try DatabaseQueue(path: temporary.path)
            try pool.backup(to: destination)
            try destination.close()
            try fm.moveItem(at: temporary, to: backup)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// BD en memoria, para tests.
    public static func inMemory() throws -> TermHubDatabase {
        try TermHubDatabase(writer: DatabaseQueue(configuration: configuration))
    }

    private static var configuration: Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        return config
    }

    // MARK: - Esquema

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE host_group (
                    id         TEXT PRIMARY KEY NOT NULL,
                    name       TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    deleted_at TEXT
                );
                CREATE TABLE host (
                    id                  TEXT PRIMARY KEY NOT NULL,
                    alias               TEXT NOT NULL,
                    host_name           TEXT NOT NULL,
                    user                TEXT,
                    port                INTEGER CHECK (port BETWEEN 1 AND 65535),
                    use_bitwarden_agent INTEGER NOT NULL CHECK (use_bitwarden_agent IN (0, 1)),
                    created_at          TEXT NOT NULL,
                    updated_at          TEXT NOT NULL,
                    deleted_at          TEXT
                );
                CREATE UNIQUE INDEX host_alias_live ON host(alias) WHERE deleted_at IS NULL;
                CREATE TABLE host_metadata (
                    alias      TEXT PRIMARY KEY NOT NULL,
                    group_id   TEXT REFERENCES host_group(id),
                    os         TEXT,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE app_meta (
                    key   TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                );
                """)
        }
        // Identidad por host. Solo agrega columnas con default: las filas v1 quedan igual
        // de válidas, y una BD v2 se revierte a v1 restaurando el respaldo.
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                ALTER TABLE host ADD COLUMN identity_file TEXT;
                ALTER TABLE host ADD COLUMN identities_only INTEGER NOT NULL DEFAULT 0 CHECK (identities_only IN (0, 1));
                ALTER TABLE host ADD COLUMN password_auth INTEGER NOT NULL DEFAULT 0 CHECK (password_auth IN (0, 1));
                """)
        }
        // Agente SSH propio de TermHub. Igual que v2: una columna con default.
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                ALTER TABLE host ADD COLUMN use_termhub_agent INTEGER NOT NULL DEFAULT 0 CHECK (use_termhub_agent IN (0, 1));
                """)
        }
        return migrator
    }

    static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func newID() -> String {
        UUID().uuidString.lowercased()
    }

    // MARK: - Lectura

    /// Grupos, metadatos y hosts vivos, en orden de creación.
    public func snapshot() throws -> (library: Library, hosts: [ManagedHost]) {
        try writer.read { db in
            let groups = try Row.fetchAll(db, sql: """
                SELECT id, name FROM host_group WHERE deleted_at IS NULL ORDER BY created_at, rowid
                """).compactMap { row -> HostGroup? in
                guard let id = UUID(uuidString: row["id"]) else { return nil }
                return HostGroup(id: id, name: row["name"])
            }
            var metadata: [String: HostMetadata] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT alias, group_id, os FROM host_metadata") {
                let groupID: String? = row["group_id"]
                let os: String? = row["os"]
                metadata[row["alias"]] = HostMetadata(
                    groupID: groupID.flatMap(UUID.init(uuidString:)),
                    os: os.flatMap(HostOS.init(rawValue:)))
            }
            let hosts = try Row.fetchAll(db, sql: """
                SELECT alias, host_name, user, port, use_bitwarden_agent, identity_file, identities_only, password_auth,
                       use_termhub_agent
                FROM host WHERE deleted_at IS NULL ORDER BY created_at, rowid
                """).map { row in
                ManagedHost(
                    alias: row["alias"], hostName: row["host_name"], user: row["user"],
                    port: row["port"], useBitwardenAgent: row["use_bitwarden_agent"] == 1,
                    identityFile: row["identity_file"], identitiesOnly: row["identities_only"] == 1,
                    passwordAuth: row["password_auth"] == 1, useTermHubAgent: row["use_termhub_agent"] == 1)
            }
            return (Library(groups: groups, hosts: metadata), hosts)
        }
    }

    // MARK: - Hosts

    /// Crea o reemplaza (`originalAlias`) un host. Si cambia el alias, sus
    /// metadatos se mueven en la misma transacción. `externalAliases` son los
    /// hosts de `~/.ssh/config`, que no pueden repetirse.
    public func upsertHost(_ host: ManagedHost, replacing originalAlias: String?,
                           externalAliases: Set<String>, now: Date = Date()) throws {
        try host.validate()
        try writer.write { db in
            try Self.upsertHost(db, host, replacing: originalAlias, externalAliases: externalAliases, now: now)
        }
    }

    static func upsertHost(_ db: Database, _ host: ManagedHost, replacing originalAlias: String?,
                           externalAliases: Set<String>, now: Date) throws {
        if host.alias != originalAlias {
            let taken = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM host WHERE alias = ? AND deleted_at IS NULL)
                """, arguments: [host.alias]) ?? false
            if taken || externalAliases.contains(host.alias) { throw Failure.duplicateAlias(host.alias) }
        }
        let stamp = timestamp(now)
        let values: StatementArguments = [host.alias, host.hostName, host.user, host.port,
                                          host.useBitwardenAgent ? 1 : 0, host.identityFile,
                                          host.identitiesOnly ? 1 : 0, host.passwordAuth ? 1 : 0,
                                          host.useTermHubAgent ? 1 : 0, stamp]
        if let originalAlias {
            try db.execute(sql: """
                UPDATE host SET alias = ?, host_name = ?, user = ?, port = ?, use_bitwarden_agent = ?,
                                identity_file = ?, identities_only = ?, password_auth = ?, use_termhub_agent = ?,
                                updated_at = ?
                WHERE alias = ? AND deleted_at IS NULL
                """, arguments: values + [originalAlias])
        }
        if originalAlias == nil || db.changesCount == 0 {
            try db.execute(sql: """
                INSERT INTO host (alias, host_name, user, port, use_bitwarden_agent,
                                  identity_file, identities_only, password_auth, use_termhub_agent,
                                  updated_at, id, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: values + [newID(), stamp])
        }
        if let originalAlias, originalAlias != host.alias {
            try renameHostMetadata(db, from: originalAlias, to: host.alias, now: now)
        }
    }

    /// Borrado lógico: la fila queda con `deleted_at` para el sync futuro. Los
    /// metadatos se borran salvo con `keepMetadata` (el alias sigue en `~/.ssh/config`
    /// y vuelve a la lista con su grupo y SO).
    public func deleteHost(_ alias: String, keepMetadata: Bool = false, now: Date = Date()) throws {
        try writer.write { db in
            let stamp = Self.timestamp(now)
            try db.execute(sql: """
                UPDATE host SET deleted_at = ?, updated_at = ? WHERE alias = ? AND deleted_at IS NULL
                """, arguments: [stamp, stamp, alias])
            if !keepMetadata {
                try db.execute(sql: "DELETE FROM host_metadata WHERE alias = ?", arguments: [alias])
            }
        }
    }

    /// Los metadatos del alias viejo reemplazan a los del nuevo, si los había.
    static func renameHostMetadata(_ db: Database, from oldAlias: String, to newAlias: String, now: Date) throws {
        let hasOld = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM host_metadata WHERE alias = ?)",
                                       arguments: [oldAlias]) ?? false
        guard hasOld else { return }
        try db.execute(sql: "DELETE FROM host_metadata WHERE alias = ?", arguments: [newAlias])
        try db.execute(sql: "UPDATE host_metadata SET alias = ?, updated_at = ? WHERE alias = ?",
                       arguments: [newAlias, timestamp(now), oldAlias])
    }

    // MARK: - Grupos y metadatos

    public func createGroup(named name: String, now: Date = Date()) throws -> HostGroup {
        let group = HostGroup(name: name)
        try writer.write { db in try Self.insertGroup(db, group, now: now) }
        return group
    }

    static func insertGroup(_ db: Database, _ group: HostGroup, now: Date) throws {
        let stamp = timestamp(now)
        try db.execute(sql: """
            INSERT INTO host_group (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)
            """, arguments: [group.id.uuidString.lowercased(), group.name, stamp, stamp])
    }

    /// Borrado lógico del grupo; sus hosts quedan sin grupo.
    public func deleteGroup(_ id: UUID, now: Date = Date()) throws {
        try writer.write { db in
            let stamp = Self.timestamp(now)
            let key = id.uuidString.lowercased()
            try db.execute(sql: "UPDATE host_group SET deleted_at = ?, updated_at = ? WHERE id = ?",
                           arguments: [stamp, stamp, key])
            try db.execute(sql: "UPDATE host_metadata SET group_id = NULL, updated_at = ? WHERE group_id = ?",
                           arguments: [stamp, key])
        }
    }

    public func setMetadata(_ metadata: HostMetadata, for alias: String, now: Date = Date()) throws {
        try writer.write { db in try Self.setMetadata(db, metadata, for: alias, now: now) }
    }

    static func setMetadata(_ db: Database, _ metadata: HostMetadata, for alias: String, now: Date) throws {
        guard metadata != HostMetadata() else {
            try db.execute(sql: "DELETE FROM host_metadata WHERE alias = ?", arguments: [alias])
            return
        }
        if let groupID = metadata.groupID {
            let live = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM host_group WHERE id = ? AND deleted_at IS NULL)
                """, arguments: [groupID.uuidString.lowercased()]) ?? false
            if !live { throw Failure.unknownGroup(groupID) }
        }
        try db.execute(sql: """
            INSERT INTO host_metadata (alias, group_id, os, updated_at) VALUES (?, ?, ?, ?)
            ON CONFLICT(alias) DO UPDATE SET group_id = excluded.group_id, os = excluded.os,
                                             updated_at = excluded.updated_at
            """, arguments: [alias, metadata.groupID?.uuidString.lowercased(), metadata.os?.rawValue, timestamp(now)])
    }

    // MARK: - app_meta

    static func meta(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM app_meta WHERE key = ?", arguments: [key])
    }

    static func setMeta(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(sql: """
            INSERT INTO app_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """, arguments: [key, value])
    }
}
