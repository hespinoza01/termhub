import Foundation

/// Cuenta de almacenamiento compatible con S3 (AWS, Cloudflare R2, DigitalOcean Spaces u
/// otro). La fila vive en `s3_account`; el secret, solo en el Keychain (`S3Credentials`).
public struct S3Account: Identifiable, Equatable, Sendable {
    public enum Provider: String, CaseIterable, Sendable {
        case aws, r2, spaces, custom

        public var title: String {
            switch self {
            case .aws: "Amazon S3"
            case .r2: "Cloudflare R2"
            case .spaces: "DigitalOcean Spaces"
            case .custom: "Otro compatible con S3"
            }
        }

        public var defaultRegion: String {
            switch self {
            case .aws, .custom: "us-east-1"
            case .r2: "auto"
            case .spaces: "nyc3"
            }
        }

        /// Los compatibles caseros (MinIO y similares) suelen pedir el bucket en la ruta.
        public var defaultPathStyle: Bool { self == .custom }

        /// Endpoint del preset. `accountId` solo lo usa R2.
        public func endpoint(region: String, accountId: String = "") -> String {
            switch self {
            case .aws: "https://s3.\(region).amazonaws.com"
            case .r2: "https://\(accountId.isEmpty ? "<account-id>" : accountId).r2.cloudflarestorage.com"
            case .spaces: "https://\(region).digitaloceanspaces.com"
            case .custom: "https://"
            }
        }
    }

    public var id: UUID
    public var name: String
    public var provider: Provider
    /// `https://host[:puerto]`, sin ruta.
    public var endpoint: String
    public var region: String
    /// Identificador de la llave (no es secreto, como un usuario).
    public var accessKeyId: String
    /// Bucket fijo: el explorador abre directo ahí. `nil` = lista los buckets.
    public var bucket: String?
    public var pathStyle: Bool
    /// Dominio público del bucket fijo (p. ej. el dominio propio o `pub-….r2.dev` de R2):
    /// `https://host[/ruta]`. La URL pública de un objeto es esta base + su clave.
    public var publicURL: String?

    public init(id: UUID = UUID(), name: String, provider: Provider, endpoint: String, region: String,
                accessKeyId: String, bucket: String? = nil, pathStyle: Bool? = nil, publicURL: String? = nil) {
        (self.id, self.name, self.provider, self.endpoint) = (id, name, provider, endpoint)
        (self.region, self.accessKeyId, self.bucket) = (region, accessKeyId, bucket)
        self.pathStyle = pathStyle ?? provider.defaultPathStyle
        self.publicURL = publicURL
    }

    public enum Invalid: Error, Equatable {
        case name, endpoint, region, accessKeyId, bucket, publicURL, publicURLWithoutBucket
    }

    /// La BD solo chequea tipos; `s3Accounts()` vuelve a validar al leer.
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, name.count <= 64,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw Invalid.name }
        guard endpointURL != nil else { throw Invalid.endpoint }
        guard (1...32).contains(region.count),
              region.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        else { throw Invalid.region }
        guard (1...128).contains(accessKeyId.count),
              accessKeyId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
        else { throw Invalid.accessKeyId }
        if let bucket {
            guard (3...63).contains(bucket.count), !bucket.hasPrefix("-"), !bucket.hasPrefix("."),
                  bucket.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
            else { throw Invalid.bucket }
        }
        if publicURL != nil {
            guard bucket != nil else { throw Invalid.publicURLWithoutBucket }
            guard publicBaseURL != nil else { throw Invalid.publicURL }
        }
    }

    /// `nil` si no hay dominio público o no es `https://host[/ruta]` (sin usuario, query ni
    /// fragmento). La base vuelve sin `/` final.
    public var publicBaseURL: URL? {
        guard var text = publicURL, text.count <= 255 else { return nil }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host(percentEncoded: false), !host.isEmpty,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == " " })
        else { return nil }
        return url
    }

    /// `nil` si no es `https://host[:puerto]` (sin usuario, ruta, query ni fragmento).
    public var endpointURL: URL? {
        guard endpoint.count <= 255, let url = URL(string: endpoint), url.scheme?.lowercased() == "https",
              let host = url.host(percentEncoded: false), !host.isEmpty, !host.contains("<"),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path(percentEncoded: true)) else { return nil }
        return url
    }

    /// Cliente listo para usar con el secret leído del Keychain.
    public func client(secret: String, session: URLSession = S3Client.defaultSession) throws -> S3Client {
        try validate()
        guard let url = endpointURL else { throw Invalid.endpoint }
        return try S3Client(endpoint: url, region: region, pathStyle: pathStyle,
                            key: S3AccessKey(id: accessKeyId, secret: secret), session: session)
    }
}

/// Secrets de las cuentas S3 en el Keychain (cuenta = id de la `S3Account`). Nunca en la
/// BD, en los logs ni en mensajes de error.
public struct S3Credentials: Sendable {
    public static let defaultService = "TermHub S3"
    let store: KeychainStore

    public init(service: String = defaultService) {
        store = KeychainStore(service: service)
    }

    public func save(_ secret: String, for id: UUID) throws {
        try store.save(secret, for: id.uuidString.lowercased())
    }

    public func secret(for id: UUID) throws -> String? {
        try store.password(for: id.uuidString.lowercased())
    }

    public func hasSecret(for id: UUID) -> Bool {
        store.hasPassword(for: id.uuidString.lowercased())
    }

    public func delete(_ id: UUID) throws {
        try store.delete(id.uuidString.lowercased())
    }
}
