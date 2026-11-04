import Foundation
import Testing
@testable import TermHubCore

@Suite struct SSHKeysTests {
    /// Passphrase de prueba (generada con `bw generate`); no protege nada real.
    static let passphrase = "r&GWM&iXG05mufOB#SupOiv^"

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sshkeys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func keygen(_ arguments: [String]) async throws -> (status: Int32, output: String) {
        let result = try await RemoteFileSystem.execute("/usr/bin/ssh-keygen", arguments: arguments, input: Data(), timeout: 60)
        return (result.status, String(decoding: result.stdout + result.stderr, as: UTF8.self))
    }

    /// Escribe `text` con 0600 (ssh-keygen rechaza llaves legibles por otros).
    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
        chmod(url.path, 0o600)
    }

    @Test func mpintRoundTripsHighBitZeroAndRejectsNegative() throws {
        var writer = SSHWireWriter()
        writer.mpint(Data([0x80, 0x01]))
        writer.mpint(Data([0x00, 0x00, 0x7f]))
        writer.mpint(Data())
        #expect(writer.data == Data([0, 0, 0, 3, 0x00, 0x80, 0x01, 0, 0, 0, 1, 0x7f, 0, 0, 0, 0]))

        var reader = SSHWireReader(writer.data)
        #expect(try reader.mpint() == Data([0x80, 0x01]))
        #expect(try reader.mpint() == Data([0x7f]))
        #expect(try reader.mpint() == Data())
        #expect(reader.isAtEnd)

        var negative = SSHWireReader(Data([0, 0, 0, 1, 0xff]))
        #expect(throws: SSHWireError.invalid) { try negative.mpint() }
        // Un largo enorme no reserva memoria: falla como truncado.
        var huge = SSHWireReader(Data([0xff, 0xff, 0xff, 0xff, 1]))
        #expect(throws: SSHWireError.truncated) { try huge.string() }
    }

    @Test(arguments: ["ed25519", "ecdsa", "rsa"])
    func importsSSHKeygenKeysWithSameFingerprint(_ type: String) async throws {
        let file = try directory().appendingPathComponent(type)
        #expect(try await keygen(["-q", "-t", type, "-N", "", "-C", "prueba@\(type)", "-f", file.path]).status == 0)
        let key = try OpenSSHKeyFile.parse(String(contentsOf: file, encoding: .utf8))
        #expect(key.comment == "prueba@\(type)")
        let listed = try await keygen(["-l", "-E", "sha256", "-f", file.path]).output.split(separator: " ")
        #expect(listed.count > 1 && String(listed[1]) == key.fingerprint)
        #expect(try OpenSSHKeyFile.parse(OpenSSHKeyFile.serialize(key)) == key)
    }

    @Test(arguments: [("ed25519", 1), ("ecdsa", 16), ("rsa", 64)])
    func decryptsSSHKeygenKeysAndRejectsWrongPassphrase(_ type: String, _ rounds: Int) async throws {
        let file = try directory().appendingPathComponent(type)
        #expect(try await keygen(["-q", "-t", type, "-a", "\(rounds)", "-N", Self.passphrase, "-C", "x", "-f", file.path]).status == 0)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(try OpenSSHKeyFile.isEncrypted(text))
        #expect(throws: OpenSSHKeyFile.Failure.passphraseRequired) { try OpenSSHKeyFile.parse(text) }
        #expect(throws: OpenSSHKeyFile.Failure.wrongPassphrase) { try OpenSSHKeyFile.parse(text, passphrase: Self.passphrase + "x") }

        // Con `-a` distintos se ejerce bcrypt_pbkdf con 1, 16 y 64 rondas contra la derivación de OpenSSH.
        let key = try OpenSSHKeyFile.parse(text, passphrase: Self.passphrase)
        let listed = try await keygen(["-l", "-E", "sha256", "-f", file.path]).output.split(separator: " ")
        #expect(listed.count > 1 && String(listed[1]) == key.fingerprint)
    }

    @Test(arguments: SSHKey.Kind.allCases)
    func sshKeygenReadsExportedKeysPlainAndEncrypted(_ kind: SSHKey.Kind) async throws {
        let dir = try directory()
        let key = try SSHKey.generate(kind, comment: "termhub@prueba")
        let expected = key.publicKeyLine.split(separator: " ").prefix(2).joined(separator: " ")

        let plain = dir.appendingPathComponent("plain")
        try write(OpenSSHKeyFile.serialize(key), to: plain)
        let plainResult = try await keygen(["-y", "-f", plain.path])
        #expect(plainResult.status == 0 && plainResult.output.hasPrefix(expected))

        let encrypted = dir.appendingPathComponent("encrypted")
        try write(OpenSSHKeyFile.serialize(key, passphrase: Self.passphrase), to: encrypted)
        let decrypted = try await keygen(["-y", "-P", Self.passphrase, "-f", encrypted.path])
        #expect(decrypted.status == 0 && decrypted.output.hasPrefix(expected))
        #expect(try await keygen(["-y", "-P", "otra", "-f", encrypted.path]).status != 0)
    }

    @Test func rejectsWeakRSAAndMalformedFiles() async throws {
        let file = try directory().appendingPathComponent("rsa1024")
        #expect(try await keygen(["-q", "-t", "rsa", "-b", "1024", "-N", "", "-f", file.path]).status == 0)
        #expect(throws: SSHKey.Failure.weakKey) { try OpenSSHKeyFile.parse(String(contentsOf: file, encoding: .utf8)) }

        #expect(throws: OpenSSHKeyFile.Failure.notOpenSSH) { try OpenSSHKeyFile.parse("no es una llave") }
        let key = try OpenSSHKeyFile.serialize(SSHKey.generate(.ed25519, comment: ""))
        var lines = key.split(separator: "\n").map(String.init)
        // Cuerpo recortado: base64 válido pero estructura incompleta.
        lines[1] = String(lines[1].prefix(40))
        lines.removeSubrange(2..<(lines.count - 1))
        #expect(throws: (any Error).self) { try OpenSSHKeyFile.parse(lines.joined(separator: "\n")) }
    }

    @Test func hostileSizesFailFastInsteadOfHanging() throws {
        // `d` de 1 MB: sin el tope de tamaño, `d mod (p-1)` tardaría horas.
        let n = Data([0xc0]) + Data(repeating: 0x55, count: 255)
        #expect(throws: SSHKey.Failure.invalidKey) {
            try RSAParts(n: n, e: Data([1, 0, 1]), d: Data(repeating: 0x7f, count: 1 << 20),
                         iqmp: Data([1]), p: Data([3]), q: Data([5]))
        }
        #expect(throws: SSHKey.Failure.invalidKey) {
            try RSAParts(n: n, e: Data([2]), d: Data([1]), iqmp: Data([1]), p: Data([3]), q: Data([5]))
        }

        // 100 000 rondas de bcrypt_pbkdf serían horas de CPU: se rechaza sin derivar.
        var options = SSHWireWriter()
        options.string(Data(repeating: 1, count: 16))
        options.uint32(100_000)
        var file = SSHWireWriter()
        file.bytes(Data("openssh-key-v1".utf8) + Data([0]))
        file.string("aes256-ctr")
        file.string("bcrypt")
        file.string(options.data)
        file.uint32(1)
        file.string(try SSHKey.generate(.ed25519, comment: "").publicBlob)
        file.string(Data(repeating: 0, count: 32))
        let text = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(file.data.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"
        #expect(throws: OpenSSHKeyFile.Failure.malformed) { try OpenSSHKeyFile.parse(text, passphrase: "x") }
    }

    @Test func rsaSignatureNeedsSHA2Flag() throws {
        let key = try SSHKey.generate(.rsa, comment: "")
        #expect(throws: SSHKey.Failure.unsupportedSignature) { try key.sign(Data("x".utf8)) }
        var reader = SSHWireReader(try key.sign(Data("x".utf8), flags: SSHKey.flagRSASHA512))
        #expect(try reader.text() == "rsa-sha2-512")
        var both = SSHWireReader(try key.sign(Data("x".utf8), flags: SSHKey.flagRSASHA256 | SSHKey.flagRSASHA512))
        #expect(try both.text() == "rsa-sha2-256")
    }
}
