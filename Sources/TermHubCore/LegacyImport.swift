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
        /// `library.json` ilegible que se apartó como `.corrupt-<fecha>`.
        public var quarantinedLibrary: URL?
        /// No se pudo renombrar `library.json` a `.migrated`; ya no se vuelve a leer igual.
        public var renameError: String?
    }

    /// Lanza sin escribir nada en la BD si algún archivo existe pero no se puede leer.
    public static func run(database: TermHubDatabase, libraryURL: URL, sshDirectory: URL,
                           now: Date = Date()) throws -> Outcome {
        let alreadyDone = try database.writer.read { db in try TermHubDatabase.meta(db, doneKey) != nil }
        if alreadyDone { return Outcome(ran: false) }

        let (library, quarantined) = try Library.loadOrQuarantine(from: libraryURL, now: now)
        let file = ManagedHostsFile(sshDirectory: sshDirectory)
        let hosts = try file.load()
        for host in hosts { try host.validate() }
        // A partir de aquí termhub.conf se regenera desde la BD: lo que `parse` no
        // entiende (opciones agregadas a mano) solo sobrevive en esta copia.
        if FileManager.default.fileExists(atPath: file.fileURL.path),
           !FileManager.default.fileExists(atPath: file.premigrationURL.path) {
            try FileManager.default.copyItem(at: file.fileURL, to: file.premigrationURL)
        }

        try database.writer.write { db in
            for group in library.groups {
                try TermHubDatabase.insertGroup(db, group, now: now)
            }
            let groupIDs = Set(library.groups.map(\.id))
            for (alias, var metadata) in library.hosts {
                // Un grupo que ya no existe no puede romper la llave foránea.
                if let id = metadata.groupID, !groupIDs.contains(id) { metadata.groupID = nil }
                try TermHubDatabase.setMetadata(db, metadata, for: alias, now: now)
            }
            for host in hosts {
                try TermHubDatabase.upsertHost(db, host, replacing: nil, externalAliases: [], now: now)
            }
            try TermHubDatabase.setMeta(db, doneKey, TermHubDatabase.timestamp(now))
        }

        var outcome = Outcome(ran: true, hosts: hosts.count, groups: library.groups.count,
                              quarantinedLibrary: quarantined)
        // Solo después del commit: si la transacción falla, library.json queda intacto.
        if FileManager.default.fileExists(atPath: libraryURL.path) {
            let target = libraryURL.deletingLastPathComponent()
                .appendingPathComponent("\(libraryURL.lastPathComponent).migrated")
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: libraryURL, to: target)
            } catch {
                outcome.renameError = error.localizedDescription
            }
        }
        return outcome
    }
}
