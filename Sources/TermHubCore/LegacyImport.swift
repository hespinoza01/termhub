import Foundation
import GRDB

/// Migración única desde el formato anterior: `library.json` (grupos y SO) y
/// `~/.ssh/termhub.conf` (hosts). Después de correr, la BD es la fuente de verdad.
public enum LegacyImport {
    static let doneKey = "legacy_import"

    public struct Outcome: Equatable, Sendable {
        /// `false` si ya se había migrado antes.
        public var ran: Bool
        public var hosts = 0
        public var groups = 0
        /// Hosts de `termhub.conf` omitidos por inválidos o repetidos (siguen en `.premigration`).
        public var skippedHosts: [String] = []
        /// `library.json` ilegible que se apartó como `.corrupt-<fecha>`.
        public var quarantinedLibrary: URL?
        /// No se pudo apartar `library.json` (`.migrated` o `.corrupt-<fecha>`); ya no se vuelve a leer igual.
        public var renameError: String?
    }

    /// Lanza sin escribir nada (ni en la BD ni en disco) si algún archivo existe
    /// pero no se puede leer. Un `library.json` corrupto se migra vacío y se aparta
    /// solo después del commit.
    public static func run(database: TermHubDatabase, libraryURL: URL, sshDirectory: URL,
                           now: Date = Date()) throws -> Outcome {
        let alreadyDone = try database.writer.read { db in try TermHubDatabase.meta(db, doneKey) != nil }
        if alreadyDone { return Outcome(ran: false) }

        let (library, isLibraryCorrupt) = try readLibrary(at: libraryURL)
        let file = ManagedHostsFile(sshDirectory: sshDirectory)
        let (hosts, skipped) = importable(try file.load())
        // Metadatos de un host omitido quedarían colgados de un alias que no existe,
        // salvo que ese alias también sea un host de ~/.ssh/config.
        let external = SSHConfigParser.load(from: sshDirectory.appendingPathComponent("config"),
                                            sshDirectory: sshDirectory, skipping: [file.fileURL])
        let droppedAliases = Set(skipped).subtracting(hosts.map(\.alias)).subtracting(external.map(\.alias))

        let ran = try database.writer.write { db -> Bool in
            // Otra instancia pudo migrar entre la lectura de arriba y esta transacción.
            guard try TermHubDatabase.meta(db, doneKey) == nil else { return false }
            // A partir de aquí termhub.conf se regenera desde la BD: lo que `parse` no
            // entiende (opciones agregadas a mano) solo sobrevive en esta copia. Dentro
            // de la transacción, para que cada intento fallido la refresque y una
            // instancia que llega tarde no copie el archivo ya regenerado.
            try copyForRollback(file)
            for group in library.groups {
                try TermHubDatabase.insertGroup(db, group, now: now)
            }
            let groupIDs = Set(library.groups.map(\.id))
            for (alias, var metadata) in library.hosts where !droppedAliases.contains(alias) {
                // Un grupo que ya no existe no puede romper la llave foránea.
                if let id = metadata.groupID, !groupIDs.contains(id) { metadata.groupID = nil }
                try TermHubDatabase.setMetadata(db, metadata, for: alias, now: now)
            }
            for host in hosts {
                try TermHubDatabase.upsertHost(db, host, replacing: nil, externalAliases: [], now: now)
            }
            try TermHubDatabase.setMeta(db, doneKey, TermHubDatabase.timestamp(now))
            return true
        }
        guard ran else { return Outcome(ran: false) }

        var outcome = Outcome(ran: true, hosts: hosts.count, groups: library.groups.count, skippedHosts: skipped)
        // Solo después del commit: si la transacción falla, library.json queda intacto.
        // Corrupto o no, ya no se vuelve a leer: se aparta con un nombre que lo diga.
        if FileManager.default.fileExists(atPath: libraryURL.path) {
            do {
                if isLibraryCorrupt {
                    outcome.quarantinedLibrary = try Library.quarantine(libraryURL, now: now)
                } else {
                    let target = libraryURL.deletingLastPathComponent()
                        .appendingPathComponent("\(libraryURL.lastPathComponent).migrated")
                    if FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.removeItem(at: target)
                    }
                    try FileManager.default.moveItem(at: libraryURL, to: target)
                }
            } catch {
                outcome.renameError = error.localizedDescription
            }
        }
        return outcome
    }

    /// Copia `termhub.conf` (con sus permisos) a `.premigration`, reemplazando la de un intento anterior.
    static func copyForRollback(_ file: ManagedHostsFile) throws {
        guard FileManager.default.fileExists(atPath: file.fileURL.path) else { return }
        // Copia nueva primero y reemplazo después: si falla, la copia anterior sigue ahí.
        let staging = file.premigrationURL.appendingPathExtension("tmp")
        if FileManager.default.fileExists(atPath: staging.path) {
            try FileManager.default.removeItem(at: staging)
        }
        try FileManager.default.copyItem(at: file.fileURL, to: staging)
        if FileManager.default.fileExists(atPath: file.premigrationURL.path) {
            _ = try FileManager.default.replaceItemAt(file.premigrationURL, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: file.premigrationURL)
        }
    }

    /// Lanza si el archivo existe pero no se puede leer; un JSON corrupto no lanza.
    static func readLibrary(at url: URL) throws -> (library: Library, isCorrupt: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (Library(), false) }
        let data = try Data(contentsOf: url)
        guard let library = try? JSONDecoder().decode(Library.self, from: data) else { return (Library(), true) }
        return (library, false)
    }

    /// Hosts válidos y sin alias repetido (gana el primero, como en ssh); el resto se omite.
    static func importable(_ hosts: [ManagedHost]) -> (hosts: [ManagedHost], skipped: [String]) {
        var seen = Set<String>()
        var valid: [ManagedHost] = []
        var skipped: [String] = []
        for host in hosts {
            if (try? host.validate()) != nil, seen.insert(host.alias).inserted {
                valid.append(host)
            } else {
                skipped.append(host.alias)
            }
        }
        return (valid, skipped)
    }
}
