import Foundation
import Testing
@testable import TermHubCore

@Suite struct KnownHostsTests {
    /// Llave pública de prueba (no corresponde a ningún servidor).
    static let key = "AAAAC3NzaC1lZDI1NTE5AAAAIAkEg5hOeGaNl74++K5RzzvHFAXmkHDP2lfCPEFPEdqE"
    static let fingerprint = "SHA256:wvX6O7wwWQgzXi48bjlDBu9XGAAqy7at5bu7NQdNJp4"

    private func makeFile(_ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("known_hosts")
        try Data(text.utf8).write(to: file)
        return file
    }

    @Test func parsesMarkersListsPortsAndSkipsJunk() {
        let k = Self.key
        let text = """
            # comentario
            github.com,140.82.112.3 ssh-ed25519 \(k)

            [pcsnu-core]:2222 ssh-ed25519 \(k) nota con espacios
            @cert-authority *.lan ssh-ed25519 \(k)
            @revoked malo.lan ssh-ed25519 \(k)
            @otro x.lan ssh-ed25519 \(k)
            corto ssh-ed25519
            roto ssh-ed25519 no-es-base64!!
            |1|basura ssh-ed25519 \(k)
            """
        let entries = KnownHostsFile.parse(text)
        #expect(entries.map(\.line) == [2, 4, 5, 6])
        #expect(entries[0].hosts == ["github.com", "140.82.112.3"])
        #expect(entries[0].marker == nil && entries[0].keyType == "ssh-ed25519")
        #expect(entries[1].comment == "nota con espacios")
        #expect(entries[1].matches(hostName: "pcsnu-core", port: 2222))
        #expect(!entries[1].matches(hostName: "pcsnu-core"))
        #expect(entries[2].marker == .certAuthority && entries[2].matches(hostName: "db.lan"))
        #expect(entries[3].marker == .revoked)
        #expect(entries[0].matches(hostName: "GitHub.com", port: 22))
    }

    @Test func negatedPatternWins() {
        let entry = KnownHostsFile.parse("*.lan,!secreto.lan ssh-ed25519 \(Self.key)")[0]
        #expect(entry.matches(hostName: "a.lan"))
        #expect(!entry.matches(hostName: "secreto.lan"))
    }

    @Test func fingerprintMatchesSSHKeygen() async throws {
        #expect(KnownHostsFile.parse("h ssh-ed25519 \(Self.key)")[0].fingerprint == Self.fingerprint)
        let file = try makeFile("h ssh-ed25519 \(Self.key)\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let result = try await RemoteFileSystem.execute("/usr/bin/ssh-keygen", arguments: ["-lf", file.path], input: Data())
        #expect(String(decoding: result.stdout, as: UTF8.self).contains(Self.fingerprint))
    }

    @Test func hashedLineMatchesOnlyItsHost() async throws {
        let file = try makeFile("pcsnu-core ssh-ed25519 \(Self.key)\n[otro]:2222 ssh-ed25519 \(Self.key)\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        _ = try await RemoteFileSystem.execute("/usr/bin/ssh-keygen", arguments: ["-H", "-f", file.path], input: Data())
        let entries = KnownHostsFile.parse(try String(contentsOf: file, encoding: .utf8))
        #expect(entries.count == 2 && entries.allSatisfy(\.isHashed) && entries.allSatisfy(\.hosts.isEmpty))
        #expect(entries[0].matches(hostName: "pcsnu-core"))
        #expect(entries[0].matches(hostName: "PCSNU-core"))
        #expect(!entries[0].matches(hostName: "otro"))
        #expect(entries[1].matches(hostName: "otro", port: 2222))
        #expect(!entries[1].matches(hostName: "otro"))
    }

    @Test func removeDeletesEntryAndKeepsBackup() async throws {
        let file = try makeFile("a.lan ssh-ed25519 \(Self.key)\nb.lan ssh-ed25519 \(Self.key)\n[a.lan]:2222 ssh-ed25519 \(Self.key)\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try await KnownHostsFile.remove(host: "a.lan", file: file)
        let left = KnownHostsFile.parse(try String(contentsOf: file, encoding: .utf8))
        #expect(left.flatMap(\.hosts) == ["b.lan", "[a.lan]:2222"])
        #expect(FileManager.default.fileExists(atPath: file.path + ".old"))

        try await KnownHostsFile.remove(host: "a.lan", port: 2222, file: file)
        #expect(KnownHostsFile.parse(try String(contentsOf: file, encoding: .utf8)).flatMap(\.hosts) == ["b.lan"])
    }

    @Test(arguments: ["-oProxyCommand=x", "a b", "", "a;b", "a\nb", "a/b"])
    func removeRejectsUnsafeHosts(_ host: String) async {
        #expect(!KnownHostsFile.isRemovableHost(host))
        await #expect(throws: KnownHostsFile.RemoveError.invalidHost) {
            try await KnownHostsFile.remove(host: host, file: URL(fileURLWithPath: "/nonexistent"))
        }
    }
}
