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
        config.prepareDatabase { db in db.add(function: foldFunction) }
        return config
    }

    /// `th_fold(texto)`: sin mayúsculas ni acentos, para buscar en español (el `LIKE` de
    /// SQLite solo ignora mayúsculas ASCII). Solo para consultas, nunca en el esquema: otro
    /// cliente no la tiene.
    static let foldFunction = DatabaseFunction("th_fold", argumentCount: 1, pure: true) { values in
        String.fromDatabaseValue(values[0]).map(fold)
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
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
        // Túneles (Port Forwarding). Solo una tabla nueva: las tablas v3 no cambian, y una
        // BD v4 se revierte a v3 restaurando el respaldo (o ignorando la tabla).
        // `host_alias` y no `host.id`: los hosts de ~/.ssh/config no tienen fila en `host`.
        migrator.registerMigration("v4") { db in
            try db.execute(sql: """
                CREATE TABLE port_forward (
                    id           TEXT PRIMARY KEY NOT NULL,
                    name         TEXT NOT NULL DEFAULT '',
                    host_alias   TEXT NOT NULL,
                    kind         TEXT NOT NULL CHECK (kind IN ('local', 'remote', 'dynamic')),
                    bind_address TEXT NOT NULL DEFAULT '127.0.0.1',
                    listen_port  INTEGER NOT NULL CHECK (listen_port BETWEEN 1 AND 65535),
                    target_host  TEXT,
                    target_port  INTEGER CHECK (target_port BETWEEN 1 AND 65535),
                    auto_start   INTEGER NOT NULL DEFAULT 0 CHECK (auto_start IN (0, 1)),
                    created_at   TEXT NOT NULL,
                    updated_at   TEXT NOT NULL,
                    deleted_at   TEXT,
                    CHECK ((kind = 'dynamic') = (target_host IS NULL AND target_port IS NULL)),
                    CHECK (kind = 'dynamic' OR (target_host IS NOT NULL AND target_port IS NOT NULL))
                );
                CREATE INDEX port_forward_host ON port_forward(host_alias) WHERE deleted_at IS NULL;
                """)
        }
        // Cuentas S3 / R2 / Spaces. Igual que v4: solo una tabla nueva, sin tocar las demás;
        // una BD v5 se revierte a v4 restaurando el respaldo (o ignorando la tabla). El
        // secret no está aquí: vive en el Keychain ("TermHub S3", cuenta = id).
        migrator.registerMigration("v5") { db in
            try db.execute(sql: """
                CREATE TABLE s3_account (
                    id            TEXT PRIMARY KEY NOT NULL,
                    name          TEXT NOT NULL,
                    provider      TEXT NOT NULL CHECK (provider IN ('aws', 'r2', 'spaces', 'custom')),
                    endpoint      TEXT NOT NULL,
                    region        TEXT NOT NULL,
                    access_key_id TEXT NOT NULL,
                    bucket        TEXT,
                    path_style    INTEGER NOT NULL DEFAULT 0 CHECK (path_style IN (0, 1)),
                    created_at    TEXT NOT NULL,
                    updated_at    TEXT NOT NULL,
                    deleted_at    TEXT
                );
                """)
        }
        // Dominio público opcional de la cuenta (URL pública de los objetos del bucket fijo).
        // Solo agrega una columna que acepta NULL: un build v5 la ignora; revertir = restaurar
        // el respaldo .bak o dejar la columna (no rompe nada).
        migrator.registerMigration("v6") { db in
            try db.execute(sql: "ALTER TABLE s3_account ADD COLUMN public_url TEXT")
        }
        // Registro de actividad (sección Logs). Solo una tabla nueva sin relación con las
        // demás: un build v6 la ignora; revertir = restaurar el respaldo .bak o ignorarla.
        // Nunca guarda secretos ni contenido de archivos (ver `ActivityLog`).
        migrator.registerMigration("v7") { db in
            try db.execute(sql: """
                CREATE TABLE activity_log (
                    id       INTEGER PRIMARY KEY,
                    at       TEXT NOT NULL,
                    category TEXT NOT NULL CHECK (category IN ('connection', 'transfer', 'tunnel', 'agent', 'files', 'git')),
                    level    TEXT NOT NULL CHECK (level IN ('info', 'warning', 'error')),
                    subject  TEXT,
                    message  TEXT NOT NULL,
                    detail   TEXT
                );
                CREATE INDEX activity_log_at ON activity_log(at);
                CREATE INDEX activity_log_category_at ON activity_log(category, at);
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
            try db.execute(sql: """
                UPDATE port_forward SET host_alias = ?, updated_at = ? WHERE host_alias = ? AND deleted_at IS NULL
                """, arguments: [host.alias, timestamp(now), originalAlias])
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

    // MARK: - Túneles

    /// Túneles vivos, en orden de creación. Una fila con valores que ya no valida
    /// (editada a mano) se omite en vez de romper la lista.
    public func portForwards() throws -> [PortForward] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, host_alias, kind, bind_address, listen_port, target_host, target_port, auto_start
                FROM port_forward WHERE deleted_at IS NULL ORDER BY created_at, rowid
                """).compactMap { row -> PortForward? in
                guard let id = UUID(uuidString: row["id"]), let kind = PortForward.Kind(rawValue: row["kind"]) else {
                    return nil
                }
                let forward = PortForward(id: id, name: row["name"], hostAlias: row["host_alias"], kind: kind,
                                          bindAddress: row["bind_address"], listenPort: row["listen_port"],
                                          targetHost: row["target_host"], targetPort: row["target_port"],
                                          autoStart: row["auto_start"] == 1)
                return (try? forward.validate()) != nil ? forward : nil
            }
        }
    }

    /// Crea o reemplaza el túnel con ese `id`.
    public func upsertPortForward(_ forward: PortForward, now: Date = Date()) throws {
        try forward.validate()
        try writer.write { db in
            let stamp = Self.timestamp(now)
            try db.execute(sql: """
                INSERT INTO port_forward (id, name, host_alias, kind, bind_address, listen_port, target_host,
                                          target_port, auto_start, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, host_alias = excluded.host_alias,
                    kind = excluded.kind, bind_address = excluded.bind_address, listen_port = excluded.listen_port,
                    target_host = excluded.target_host, target_port = excluded.target_port,
                    auto_start = excluded.auto_start, updated_at = excluded.updated_at, deleted_at = NULL
                """, arguments: [forward.id.uuidString.lowercased(), forward.name, forward.hostAlias, forward.kind.rawValue,
                                 forward.bindAddress, forward.listenPort, forward.targetHost, forward.targetPort,
                                 forward.autoStart ? 1 : 0, stamp, stamp])
        }
    }

    /// Borrado lógico, como los hosts.
    public func deletePortForward(_ id: UUID, now: Date = Date()) throws {
        try writer.write { db in
            let stamp = Self.timestamp(now)
            try db.execute(sql: """
                UPDATE port_forward SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL
                """, arguments: [stamp, stamp, id.uuidString.lowercased()])
        }
    }

    // MARK: - Cuentas S3

    /// Cuentas vivas, por nombre. Una fila que ya no valida (editada a mano) se omite.
    public func s3Accounts() throws -> [S3Account] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, provider, endpoint, region, access_key_id, bucket, path_style, public_url
                FROM s3_account WHERE deleted_at IS NULL ORDER BY name COLLATE NOCASE, created_at, rowid
                """).compactMap { row -> S3Account? in
                guard let id = UUID(uuidString: row["id"]),
                      let provider = S3Account.Provider(rawValue: row["provider"]) else { return nil }
                let account = S3Account(id: id, name: row["name"], provider: provider, endpoint: row["endpoint"],
                                        region: row["region"], accessKeyId: row["access_key_id"],
                                        bucket: row["bucket"], pathStyle: row["path_style"] == 1,
                                        publicURL: row["public_url"])
                return (try? account.validate()) != nil ? account : nil
            }
        }
    }

    /// Crea o reemplaza la cuenta con ese `id`.
    public func upsertS3Account(_ account: S3Account, now: Date = Date()) throws {
        try account.validate()
        try writer.write { db in
            let stamp = Self.timestamp(now)
            try db.execute(sql: """
                INSERT INTO s3_account (id, name, provider, endpoint, region, access_key_id, bucket, path_style,
                                        public_url, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, provider = excluded.provider,
                    endpoint = excluded.endpoint, region = excluded.region, access_key_id = excluded.access_key_id,
                    bucket = excluded.bucket, path_style = excluded.path_style, public_url = excluded.public_url,
                    updated_at = excluded.updated_at,
                    deleted_at = NULL
                """, arguments: [account.id.uuidString.lowercased(), account.name, account.provider.rawValue,
                                 account.endpoint, account.region, account.accessKeyId, account.bucket,
                                 account.pathStyle ? 1 : 0, account.publicURL, stamp, stamp])
        }
    }

    /// Borrado lógico. El secret del Keychain lo borra quien llama (`S3Credentials.delete`).
    public func deleteS3Account(_ id: UUID, now: Date = Date()) throws {
        try writer.write { db in
            let stamp = Self.timestamp(now)
            try db.execute(sql: """
                UPDATE s3_account SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL
                """, arguments: [stamp, stamp, id.uuidString.lowercased()])
        }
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
