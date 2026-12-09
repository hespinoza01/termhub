import Foundation

/// Hosts propios, grupos y metadatos de TermHub, sin UI: la BD como fuente de
/// verdad y `termhub.conf` como exportación. `SessionStore` lo publica a la vista.
///
/// Los métodos que escriben devuelven el error a mostrar (`nil` si salió bien).
/// Los avisos que no impiden guardar (export fallido, hosts no exportables) se
/// acumulan en `warnings` hasta que se leen con `takeWarnings()`.
public final class HostCatalog {
    public private(set) var library = Library()
    /// Hosts de la BD: los únicos que la app puede editar o borrar.
    public private(set) var managedHosts: [ManagedHost] = []
    private var warnings: [String] = []

    /// Fuente de verdad. `nil` si no abrió o la migración falló: en ese caso no
    /// se escribe nada, para no perder datos.
    private let database: TermHubDatabase?
    private let sshDirectory: URL
    private var managedFile: ManagedHostsFile { ManagedHostsFile(sshDirectory: sshDirectory) }

    /// `managedHosts` refleja la BD. Si la última lectura falló, no se exporta:
    /// una lista vacía o vieja vaciaría termhub.conf.
    private var isSnapshotCurrent = false

    static let databaseUnavailable = "La base de datos de TermHub no está disponible; no se guardan cambios."

    /// Abre la BD, corre la migración única y regenera termhub.conf si hace falta.
    public init(openDatabase: () throws -> TermHubDatabase, libraryURL: URL, sshDirectory: URL) {
        self.sshDirectory = sshDirectory
        do {
            let opened = try openDatabase()
            let outcome = try LegacyImport.run(database: opened, libraryURL: libraryURL, sshDirectory: sshDirectory)
            if let moved = outcome.quarantinedLibrary {
                warnings.append("library.json estaba dañado; se apartó como \(moved.lastPathComponent) y se empezó sin grupos.")
            } else if let renameError = outcome.renameError {
                warnings.append("Datos migrados, pero no se pudo renombrar library.json: \(renameError)")
            }
            if !outcome.skippedHosts.isEmpty {
                warnings.append("Hosts inválidos o repetidos no migrados (siguen en termhub.conf.premigration): "
                    + outcome.skippedHosts.joined(separator: ", ") + ".")
            }
            database = opened
        } catch {
            database = nil
            warnings.append("No se pudo abrir o migrar la base de datos de TermHub: \(error.localizedDescription). No se guardarán cambios.")
        }
        refresh()
        // Autorreparación: regenera termhub.conf, pero sin tocar ~/.ssh si nunca se usó.
        if isSnapshotCurrent, !managedHosts.isEmpty || FileManager.default.fileExists(atPath: managedFile.fileURL.path) {
            export()
        }
    }

    /// Avisos pendientes, unidos en un solo texto; los vacía.
    public func takeWarnings() -> String? {
        defer { warnings.removeAll() }
        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }

    // MARK: - Hosts

    /// Lista visible: hosts de la BD más los de `~/.ssh/config` (`parsed`) que no están en ella.
    public func visibleHosts(adding parsed: [SSHHost]) -> [SSHHost] {
        let own = Set(managedHosts.map(\.alias))
        let ownHosts = managedHosts.map { SSHHost(alias: $0.alias, hostName: $0.hostName, user: $0.user, port: $0.port) }
        return (ownHosts + parsed.filter { !own.contains($0.alias) }).filter(\.isSafeAlias)
    }

    public func managedHost(_ alias: String) -> ManagedHost? {
        managedHosts.first { $0.alias == alias }
    }

    /// Crea o reemplaza (`originalAlias`) un host de la BD. Con `importedAlias`, ese host
    /// de `~/.ssh/config` puede repetirse: termhub.conf lo tapa.
    public func saveHost(_ host: ManagedHost, replacing originalAlias: String?, importing importedAlias: String? = nil) -> String? {
        do { try host.validate() } catch {
            return switch error as? ManagedHost.Invalid {
            case .alias: "Alias inválido: solo letras, números, punto, guion y guion bajo."
            case .hostName: "Host inválido: usa un nombre o IP sin espacios."
            case .user: "Usuario inválido."
            case .port: "Puerto inválido (1-65535)."
            case .identityFile: "Llave inválida: usa una ruta absoluta o ~/…, sin espacios."
            case .twoAgents: "Elige un solo agente: Bitwarden o TermHub."
            case nil: error.localizedDescription
            }
        }
        var external = externalAliases()
        if let importedAlias { external.remove(importedAlias) }
        if let message = write({ try $0.upsertHost(host, replacing: originalAlias, externalAliases: external) }) {
            return message
        }
        export()
        return nil
    }

    /// Si el alias sigue en `~/.ssh/config`, conserva su grupo y SO: vuelve a la lista como host externo.
    public func deleteHost(_ alias: String) -> String? {
        let keepMetadata = externalAliases().contains(alias)
        if let message = write({ try $0.deleteHost(alias, keepMetadata: keepMetadata) }) { return message }
        export()
        return nil
    }

    /// Alias de `~/.ssh/config` leídos ahora, sin termhub.conf: incluye los que la BD
    /// tapa con el mismo alias.
    func externalAliases() -> Set<String> {
        let parsed = SSHConfigParser.load(from: sshDirectory.appendingPathComponent("config"),
                                          sshDirectory: sshDirectory, skipping: [managedFile.fileURL])
        return Set(parsed.map(\.alias))
    }

    // MARK: - Biblioteca

    public func createGroup(named name: String) -> (id: UUID?, error: String?) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return (nil, nil) }
        var created: HostGroup?
        let message = write { created = try $0.createGroup(named: trimmed) }
        return (created?.id, message)
    }

    public func deleteGroup(_ id: UUID) -> String? {
        write { try $0.deleteGroup(id) }
    }

    public func assign(_ alias: String, to groupID: UUID?) -> String? {
        var metadata = library.metadata(for: alias)
        metadata.groupID = groupID
        return write { try $0.setMetadata(metadata, for: alias) }
    }

    /// Un grupo que ya no está en la biblioteca no bloquea el cambio de SO: se suelta.
    public func setOS(_ os: HostOS?, for alias: String) -> String? {
        var metadata = library.metadata(for: alias)
        metadata.os = os
        if let id = metadata.groupID, !library.groups.contains(where: { $0.id == id }) { metadata.groupID = nil }
        return write { try $0.setMetadata(metadata, for: alias) }
    }

    // MARK: - Túneles

    /// Túneles guardados; vacío si la BD no está disponible.
    public func portForwards() -> [PortForward] {
        guard let database else { return [] }
        do {
            return try database.portForwards()
        } catch {
            warnings.append("No se pudieron leer los túneles: \(error.localizedDescription)")
            return []
        }
    }

    public func savePortForward(_ forward: PortForward) -> String? {
        do {
            try forward.validate()
        } catch let invalid as PortForward.Invalid {
            return switch invalid {
            case .name: "Nombre inválido: hasta 64 caracteres y sin saltos de línea."
            case .hostAlias: "Elige un host válido."
            case .bindAddress: "Dirección de escucha inválida: usa una IP, un nombre o * (sin espacios)."
            case .listenPort: "Puerto de escucha inválido (1-65535)."
            case .targetHost: "Destino inválido: usa una IP o un nombre (sin espacios ni - al inicio)."
            case .targetPort: "Puerto de destino inválido (1-65535)."
            case .target: forward.kind == .dynamic ? "Un proxy SOCKS no lleva destino." : "Indica el destino y su puerto."
            }
        } catch {
            return error.localizedDescription
        }
        return write { try $0.upsertPortForward(forward) }
    }

    public func deletePortForward(_ id: UUID) -> String? {
        write { try $0.deletePortForward(id) }
    }

    // MARK: - Cuentas S3

    /// Cuentas S3 guardadas; vacío si la BD no está disponible.
    public func s3Accounts() -> [S3Account] {
        guard let database else { return [] }
        do {
            return try database.s3Accounts()
        } catch {
            warnings.append("No se pudieron leer las cuentas S3: \(error.localizedDescription)")
            return []
        }
    }

    /// Registro de actividad sobre la misma BD; `nil` si no está disponible.
    public var activityLog: ActivityLog? { database.map(ActivityLog.init) }

    public func saveS3Account(_ account: S3Account) -> String? {
        do {
            try account.validate()
        } catch let invalid as S3Account.Invalid {
            return switch invalid {
            case .name: "Nombre inválido: hasta 64 caracteres y sin saltos de línea."
            case .endpoint: "Endpoint inválido: usa https://host (o https://host:puerto), sin ruta."
            case .region: "Región inválida: minúsculas, números y guiones (p. ej. us-east-1 o auto)."
            case .accessKeyId: "Access Key ID inválido: letras, números y -_. sin espacios."
            case .bucket: "Bucket inválido: de 3 a 63 caracteres (letras, números y -_.)."
            case .publicURL: "Dominio público inválido: usa https://dominio (puede llevar ruta), sin espacios ni ?#."
            case .publicURLWithoutBucket: "El dominio público necesita un bucket fijo: es el dominio de ese bucket."
            }
        } catch {
            return error.localizedDescription
        }
        return write { try $0.upsertS3Account(account) }
    }

    public func deleteS3Account(_ id: UUID) -> String? {
        write { try $0.deleteS3Account(id) }
    }

    // MARK: - Persistencia

    /// Ejecuta una escritura y recarga el estado desde la BD.
    private func write(_ change: (TermHubDatabase) throws -> Void) -> String? {
        guard let database else { return Self.databaseUnavailable }
        do {
            try change(database)
        } catch TermHubDatabase.Failure.duplicateAlias(let alias) {
            return "Ya existe un host \(alias)."
        } catch TermHubDatabase.Failure.unknownGroup {
            refresh()
            return "Ese grupo ya no existe."
        } catch {
            return "No se pudo guardar en la base de datos: \(error.localizedDescription)"
        }
        refresh()
        return nil
    }

    private func refresh() {
        guard let database else { return }
        do {
            (library, managedHosts) = try database.snapshot()
            isSnapshotCurrent = true
        } catch {
            isSnapshotCurrent = false
            warnings.append("No se pudo leer la base de datos de TermHub (\(error.localizedDescription)); "
                + "~/.ssh/termhub.conf no se actualizará hasta que se pueda leer.")
        }
    }

    /// `termhub.conf` es una exportación de la BD para que `ssh <alias>` funcione fuera de la app.
    private func export() {
        guard isSnapshotCurrent else { return }
        let (valid, invalid) = ManagedHostsFile.exportable(managedHosts)
        do {
            try managedFile.save(valid)
        } catch {
            warnings.append("Se guardó en TermHub, pero no se pudo actualizar ~/.ssh/termhub.conf "
                + "(\(error.localizedDescription)); ssh no verá el cambio hasta el próximo guardado.")
            return
        }
        if !invalid.isEmpty {
            warnings.append("Hosts con datos inválidos no exportados a ~/.ssh/termhub.conf: \(invalid.joined(separator: ", ")).")
        }
    }
}
