import CryptoKit
import Foundation

/// Respaldo cifrado de las llaves del agente (`termhub-keys.vault`). JSON portable,
/// pensado para leerse desde otros sistemas:
///
/// - `bcrypt_pbkdf(passphrase, salt, rounds)` → llave que envuelve (AES-256-GCM) una
///   llave de bóveda aleatoria de 32 bytes. Cambiar la passphrase solo re-envuelve.
/// - Cada llave es un ítem AES-256-GCM con la llave de bóveda y `AAD = vaultId‖itemId`,
///   así un ítem no se puede mover a otra bóveda ni cambiar de id sin que falle.
///
/// Los `Data` de AES-GCM van en forma combinada: nonce (12) ‖ cifrado ‖ tag (16).
public struct KeyVault: Codable, Equatable, Sendable {
    public static let format = "termhub-key-vault"
    public static let fileName = "termhub-keys.vault"
    /// Tope al leer un archivo ajeno: más rondas solo servirían para colgar la app.
    static let maxRounds: UInt32 = 1024
    static let maxFileSize = 16 << 20

    public enum Failure: Error, Equatable {
        case wrongPassphrase
        /// Ítem alterado, de otra bóveda o con contenido ilegible.
        case corrupted
        case unsupported
        case tooLarge
        /// En la carpeta ya hay una bóveda que no abre con esta passphrase: no se pisa.
        case foreignVault
        /// No se pudo leer el archivo (p. ej. el proveedor de la nube no lo descargó).
        case unreadable(String)
        /// El archivo no es JSON de una bóveda de TermHub.
        case notAVault
    }

    public struct KDF: Codable, Equatable, Sendable {
        public var name: String
        public var salt: Data
        public var rounds: UInt32
    }

    public struct Item: Codable, Equatable, Sendable {
        public var id: UUID
        public var sealed: Data
    }

    /// Una llave descifrada: metadatos + sección privada de OpenSSH.
    public struct Entry: Codable, Equatable, Sendable {
        public var metadata: StoredKey
        public var privateSection: Data

        public init(metadata: StoredKey, privateSection: Data) {
            self.metadata = metadata
            self.privateSection = privateSection
        }
    }

    public var format: String
    public var version: Int
    public var vaultId: UUID
    public var kdf: KDF
    public var wrappedKey: Data
    public var items: [Item]

    // MARK: Crear y abrir

    /// Bóveda vacía; devuelve también la llave de bóveda para sellar ítems.
    public static func create(passphrase: String, rounds: UInt32) throws -> (KeyVault, SymmetricKey) {
        let vaultKey = SymmetricKey(size: .bits256)
        var vault = KeyVault(format: format, version: 1, vaultId: UUID(),
                             kdf: KDF(name: "bcrypt-pbkdf", salt: Data(), rounds: rounds), wrappedKey: Data(), items: [])
        try vault.wrap(vaultKey, passphrase: passphrase, rounds: rounds)
        return (vault, vaultKey)
    }

    public func unlock(passphrase: String) throws -> SymmetricKey {
        guard format == Self.format, version == 1, kdf.name == "bcrypt-pbkdf" else { throw Failure.unsupported }
        guard (1...Self.maxRounds).contains(kdf.rounds), kdf.salt.count == 16 else { throw Failure.corrupted }
        let wrapping = try Self.wrappingKey(passphrase, salt: kdf.salt, rounds: kdf.rounds)
        guard let box = try? AES.GCM.SealedBox(combined: wrappedKey) else { throw Failure.corrupted }
        guard let raw = try? AES.GCM.open(box, using: wrapping, authenticating: header) else {
            throw Failure.wrongPassphrase
        }
        guard raw.count == 32 else { throw Failure.corrupted }
        return SymmetricKey(data: raw)
    }

    /// Reemplaza los ítems por `entries`.
    public mutating func seal(_ entries: [Entry], key: SymmetricKey) throws {
        items = try entries.map { entry in
            let plain = try JSONEncoder().encode(entry)
            let box = try AES.GCM.seal(plain, using: key, authenticating: aad(entry.metadata.id))
            guard let combined = box.combined else { throw Failure.corrupted }
            return Item(id: entry.metadata.id, sealed: combined)
        }
    }

    public func open(key: SymmetricKey) throws -> [Entry] {
        try items.map { item in
            guard let box = try? AES.GCM.SealedBox(combined: item.sealed),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: aad(item.id)),
                  let entry = try? JSONDecoder().decode(Entry.self, from: plain),
                  entry.metadata.id == item.id
            else { throw Failure.corrupted }
            return entry
        }
    }

    /// Solo re-envuelve la llave de bóveda: los ítems no cambian.
    public mutating func changePassphrase(key: SymmetricKey, to passphrase: String, rounds: UInt32) throws {
        try wrap(key, passphrase: passphrase, rounds: rounds)
    }

    // MARK: Restaurar

    /// Lo que hay que agregar al restaurar: ítems cuyo id o llave pública no existen ya.
    public static func merge(existing: [StoredKey], restored: [Entry]) -> [Entry] {
        var ids = Set(existing.map(\.id)), blobs = Set(existing.map(\.publicBlob))
        return restored.filter { entry in
            guard !ids.contains(entry.metadata.id), !blobs.contains(entry.metadata.publicBlob) else { return false }
            ids.insert(entry.metadata.id)
            blobs.insert(entry.metadata.publicBlob)
            return true
        }
    }

    // MARK: Respaldar

    /// Escribe el respaldo en `url` sin perder lo que ya había: si existe una bóveda,
    /// debe abrir con la misma passphrase y sus llaves se conservan (unión por id y por
    /// llave pública). Así, configurar la carpeta en un Mac nuevo o borrar una llave
    /// nunca deja el respaldo vacío. Devuelve cuántas llaves quedaron.
    @discardableResult
    public static func backup(_ entries: [Entry], to url: URL, passphrase: String, rounds: UInt32) throws -> Int {
        var all = entries
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try read(from: url)
            let key: SymmetricKey
            do {
                key = try existing.unlock(passphrase: passphrase)
            } catch Failure.wrongPassphrase {
                throw Failure.foreignVault
            }
            all += merge(existing: entries.map(\.metadata), restored: try existing.open(key: key))
        }
        var (vault, key) = try create(passphrase: passphrase, rounds: rounds)
        try vault.seal(all, key: key)
        try vault.write(to: url)
        return all.count
    }

    // MARK: Archivo

    /// Lectura coordinada: en OneDrive, Drive o iCloud el archivo puede no estar descargado
    /// todavía, y el coordinador le pide al proveedor que lo baje antes de leer.
    public static func read(from url: URL) throws -> KeyVault {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(Failure.unreadable("sin lectura"))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            result = Result {
                let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
                guard size <= maxFileSize else { throw Failure.tooLarge }
                return try Data(contentsOf: url)
            }
        }
        if let coordinationError { throw Failure.unreadable(coordinationError.localizedDescription) }
        let data: Data
        do {
            data = try result.get()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
        guard let vault = try? JSONDecoder().decode(KeyVault.self, from: data) else { throw Failure.notAVault }
        return vault
    }

    /// Escribe a un temporal 0600 (creado con `O_EXCL`) en la misma carpeta y lo
    /// renombra: la carpeta sincronizada nunca ve un archivo a medias.
    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        let synced = fsync(fd)
        close(fd)
        guard written == data.count, synced == 0, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: Privado

    /// Rondas para que derivar tarde ~`target` en esta máquina (entre 16 y el tope).
    public static func calibratedRounds(target: TimeInterval = 1) -> UInt32 {
        let start = Date()
        _ = try? BcryptPBKDF.derive(passphrase: Data("calibrar".utf8), salt: Data(repeating: 0, count: 16), rounds: 4, count: 32)
        let perRound = max(Date().timeIntervalSince(start) / 4, 0.0001)
        return UInt32(min(max(target / perRound, 16), Double(maxRounds)))
    }

    private var header: Data { Data("\(Self.format)/1/\(vaultId.uuidString)".utf8) }

    private func aad(_ itemId: UUID) -> Data { header + Data("/\(itemId.uuidString)".utf8) }

    private mutating func wrap(_ key: SymmetricKey, passphrase: String, rounds: UInt32) throws {
        guard !passphrase.isEmpty, (1...Self.maxRounds).contains(rounds) else { throw Failure.unsupported }
        let salt = Data(SymmetricKey(size: .init(bitCount: 128)).withUnsafeBytes { Data($0) })
        let wrapping = try Self.wrappingKey(passphrase, salt: salt, rounds: rounds)
        let raw = key.withUnsafeBytes { Data($0) }
        guard let combined = try AES.GCM.seal(raw, using: wrapping, authenticating: header).combined else {
            throw Failure.corrupted
        }
        kdf = KDF(name: "bcrypt-pbkdf", salt: salt, rounds: rounds)
        wrappedKey = combined
    }

    private static func wrappingKey(_ passphrase: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        // NFC: la misma passphrase con acentos tecleada en otro sistema (NFD) abre igual.
        SymmetricKey(data: try BcryptPBKDF.derive(passphrase: Data(passphrase.precomposedStringWithCanonicalMapping.utf8), salt: salt,
                                                  rounds: Int(rounds), count: 32))
    }
}
