import Foundation
import GRDB
import Testing
@testable import TermHubCore

@Suite struct S3AccountTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func r2(_ name: String = "Fotos") -> S3Account {
        S3Account(name: name, provider: .r2, endpoint: S3Account.Provider.r2.endpoint(region: "auto", accountId: "abc123"),
                  region: "auto", accessKeyId: "AKID123", bucket: "mis-fotos")
    }

    @Test func v5MigratesV4DataKeepingRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v4")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO host (id, alias, host_name, use_bitwarden_agent, created_at, updated_at)
                    VALUES ('1', 'web', '10.0.0.5', 0, 'x', 'x');
                    INSERT INTO port_forward (id, host_alias, kind, listen_port, target_host, target_port, created_at, updated_at)
                    VALUES ('\(UUID().uuidString.lowercased())', 'web', 'local', 15432, 'db', 5432, 'x', 'x');
                    """)
            }
            try queue.close()
        }
        let database = try TermHubDatabase.open(at: url)
        #expect(try database.snapshot().hosts.map(\.alias) == ["web"])
        #expect(try database.portForwards().count == 1)
        #expect(try database.s3Accounts().isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("termhub.sqlite.v4-") && $0.hasSuffix(".bak") })

        // La BD rechaza un proveedor desconocido aunque no pase por validate().
        #expect(throws: (any Error).self) {
            try database.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO s3_account (id, name, provider, endpoint, region, access_key_id, created_at, updated_at)
                    VALUES ('x', 'n', 'gcs', 'https://a', 'r', 'k', 'x', 'x')
                    """)
            }
        }
    }

    @Test func v6AddsPublicURLKeepingAccounts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        let id = UUID()
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v5")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO s3_account (id, name, provider, endpoint, region, access_key_id, bucket, path_style,
                                            created_at, updated_at)
                    VALUES (?, 'Fotos', 'r2', 'https://abc.r2.cloudflarestorage.com', 'auto', 'AK', 'mis-fotos', 0, 'x', 'x')
                    """, arguments: [id.uuidString.lowercased()])
            }
            try queue.close()
        }
        let database = try TermHubDatabase.open(at: url)
        let accounts = try database.s3Accounts()
        #expect(accounts.map(\.id) == [id] && accounts[0].publicURL == nil)
        var account = accounts[0]
        account.publicURL = "https://cdn.ejemplo.com"
        try database.upsertS3Account(account, now: now)
        #expect(try database.s3Accounts() == [account])
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("termhub.sqlite.v5-") && $0.hasSuffix(".bak") })
    }

    @Test func publicURLValidation() throws {
        func failure(_ publicURL: String?, bucket: String? = "mis-fotos") -> S3Account.Invalid? {
            var account = r2()
            (account.publicURL, account.bucket) = (publicURL, bucket)
            do { try account.validate() } catch let error as S3Account.Invalid { return error } catch { return nil }
            return nil
        }
        for valid in ["https://cdn.ejemplo.com", "https://pub-123.r2.dev/", "https://cdn.ejemplo.com/assets"] {
            #expect(failure(valid) == nil, "\(valid)")
        }
        for invalid in ["http://cdn.ejemplo.com", "cdn.ejemplo.com", "https://", "https://u@cdn.com",
                        "https://cdn.com?x=1", "https://cdn.com/#a", "https://cdn .com", "https://cdn.com/a b"] {
            #expect(failure(invalid) == .publicURL, "\(invalid)")
        }
        #expect(failure("https://cdn.ejemplo.com", bucket: nil) == .publicURLWithoutBucket)
        var account = r2()
        account.publicURL = "https://cdn.ejemplo.com/assets//"
        #expect(account.publicBaseURL?.absoluteString == "https://cdn.ejemplo.com/assets")
    }

    @Test func crudAndSoftDelete() throws {
        let database = try TermHubDatabase.inMemory()
        var fotos = r2()
        let aws = S3Account(name: "aws", provider: .aws, endpoint: S3Account.Provider.aws.endpoint(region: "eu-west-1"),
                            region: "eu-west-1", accessKeyId: "AKIA2")
        try database.upsertS3Account(fotos, now: now)
        try database.upsertS3Account(aws, now: now)
        #expect(try database.s3Accounts() == [aws, fotos])

        fotos.bucket = nil
        fotos.pathStyle = true
        try database.upsertS3Account(fotos, now: now)
        #expect(try database.s3Accounts().last == fotos)

        try database.deleteS3Account(fotos.id, now: now)
        #expect(try database.s3Accounts() == [aws])
        // Volver a guardar la misma cuenta la revive.
        try database.upsertS3Account(fotos, now: now)
        #expect(try database.s3Accounts().count == 2)

        // Una fila editada a mano que ya no valida se omite en vez de romper la lista.
        try database.writer.write { db in
            try db.execute(sql: "UPDATE s3_account SET endpoint = 'http://inseguro' WHERE id = ?",
                           arguments: [aws.id.uuidString.lowercased()])
        }
        #expect(try database.s3Accounts() == [fotos])
        var invalid = aws
        invalid.name = ""
        #expect(throws: S3Account.Invalid.name) { try database.upsertS3Account(invalid, now: now) }
    }

    @Test func validation() throws {
        try r2().validate()
        #expect(S3Account.Provider.spaces.endpoint(region: "sfo3") == "https://sfo3.digitaloceanspaces.com")
        #expect(S3Account.Provider.aws.endpoint(region: "us-east-2") == "https://s3.us-east-2.amazonaws.com")
        #expect(S3Account.Provider.custom.defaultPathStyle && !S3Account.Provider.r2.defaultPathStyle)

        func failure(_ change: (inout S3Account) -> Void) -> S3Account.Invalid? {
            var account = r2()
            change(&account)
            do { try account.validate() } catch let error as S3Account.Invalid { return error } catch { return nil }
            return nil
        }
        for endpoint in ["http://s3.example.com", "https://s3.example.com/ruta", "https://u@s3.example.com",
                         "https://s3.example.com?x=1", "https://", "ftp://a", "https://<account-id>.r2.cloudflarestorage.com",
                         "https://a b.com"] {
            #expect(failure { $0.endpoint = endpoint } == .endpoint, "\(endpoint)")
        }
        #expect(failure { $0.endpoint = "https://minio.local:9000" } == nil)
        #expect(failure { $0.endpoint = "https://s3.example.com/" } == nil)
        #expect(failure { $0.name = "  " } == .name)
        #expect(failure { $0.name = "a\nb" } == .name)
        #expect(failure { $0.region = "US East" } == .region)
        #expect(failure { $0.region = "" } == .region)
        #expect(failure { $0.accessKeyId = "AK ID" } == .accessKeyId)
        #expect(failure { $0.accessKeyId = "" } == .accessKeyId)
        #expect(failure { $0.bucket = "ab" } == .bucket)
        #expect(failure { $0.bucket = "-malo" } == .bucket)
        #expect(failure { $0.bucket = "con/barra" } == .bucket)
        #expect(failure { $0.bucket = "con.puntos_y-guiones" } == nil)

        let client = try r2().client(secret: "s")
        #expect(client.host == "abc123.r2.cloudflarestorage.com")
    }

    @Test func credentialsInKeychain() throws {
        let credentials = S3Credentials(service: "TermHub S3 tests \(UUID().uuidString)")
        let id = UUID()
        defer { try? credentials.delete(id) }
        #expect(try credentials.secret(for: id) == nil && !credentials.hasSecret(for: id))
        try credentials.save("secreto-1", for: id)
        try credentials.save("secreto-2", for: id)
        #expect(try credentials.secret(for: id) == "secreto-2" && credentials.hasSecret(for: id))
        try credentials.delete(id)
        #expect(try credentials.secret(for: id) == nil)
        try credentials.delete(id)
    }
}
