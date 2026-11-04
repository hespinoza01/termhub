import Foundation
#if canImport(Security)
import Security
#endif


/// Contraseñas de hosts en el Keychain de macOS (ítems genéricos). Nunca en la BD ni
/// en archivos: la BD solo guarda `password_auth = 1`.
public struct KeychainStore: Sendable {
    public static let defaultService = "TermHub SSH"
    /// Distinto en los tests, para no tocar las contraseñas reales.
    public let service: String

    public init(service: String = defaultService) {
        self.service = service
    }

    public enum Failure: Error, Equatable {
        case status(Int32)
        case unsupported
    }

    /// Crea o reemplaza la contraseña de `account` (el alias del host).
    public func save(_ password: String, for account: String) throws {
        #if canImport(Security)
        let data = Data(password.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [
            kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(account)
            item[kSecValueData] = data
            // Solo se lee con el Mac desbloqueado y no viaja a otros dispositivos.
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecAttrLabel] = "\(service): \(account)"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw Failure.status(added) }
        } else if status != errSecSuccess {
            throw Failure.status(status)
        }
        #else
        throw Failure.unsupported
        #endif
    }

    /// Si el ítem lo guardó otro binario (p. ej. un build anterior sin firma), macOS
    /// muestra su aviso de permiso y esta llamada espera la respuesta del usuario.
    public func password(for account: String) throws -> String? {
        #if canImport(Security)
        var request = query(account)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.status(status) }
        return String(decoding: data, as: UTF8.self)
        #else
        throw Failure.unsupported
        #endif
    }

    public func hasPassword(for account: String) -> Bool {
        #if canImport(Security)
        SecItemCopyMatching(query(account) as CFDictionary, nil) == errSecSuccess
        #else
        false
        #endif
    }

    /// No falla si no existía.
    public func delete(_ account: String) throws {
        #if canImport(Security)
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.status(status) }
        #endif
    }

    /// Al renombrar un host, su contraseña sigue al alias nuevo.
    public func move(from oldAccount: String, to newAccount: String) throws {
        guard oldAccount != newAccount, let password = try password(for: oldAccount) else { return }
        try save(password, for: newAccount)
        try delete(oldAccount)
    }

    #if canImport(Security)
    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }
    #endif
}
