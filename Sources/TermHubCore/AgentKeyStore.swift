import Foundation
#if canImport(Security)
import Security
#endif

/// Datos públicos de una llave del agente de TermHub. Van en los atributos del ítem del
/// Keychain (`kSecAttrGeneric`), así que listar no lee secretos ni dispara el aviso de permiso.
public struct StoredKey: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var type: String
    public var publicBlob: Data
    public var comment: String
    /// Pide confirmación antes de cada firma.
    public var confirm: Bool
    public var createdAt: Date

    public init(id: UUID, name: String, type: String, publicBlob: Data, comment: String, confirm: Bool, createdAt: Date) {
        (self.id, self.name, self.type, self.publicBlob) = (id, name, type, publicBlob)
        (self.comment, self.confirm, self.createdAt) = (comment, confirm, createdAt)
    }

    public var fingerprint: String { KnownHostsFile.fingerprint(of: publicBlob) }
    public var publicKeyLine: String {
        [type, publicBlob.base64EncodedString(), comment].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Llaves privadas del agente de TermHub en el Keychain: un ítem genérico por llave,
/// solo en este Mac y con la sesión desbloqueada. El dato es la sección privada de
/// OpenSSH (`SSHKey.privateSection`); nunca se escribe a disco ni a la BD.
public struct AgentKeyStore: Sendable {
    public static let defaultService = "TermHub SSH Keys"
    /// Distinto en los tests, para no tocar las llaves reales.
    public let service: String

    public init(service: String = defaultService) {
        self.service = service
    }

    public enum Failure: Error, Equatable {
        case status(Int32)
        case notFound
        case corrupted
        case unsupported
    }

    @discardableResult
    public func add(_ key: SSHKey, name: String, confirm: Bool = true, id: UUID = UUID(),
                    createdAt: Date = Date()) throws -> StoredKey {
        let stored = StoredKey(id: id, name: name, type: key.kind.rawValue, publicBlob: key.publicBlob,
                               comment: key.comment, confirm: confirm, createdAt: createdAt)
        #if canImport(Security)
        var item = query(id)
        item[kSecValueData] = key.privateSection
        item[kSecAttrGeneric] = try JSONEncoder().encode(stored)
        item[kSecAttrLabel] = "\(service): \(name)"
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.status(status) }
        return stored
        #else
        throw Failure.unsupported
        #endif
    }

    /// Solo atributos. Un ítem con metadatos ilegibles se omite.
    public func list() throws -> [StoredKey] {
        #if canImport(Security)
        var request: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        request[kSecReturnAttributes] = true
        request[kSecMatchLimit] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[CFString: Any]] else { throw Failure.status(status) }
        return items.compactMap { ($0[kSecAttrGeneric] as? Data).flatMap { try? JSONDecoder().decode(StoredKey.self, from: $0) } }
            .sorted { $0.createdAt < $1.createdAt }
        #else
        throw Failure.unsupported
        #endif
    }

    /// Lee el secreto: si el ítem lo guardó otro binario, macOS pide permiso y esto espera.
    public func privateKey(_ id: UUID) throws -> SSHKey {
        #if canImport(Security)
        var request = query(id)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw Failure.notFound }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.status(status) }
        guard let key = try? SSHKey(privateSection: data) else { throw Failure.corrupted }
        return key
        #else
        throw Failure.unsupported
        #endif
    }

    /// No falla si no existía.
    public func delete(_ id: UUID) throws {
        #if canImport(Security)
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.status(status) }
        #endif
    }

    public func setConfirm(_ id: UUID, _ confirm: Bool) throws {
        guard var stored = try list().first(where: { $0.id == id }) else { throw Failure.notFound }
        stored.confirm = confirm
        #if canImport(Security)
        let status = SecItemUpdate(query(id) as CFDictionary,
                                   [kSecAttrGeneric: try JSONEncoder().encode(stored)] as CFDictionary)
        guard status == errSecSuccess else { throw Failure.status(status) }
        #endif
    }

    #if canImport(Security)
    private func query(_ id: UUID) -> [CFString: Any] {
        // Nunca al Llavero de iCloud: el respaldo es la bóveda, no la sincronización.
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString,
         kSecAttrSynchronizable: false]
    }
    #endif
}
