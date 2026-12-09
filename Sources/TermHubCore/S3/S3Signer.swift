import CryptoKit
import Foundation

/// Par de llaves de una cuenta S3. El secret nunca se escribe en la BD, logs ni mensajes.
public struct S3AccessKey: Sendable, Equatable {
    public let id: String
    public let secret: String

    public init(id: String, secret: String) {
        self.id = id
        self.secret = secret
    }
}

/// Firma AWS Signature Version 4 para S3 (cabecera `Authorization` o URL prefirmada).
///
/// Trabaja con la ruta y la query sin codificar y arma él mismo la URL con la misma
/// codificación que firma: así URLSession no puede recodificar algo distinto de lo firmado.
public struct S3Signer: Sendable {
    public static let emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    public let key: S3AccessKey
    public let region: String
    public let service: String

    public init(key: S3AccessKey, region: String, service: String = "s3") {
        self.key = key
        self.region = region
        self.service = service
    }

    /// Petición lista para firmar. `path` sin codificar (`/bucket/mi archivo.txt`).
    public struct Request: Sendable {
        public var method: String
        /// `https`; en las pruebas de firma se usa también para el `Host`.
        public var scheme: String
        /// `host` o `host:puerto` (tal cual va en la cabecera `Host`).
        public var host: String
        public var path: String
        public var query: [(String, String)]
        /// Cabeceras extra a enviar y firmar (sin `Host`, `x-amz-date` ni `Authorization`).
        public var headers: [String: String]

        public init(method: String, scheme: String = "https", host: String, path: String,
                    query: [(String, String)] = [], headers: [String: String] = [:]) {
            self.method = method
            self.scheme = scheme
            self.host = host
            self.path = path
            self.query = query
            self.headers = headers
        }

        /// URL con la ruta y la query codificadas igual que en la firma.
        public var url: URL {
            var text = "\(scheme)://\(host)\(S3Signer.encodePath(path))"
            let canonical = S3Signer.canonicalQuery(query)
            if !canonical.isEmpty { text += "?" + canonical }
            // Solo contiene caracteres ASCII ya codificados: no puede fallar.
            return URL(string: text)!
        }
    }

    /// Cabeceras a poner en la `URLRequest` (incluye `Authorization`, sin `Host`).
    public func sign(_ request: Request, payloadHash: String, date: Date = Date()) -> [String: String] {
        let amzDate = Self.amzDate(date)
        var headers = request.headers
        headers["x-amz-date"] = amzDate
        headers["x-amz-content-sha256"] = payloadHash
        var signed = headers
        signed["host"] = request.host
        let (canonicalHeaders, signedHeaders) = Self.canonicalHeaders(signed)
        let canonical = [
            request.method, Self.encodePath(request.path), Self.canonicalQuery(request.query),
            canonicalHeaders, signedHeaders, payloadHash,
        ].joined(separator: "\n")
        let scope = self.scope(amzDate)
        let signature = self.signature(canonical: canonical, amzDate: amzDate, scope: scope)
        headers["Authorization"] = "AWS4-HMAC-SHA256 Credential=\(key.id)/\(scope), "
            + "SignedHeaders=\(signedHeaders), Signature=\(signature)"
        return headers
    }

    /// URL prefirmada (solo firma `host`). `expires` en segundos, de 1 a 604 800 (7 días).
    public func presign(_ request: Request, expires: Int, date: Date = Date()) -> URL {
        let amzDate = Self.amzDate(date)
        let scope = self.scope(amzDate)
        var query = request.query
        query += [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", "\(key.id)/\(scope)"),
            ("X-Amz-Date", amzDate),
            ("X-Amz-Expires", String(min(max(expires, 1), 604_800))),
            ("X-Amz-SignedHeaders", "host"),
        ]
        let canonical = [
            request.method, Self.encodePath(request.path), Self.canonicalQuery(query),
            "host:\(request.host)\n", "host", Self.unsignedPayload,
        ].joined(separator: "\n")
        var result = request
        result.query = query + [("X-Amz-Signature", signature(canonical: canonical, amzDate: amzDate, scope: scope))]
        return result.url
    }

    // MARK: - Partes de la firma

    private func scope(_ amzDate: String) -> String {
        "\(amzDate.prefix(8))/\(region)/\(service)/aws4_request"
    }

    private func signature(canonical: String, amzDate: String, scope: String) -> String {
        let toSign = ["AWS4-HMAC-SHA256", amzDate, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))]
            .joined(separator: "\n")
        var signingKey = SymmetricKey(data: Data("AWS4\(key.secret)".utf8))
        for part in [String(amzDate.prefix(8)), region, service, "aws4_request"] {
            signingKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: signingKey)))
        }
        return Self.hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: signingKey))
    }

    static func canonicalHeaders(_ headers: [String: String]) -> (String, String) {
        let pairs = headers.map { name, value in
            (name.lowercased(), value.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }.sorted { $0.0 < $1.0 }
        let canonical = pairs.map { "\($0.0):\($0.1)\n" }.joined()
        return (canonical, pairs.map(\.0).joined(separator: ";"))
    }

    static func canonicalQuery(_ query: [(String, String)]) -> String {
        let encoded: [(String, String)] = query.map { pair in (encode(pair.0), encode(pair.1)) }
        let sorted = encoded.sorted { (a: (String, String), b: (String, String)) -> Bool in
            a.0 == b.0 ? a.1 < b.1 : a.0 < b.0
        }
        return sorted.map { pair in pair.0 + "=" + pair.1 }.joined(separator: "&")
    }

    /// Cada byte fuera de `A-Z a-z 0-9 - _ . ~` como `%XX` (y `/` en las rutas).
    static func encode(_ text: String, keepSlash: Bool = false) -> String {
        var result = ""
        for byte in text.utf8 {
            let scalar = UnicodeScalar(byte)
            if unreserved.contains(byte) || (keepSlash && scalar == "/") {
                result.unicodeScalars.append(scalar)
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static let unreserved: Set<UInt8> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~".utf8)

    static func encodePath(_ path: String) -> String {
        let encoded = encode(path, keepSlash: true)
        return encoded.hasPrefix("/") ? encoded : "/" + encoded
    }

    static func amzDate(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    public static func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
