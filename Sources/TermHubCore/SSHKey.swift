import CryptoKit
import Foundation
import Security

/// Llave SSH privada en memoria: ed25519, ECDSA P-256 o RSA. La firma se hace con
/// CryptoKit (ed25519, ECDSA) y con Security (RSA); aquí solo se arma el formato SSH.
public struct SSHKey: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case ed25519 = "ssh-ed25519"
        case ecdsaP256 = "ecdsa-sha2-nistp256"
        case rsa = "ssh-rsa"
    }

    public enum Failure: Error, Equatable {
        case unsupportedType(String)
        case invalidKey
        /// RSA de menos de 2048 bits.
        case weakKey
        /// RSA sin `rsa-sha2-256/512`: SHA-1 no se firma.
        case unsupportedSignature
        case failed(String)
    }

    /// Flags de `SSH_AGENTC_SIGN_REQUEST` (draft-miller-ssh-agent §4.5.1).
    public static let flagRSASHA256: UInt32 = 2
    public static let flagRSASHA512: UInt32 = 4

    enum Material: Sendable, Equatable {
        case ed25519(seed: Data)
        case ecdsaP256(scalar: Data)
        case rsa(RSAParts)
    }

    let material: Material
    public var comment: String
    public let publicBlob: Data

    public var kind: Kind {
        switch material {
        case .ed25519: .ed25519
        case .ecdsaP256: .ecdsaP256
        case .rsa: .rsa
        }
    }

    public var fingerprint: String { KnownHostsFile.fingerprint(of: publicBlob) }
    /// La línea de un `.pub` / `authorized_keys`.
    public var publicKeyLine: String {
        [kind.rawValue, publicBlob.base64EncodedString(), comment].filter { !$0.isEmpty }.joined(separator: " ")
    }

    init(material: Material, comment: String) throws {
        self.material = material
        self.comment = comment
        var blob = SSHWireWriter()
        switch material {
        case .ed25519(let seed):
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { throw Failure.invalidKey }
            blob.string(Kind.ed25519.rawValue)
            blob.string(key.publicKey.rawRepresentation)
        case .ecdsaP256(let scalar):
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: scalar) else { throw Failure.invalidKey }
            blob.string(Kind.ecdsaP256.rawValue)
            blob.string("nistp256")
            blob.string(key.publicKey.x963Representation)
        case .rsa(let parts):
            try parts.validate()
            blob.string(Kind.rsa.rawValue)
            blob.mpint(parts.e)
            blob.mpint(parts.n)
        }
        publicBlob = blob.data
    }

    // MARK: Generar

    public static func generate(_ kind: Kind, comment: String) throws -> SSHKey {
        switch kind {
        case .ed25519:
            return try SSHKey(material: .ed25519(seed: Curve25519.Signing.PrivateKey().rawRepresentation), comment: comment)
        case .ecdsaP256:
            return try SSHKey(material: .ecdsaP256(scalar: P256.Signing.PrivateKey().rawRepresentation), comment: comment)
        case .rsa:
            var error: Unmanaged<CFError>?
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 3072]
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
                  let der = SecKeyCopyExternalRepresentation(key, &error) as Data?
            else { throw Failure.failed(error.map { $0.takeRetainedValue().localizedDescription } ?? "SecKey") }
            return try SSHKey(material: .rsa(RSAParts(pkcs1: der)), comment: comment)
        }
    }

    // MARK: Firmar

    /// Devuelve el blob de firma SSH: `string algoritmo, string firma`.
    public func sign(_ data: Data, flags: UInt32 = 0) throws -> Data {
        var signature = SSHWireWriter()
        switch material {
        case .ed25519(let seed):
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            signature.string(Kind.ed25519.rawValue)
            signature.string(try key.signature(for: data))
        case .ecdsaP256(let scalar):
            let raw = try P256.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation
            var inner = SSHWireWriter()
            inner.mpint(raw.prefix(32))
            inner.mpint(raw.suffix(32))
            signature.string(Kind.ecdsaP256.rawValue)
            signature.string(inner.data)
        case .rsa(let parts):
            let algorithm: (name: String, sec: SecKeyAlgorithm)
            // Mismo orden que ssh-agent de OpenSSH si llegan los dos flags.
            if flags & Self.flagRSASHA256 != 0 {
                algorithm = ("rsa-sha2-256", .rsaSignatureMessagePKCS1v15SHA256)
            } else if flags & Self.flagRSASHA512 != 0 {
                algorithm = ("rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512)
            } else {
                throw Failure.unsupportedSignature
            }
            signature.string(algorithm.name)
            signature.string(try parts.sign(data, algorithm: algorithm.sec))
        }
        return signature.data
    }

    // MARK: Sección privada de OpenSSH

    /// Campos de la llave más el comentario, tal cual van en la sección privada de
    /// `openssh-key-v1`. Es lo que se guarda en el Keychain.
    public var privateSection: Data {
        var writer = SSHWireWriter()
        writer.string(kind.rawValue)
        switch material {
        case .ed25519(let seed):
            let pub = publicKeyBytes
            writer.string(pub)
            writer.string(seed + pub)
        case .ecdsaP256(let scalar):
            writer.string("nistp256")
            writer.string(publicKeyBytes)
            writer.mpint(scalar)
        case .rsa(let parts):
            for value in [parts.n, parts.e, parts.d, parts.iqmp, parts.p, parts.q] { writer.mpint(value) }
        }
        writer.string(comment)
        return writer.data
    }

    public init(privateSection: Data) throws {
        var reader = SSHWireReader(privateSection)
        try self.init(reading: &reader)
        guard reader.isAtEnd else { throw Failure.invalidKey }
    }

    /// Lee una llave de la sección privada y verifica que la pública corresponda.
    init(reading reader: inout SSHWireReader) throws {
        let type = try reader.text()
        switch Kind(rawValue: type) {
        case .ed25519:
            let pub = try reader.string()
            let pair = try reader.string()
            guard pub.count == 32, pair.count == 64, pair.suffix(32) == pub else { throw Failure.invalidKey }
            try self.init(material: .ed25519(seed: pair.prefix(32)), comment: try reader.text())
            guard publicKeyBytes == pub else { throw Failure.invalidKey }
        case .ecdsaP256:
            guard try reader.text() == "nistp256" else { throw Failure.unsupportedType(type) }
            let point = try reader.string()
            let scalar = try reader.mpint()
            guard scalar.count <= 32 else { throw Failure.invalidKey }
            let padded = Data(repeating: 0, count: 32 - scalar.count) + scalar
            try self.init(material: .ecdsaP256(scalar: padded), comment: try reader.text())
            guard publicKeyBytes == point else { throw Failure.invalidKey }
        case .rsa:
            let n = try reader.mpint(), e = try reader.mpint(), d = try reader.mpint()
            let iqmp = try reader.mpint(), p = try reader.mpint(), q = try reader.mpint()
            try self.init(material: .rsa(RSAParts(n: n, e: e, d: d, iqmp: iqmp, p: p, q: q)), comment: try reader.text())
        case nil:
            throw Failure.unsupportedType(type)
        }
    }

    /// Pública cruda: 32 bytes en ed25519, punto sin comprimir en ECDSA.
    private var publicKeyBytes: Data {
        var reader = SSHWireReader(publicBlob)
        _ = try? reader.string()
        if kind == .ecdsaP256 { _ = try? reader.string() }
        return (try? reader.string()) ?? Data()
    }
}

// MARK: - RSA

/// Componentes RSA en el orden de OpenSSH (magnitudes big-endian). Security necesita
/// el DER PKCS#1 completo, que además lleva `d mod (p-1)` y `d mod (q-1)`.
struct RSAParts: Sendable, Equatable {
    let n, e, d, iqmp, p, q: Data
    /// DER completo, calculado una vez: firmar no repite los módulos.
    let pkcs1: Data

    /// Los tamaños se acotan antes de cualquier aritmética: con `d` o `p` enormes en un
    /// archivo hostil, `BigUInt.mod` (bit a bit) tardaría horas.
    init(n: Data, e: Data, d: Data, iqmp: Data, p: Data, q: Data) throws {
        let bits = n.first.map { (n.count - 1) * 8 + (8 - $0.leadingZeroBitCount) } ?? 0
        guard bits <= 16384, (1...16).contains(e.count), e.last.map({ $0 & 1 == 1 }) == true, e != Data([1]),
              [d, iqmp, p, q].allSatisfy({ !$0.isEmpty && $0.count <= n.count })
        else { throw SSHKey.Failure.invalidKey }
        guard bits >= 2048 else { throw SSHKey.Failure.weakKey }
        (self.n, self.e, self.d, self.iqmp, self.p, self.q) = (n, e, d, iqmp, p, q)
        let dp = BigUInt.mod(d, BigUInt.minusOne(p))
        let dq = BigUInt.mod(d, BigUInt.minusOne(q))
        pkcs1 = DERWriter.sequence([Data(), n, e, d, p, q, dp, dq, iqmp].map(DERWriter.integer))
    }

    /// `RSAPrivateKey` de PKCS#1, como lo exporta `SecKeyCopyExternalRepresentation`.
    init(pkcs1 der: Data) throws {
        var reader = DERReader(der)
        var sequence = try reader.sequence()
        guard try sequence.integer().isEmpty else { throw SSHKey.Failure.invalidKey } // versión 0
        let n = try sequence.integer(), e = try sequence.integer(), d = try sequence.integer()
        let p = try sequence.integer(), q = try sequence.integer()
        _ = try sequence.integer(); _ = try sequence.integer()
        let qinv = try sequence.integer()
        try self.init(n: n, e: e, d: d, iqmp: qinv, p: p, q: q)
    }

    private var publicPKCS1: Data { DERWriter.sequence([n, e].map(DERWriter.integer)) }

    /// Que la privada firme algo que la pública (n, e) verifique (los tamaños ya los acota `init`).
    func validate() throws {
        let probe = Data("termhub-rsa-check".utf8)
        guard let signature = try? sign(probe, algorithm: .rsaSignatureMessagePKCS1v15SHA256),
              let key = SecKeyCreateWithData(publicPKCS1 as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
              ] as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, probe as CFData, signature as CFData, nil)
        else { throw SSHKey.Failure.invalidKey }
    }

    func sign(_ data: Data, algorithm: SecKeyAlgorithm) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary, &error),
            let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) as Data?
        else { throw SSHKey.Failure.failed(error.map { $0.takeRetainedValue().localizedDescription } ?? "SecKey") }
        return signature
    }
}

/// Lo mínimo de aritmética sin signo para `d mod (p-1)`: restar uno y módulo por
/// desplazamiento y resta. Palabras de 32 bits, la menos significativa primero.
enum BigUInt {
    static func words(_ bytes: Data) -> [UInt32] {
        var words = [UInt32](repeating: 0, count: (bytes.count + 3) / 4)
        for (index, byte) in bytes.reversed().enumerated() { words[index / 4] |= UInt32(byte) << (8 * UInt32(index % 4)) }
        return trimmed(words)
    }

    static func bytes(_ words: [UInt32]) -> Data {
        var data = Data()
        for word in words.reversed() {
            data.append(contentsOf: [UInt8(word >> 24), UInt8(word >> 16 & 0xff), UInt8(word >> 8 & 0xff), UInt8(word & 0xff)])
        }
        return Data(data.drop { $0 == 0 })
    }

    static func minusOne(_ value: Data) -> Data {
        var words = words(value)
        for index in words.indices {
            if words[index] > 0 { words[index] -= 1; break }
            words[index] = UInt32.max
        }
        return bytes(words)
    }

    static func mod(_ value: Data, _ modulus: Data) -> Data {
        let m = words(modulus)
        guard !m.isEmpty else { return Data() }
        var remainder = [UInt32](repeating: 0, count: m.count + 1)
        for word in words(value).reversed() {
            for bit in stride(from: 31, through: 0, by: -1) {
                shiftLeft(&remainder, bit: word >> UInt32(bit) & 1)
                if compare(remainder, m) >= 0 { subtract(&remainder, m) }
            }
        }
        return bytes(remainder)
    }

    private static func trimmed(_ words: [UInt32]) -> [UInt32] {
        var words = words
        while words.last == 0 { words.removeLast() }
        return words
    }

    private static func shiftLeft(_ words: inout [UInt32], bit: UInt32) {
        var carry = bit
        for index in words.indices {
            let next = words[index] >> 31
            words[index] = words[index] << 1 | carry
            carry = next
        }
    }

    private static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for index in stride(from: max(a.count, b.count) - 1, through: 0, by: -1) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    private static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: UInt64 = 0
        for index in a.indices {
            let y = UInt64(index < b.count ? b[index] : 0) + borrow
            let x = UInt64(a[index])
            borrow = x < y ? 1 : 0
            a[index] = UInt32(truncatingIfNeeded: x &+ (borrow << 32) &- y)
        }
    }
}

// MARK: - DER (solo SEQUENCE e INTEGER, para PKCS#1)

enum DERWriter {
    static func integer(_ magnitude: Data) -> Data {
        var value = Data(magnitude.drop { $0 == 0 })
        if value.isEmpty || value[value.startIndex] & 0x80 != 0 { value.insert(0, at: 0) }
        return tlv(0x02, value)
    }

    static func sequence(_ items: [Data]) -> Data {
        tlv(0x30, items.reduce(Data(), +))
    }

    private static func tlv(_ tag: UInt8, _ value: Data) -> Data {
        var out = Data([tag])
        if value.count < 0x80 {
            out.append(UInt8(value.count))
        } else {
            let length = BigUInt.bytes([UInt32(value.count)])
            out.append(0x80 | UInt8(length.count))
            out.append(length)
        }
        return out + value
    }
}

struct DERReader {
    private var reader: SSHWireReader

    init(_ data: Data) {
        reader = SSHWireReader(data)
    }

    mutating func sequence() throws -> DERReader {
        DERReader(try element(0x30))
    }

    /// Magnitud sin signo (los INTEGER de PKCS#1 son positivos).
    mutating func integer() throws -> Data {
        let value = try element(0x02)
        if let first = value.first, first & 0x80 != 0 { throw SSHWireError.invalid }
        return Data(value.drop { $0 == 0 })
    }

    private mutating func element(_ tag: UInt8) throws -> Data {
        guard try reader.uint8() == tag else { throw SSHWireError.invalid }
        var length = Int(try reader.uint8())
        if length & 0x80 != 0 {
            let count = length & 0x7f
            guard (1...4).contains(count) else { throw SSHWireError.invalid }
            length = try reader.bytes(count).reduce(0) { $0 << 8 | Int($1) }
        }
        return try reader.bytes(length)
    }
}
