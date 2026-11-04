import Foundation

/// Archivo de llave privada `openssh-key-v1` (el de `ssh-keygen`), con una sola llave.
/// Ver PROTOCOL.key de OpenSSH.
public enum OpenSSHKeyFile {
    public enum Failure: Error, Equatable {
        case notOpenSSH
        case unsupportedCipher(String)
        case passphraseRequired
        case wrongPassphrase
        case multipleKeys
        case malformed
    }

    private static let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let end = "-----END OPENSSH PRIVATE KEY-----"
    private static let magic = Data("openssh-key-v1".utf8) + Data([0])

    struct Envelope {
        var cipher: String
        var kdf: String
        var kdfOptions: Data
        var publicBlob: Data
        var section: Data
    }

    public static func isEncrypted(_ text: String) throws -> Bool {
        try envelope(text).cipher != "none"
    }

    public static func parse(_ text: String, passphrase: String? = nil) throws -> SSHKey {
        let envelope = try envelope(text)
        let encrypted = envelope.cipher != "none"
        let section: Data
        if encrypted {
            guard let passphrase, !passphrase.isEmpty else { throw Failure.passphraseRequired }
            section = try decrypt(envelope, passphrase: passphrase)
        } else {
            guard envelope.kdf == "none" else { throw Failure.malformed }
            section = envelope.section
        }
        var reader = SSHWireReader(section)
        // Los dos "checkint" iguales: con passphrase equivocada salen distintos.
        guard let check1 = try? reader.uint32(), let check2 = try? reader.uint32(), check1 == check2 else {
            throw encrypted ? Failure.wrongPassphrase : Failure.malformed
        }
        let key: SSHKey
        do {
            key = try SSHKey(reading: &reader)
        } catch let failure as SSHKey.Failure {
            throw failure
        } catch {
            throw Failure.malformed
        }
        guard key.publicBlob == envelope.publicBlob else { throw Failure.malformed }
        // Relleno 1, 2, 3…
        for (index, byte) in reader.remaining.enumerated() where byte != UInt8(truncatingIfNeeded: index + 1) {
            throw Failure.malformed
        }
        return key
    }

    /// Sin passphrase el archivo queda en claro: solo para quien lo pida a sabiendas.
    public static func serialize(_ key: SSHKey, passphrase: String? = nil) throws -> String {
        let encrypted = !(passphrase ?? "").isEmpty
        let blockSize = encrypted ? 16 : 8
        var section = SSHWireWriter()
        let check = UInt32.random(in: .min ... .max)
        section.uint32(check)
        section.uint32(check)
        section.bytes(key.privateSection)
        var padding: UInt8 = 1
        while section.data.count % blockSize != 0 {
            section.uint8(padding)
            padding += 1
        }

        var envelope = Envelope(cipher: "none", kdf: "none", kdfOptions: Data(), publicBlob: key.publicBlob,
                                section: section.data)
        if let passphrase, encrypted { envelope = try encrypt(envelope, passphrase: passphrase) }

        var file = SSHWireWriter()
        file.bytes(magic)
        file.string(envelope.cipher)
        file.string(envelope.kdf)
        file.string(envelope.kdfOptions)
        file.uint32(1)
        file.string(envelope.publicBlob)
        file.string(envelope.section)
        let body = file.data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "\(begin)\n\(body)\n\(end)\n"
    }

    static func envelope(_ text: String) throws -> Envelope {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let start = lines.firstIndex(of: begin), let stop = lines.firstIndex(of: end), start < stop,
              let data = Data(base64Encoded: lines[(start + 1)..<stop].joined())
        else { throw Failure.notOpenSSH }
        var reader = SSHWireReader(data)
        do {
            guard try reader.bytes(magic.count) == magic else { throw Failure.notOpenSSH }
            let cipher = try reader.text(), kdf = try reader.text(), options = try reader.string()
            guard try reader.uint32() == 1 else { throw Failure.multipleKeys }
            let publicBlob = try reader.string(), section = try reader.string()
            guard reader.isAtEnd else { throw Failure.malformed }
            return Envelope(cipher: cipher, kdf: kdf, kdfOptions: options, publicBlob: publicBlob, section: section)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.malformed
        }
    }

    static func decrypt(_ envelope: Envelope, passphrase: String) throws -> Data {
        throw Failure.unsupportedCipher(envelope.cipher)
    }

    static func encrypt(_ envelope: Envelope, passphrase: String) throws -> Envelope {
        throw Failure.unsupportedCipher("aes256-ctr")
    }
}
