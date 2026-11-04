import Foundation
import Testing
@testable import TermHubCore

@Suite struct KeyVaultTests {
    /// Passphrases de prueba (generadas con `bw generate`); no protegen nada real.
    static let passphrase = "r&GWM&iXG05mufOB#SupOiv^"
    static let otherPassphrase = "CsEt11sIvPm2VddsviOBfzs$"

    private func entry(_ kind: SSHKey.Kind, name: String) throws -> KeyVault.Entry {
        let key = try SSHKey.generate(kind, comment: "\(name)@prueba")
        let metadata = StoredKey(id: UUID(), name: name, type: kind.rawValue, publicBlob: key.publicBlob,
                                 comment: key.comment, confirm: true, createdAt: Date(timeIntervalSince1970: 0))
        return KeyVault.Entry(metadata: metadata, privateSection: key.privateSection)
    }

    @Test func storeAddsListsReadsAndDeletes() throws {
        let store = AgentKeyStore(service: "TermHub SSH Keys tests \(UUID().uuidString)")
        let key = try SSHKey.generate(.ed25519, comment: "store@prueba")
        let stored = try store.add(key, name: "prueba")
        defer { try? store.delete(stored.id) }

        #expect(try store.list() == [stored])
        #expect(try store.privateKey(stored.id) == key)
        try store.setConfirm(stored.id, false)
        #expect(try store.list().first?.confirm == false)
        try store.delete(stored.id)
        #expect(try store.list().isEmpty)
        #expect(throws: AgentKeyStore.Failure.notFound) { try store.privateKey(stored.id) }
    }

    @Test func vaultRoundTripsAndRejectsWrongPassphraseOrTampering() throws {
        let entries = try [entry(.ed25519, name: "a"), entry(.ecdsaP256, name: "b"), entry(.rsa, name: "c")]
        var (vault, key) = try KeyVault.create(passphrase: Self.passphrase, rounds: 1)
        try vault.seal(entries, key: key)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(KeyVault.fileName)
        try vault.write(to: file)
        try vault.write(to: file) // reemplaza sin dejar temporales
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [KeyVault.fileName])
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)

        let read = try KeyVault.read(from: file)
        #expect(read == vault)
        #expect(try read.open(key: read.unlock(passphrase: Self.passphrase)) == entries)
        #expect(throws: KeyVault.Failure.wrongPassphrase) { try read.unlock(passphrase: Self.otherPassphrase) }

        // Un byte cambiado en un ítem.
        var tampered = read
        tampered.items[1].sealed[20] ^= 1
        #expect(throws: KeyVault.Failure.corrupted) { try tampered.open(key: key) }

        // Un ítem copiado a otra bóveda (otro AAD) no abre aunque la llave sea la misma.
        var moved = read
        moved.vaultId = UUID()
        #expect(throws: KeyVault.Failure.corrupted) { try moved.open(key: key) }

        // Rondas fuera de rango en un archivo ajeno: no se deriva nada.
        var hostile = read
        hostile.kdf.rounds = 100_000
        #expect(throws: KeyVault.Failure.corrupted) { try hostile.unlock(passphrase: Self.passphrase) }
    }

    @Test func changingPassphraseKeepsItems() throws {
        let entries = try [entry(.ed25519, name: "a")]
        var (vault, key) = try KeyVault.create(passphrase: Self.passphrase, rounds: 1)
        try vault.seal(entries, key: key)
        let items = vault.items
        try vault.changePassphrase(key: key, to: Self.otherPassphrase, rounds: 1)

        #expect(vault.items == items)
        #expect(throws: KeyVault.Failure.wrongPassphrase) { try vault.unlock(passphrase: Self.passphrase) }
        #expect(try vault.open(key: vault.unlock(passphrase: Self.otherPassphrase)) == entries)
    }

    /// Configurar la carpeta en un Mac vacío o borrar una llave no vacía el respaldo, y una
    /// bóveda con otra passphrase no se sobrescribe.
    @Test func backupKeepsExistingKeysAndRefusesForeignVault() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(KeyVault.fileName)
        let first = try entry(.ed25519, name: "a"), second = try entry(.ecdsaP256, name: "b")

        #expect(try KeyVault.backup([first, second], to: file, passphrase: Self.passphrase, rounds: 1) == 2)
        // Keychain vacío (Mac nuevo): el respaldo conserva las dos.
        #expect(try KeyVault.backup([], to: file, passphrase: Self.passphrase, rounds: 1) == 2)
        let third = try entry(.ed25519, name: "c")
        #expect(try KeyVault.backup([third], to: file, passphrase: Self.passphrase, rounds: 1) == 3)
        let vault = try KeyVault.read(from: file)
        #expect(Set(try vault.open(key: vault.unlock(passphrase: Self.passphrase)).map(\.metadata.name)) == ["a", "b", "c"])

        let before = try Data(contentsOf: file)
        #expect(throws: KeyVault.Failure.foreignVault) {
            try KeyVault.backup([third], to: file, passphrase: Self.otherPassphrase, rounds: 1)
        }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func mergeSkipsKnownIdsAndKeysAndAddsNew() throws {
        let known = try entry(.ed25519, name: "conocida")
        var sameKeyOtherId = known
        sameKeyOtherId.metadata = StoredKey(id: UUID(), name: "copia", type: known.metadata.type,
                                            publicBlob: known.metadata.publicBlob, comment: "", confirm: true,
                                            createdAt: Date())
        let fresh = try entry(.ecdsaP256, name: "nueva")

        let added = KeyVault.merge(existing: [known.metadata], restored: [known, sameKeyOtherId, fresh, fresh])
        #expect(added == [fresh])
    }
}
