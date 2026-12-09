import Foundation
import TermHubCore

/// Cuentas S3 / R2 / Spaces: la fila en la BD (vía `HostCatalog`), el secret en el Keychain
/// y un `S3FileSystem` por cuenta para el explorador y el doble panel.
@MainActor
final class S3Service: ObservableObject {
    @Published private(set) var accounts: [S3Account] = []

    private let catalog: HostCatalog
    private let credentials: S3Credentials
    private var fileSystems: [UUID: S3FileSystem] = [:]

    static let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TermHub/s3")

    init(catalog: HostCatalog, credentials: S3Credentials = S3Credentials()) {
        self.catalog = catalog
        self.credentials = credentials
        accounts = catalog.s3Accounts()
    }

    func account(_ id: UUID) -> S3Account? { accounts.first { $0.id == id } }

    func hasSecret(_ id: UUID) -> Bool { credentials.hasSecret(for: id) }

    /// Archivos de la cuenta. Lee el secret del Keychain la primera vez.
    func fileSystem(_ id: UUID) throws -> S3FileSystem {
        if let cached = fileSystems[id] { return cached }
        guard let account = account(id) else { throw FileSystemError.failed("Esa cuenta S3 ya no existe.") }
        let secret: String?
        do {
            secret = try credentials.secret(for: id)
        } catch {
            throw FileSystemError.failed("No se pudo leer el secret de \(account.name) del Keychain.")
        }
        guard let secret, !secret.isEmpty else {
            throw FileSystemError.failed("Falta el Secret Access Key de \(account.name). Edita la cuenta para guardarlo.")
        }
        let fileSystem = S3FileSystem(client: try account.client(secret: secret), bucket: account.bucket,
                                      cacheDirectory: Self.cache, cacheName: "s3-" + id.uuidString.lowercased(),
                                      publicBaseURL: account.publicBaseURL)
        fileSystems[id] = fileSystem
        return fileSystem
    }

    /// Guarda la cuenta; `secret` vacío conserva el que ya estaba en el Keychain.
    func save(_ account: S3Account, secret: String) -> String? {
        let isNew = self.account(account.id) == nil
        if secret.isEmpty, isNew || !credentials.hasSecret(for: account.id) {
            return "Escribe el Secret Access Key."
        }
        if let message = catalog.saveS3Account(account) { return message }
        // La fila ya cambió: la lista y el cliente en caché se renuevan pase lo que pase.
        fileSystems[account.id] = nil
        accounts = catalog.s3Accounts()
        if !secret.isEmpty {
            do {
                try credentials.save(secret, for: account.id)
            } catch {
                return "La cuenta se guardó, pero no el secret en el Keychain: \(error.localizedDescription)"
            }
        }
        return nil
    }

    func delete(_ id: UUID) -> String? {
        if let message = catalog.deleteS3Account(id) { return message }
        try? credentials.delete(id)
        fileSystems[id] = nil
        accounts = catalog.s3Accounts()
        return nil
    }

    /// Prueba la cuenta sin guardarla: lista el bucket fijo o los buckets. `nil` si anda.
    /// `secret` vacío usa el guardado.
    func test(_ account: S3Account, secret: String) async -> String? {
        let key: String
        if secret.isEmpty {
            guard let stored = try? credentials.secret(for: account.id), !stored.isEmpty else {
                return "Escribe el Secret Access Key."
            }
            key = stored
        } else {
            key = secret
        }
        do {
            let client = try account.client(secret: key)
            if let bucket = account.bucket {
                _ = try await client.listObjects(bucket: bucket, prefix: "", delimiter: "/", maxKeys: 1)
            } else {
                _ = try await client.listBuckets()
            }
            return nil
        } catch let invalid as S3Account.Invalid {
            return "Revisa los datos de la cuenta (\(invalid))."
        } catch let error as FileSystemError {
            return error.message
        } catch {
            return error.localizedDescription
        }
    }
}
