import Foundation
import GRDB
import Testing
@testable import TermHubCore

@Suite struct ActivityLogTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func log() throws -> ActivityLog { ActivityLog(database: try TermHubDatabase.inMemory()) }

    @Test func v7MigratesV6DataKeepingAccounts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        let id = UUID()
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v6")
            try await queue.write { db in
                try db.execute(sql: """
                    INSERT INTO s3_account (id, name, provider, endpoint, region, access_key_id, bucket, path_style,
                                            public_url, created_at, updated_at)
                    VALUES (?, 'Fotos', 'r2', 'https://abc.r2.cloudflarestorage.com', 'auto', 'AK', 'fotos', 0,
                            'https://cdn.ejemplo.com', 'x', 'x')
                    """, arguments: [id.uuidString.lowercased()])
            }
            try queue.close()
        }
        let database = try TermHubDatabase.open(at: url)
        #expect(try database.s3Accounts().map(\.publicURL) == ["https://cdn.ejemplo.com"])
        let log = ActivityLog(database: database)
        #expect(try await log.entries().isEmpty)
        try await log.append(.connection, .info, subject: "web", message: "Sesión abierta", at: now)
        #expect(try await log.entries().map(\.message) == ["Sesión abierta"])
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("termhub.sqlite.v6-") && $0.hasSuffix(".bak") })

        // La BD rechaza categorías y niveles desconocidos aunque no pasen por ActivityLog.
        #expect(throws: (any Error).self) {
            try database.writer.write { db in
                try db.execute(sql: "INSERT INTO activity_log (at, category, level, message) VALUES ('x', 'otra', 'info', 'm')")
            }
        }
        #expect(throws: (any Error).self) {
            try database.writer.write { db in
                try db.execute(sql: "INSERT INTO activity_log (at, category, level, message) VALUES ('x', 'git', 'debug', 'm')")
            }
        }
    }

    @Test func appendFiltersSearchAndLimit() async throws {
        let log = try log()
        try await log.append(.connection, .info, subject: "web", message: "Sesión abierta", at: now)
        try await log.append(.transfer, .error, subject: "web", message: "Falló la subida",
                             detail: "scp: /srv/app_1/100%.txt: Permission denied", at: now.addingTimeInterval(1))
        try await log.append(.tunnel, .warning, subject: "db", message: "Reconectando", at: now.addingTimeInterval(2))
        try await log.append(.git, .info, message: "Commit «arreglo»", at: now.addingTimeInterval(3))

        let all = try await log.entries()
        #expect(all.map(\.category) == [.git, .tunnel, .transfer, .connection])  // más nuevas primero
        #expect(all[2].at == now.addingTimeInterval(1) && all[2].detail?.contains("Permission") == true)

        #expect(try await log.entries(ActivityFilter(categories: [.transfer, .tunnel])).map(\.category) == [.tunnel, .transfer])
        #expect(try await log.entries(ActivityFilter(levels: [.error, .warning])).count == 2)
        #expect(try await log.entries(ActivityFilter(categories: [.connection], levels: [.error])).isEmpty)
        // Busca en mensaje, sujeto y detalle, sin distinguir mayúsculas ni acentos.
        #expect(try await log.entries(ActivityFilter(search: "SESIÓN")).count == 1)
        #expect(try await log.entries(ActivityFilter(search: "sesion")).count == 1)
        #expect(try await log.entries(ActivityFilter(search: "db")).map(\.message) == ["Reconectando"])
        #expect(try await log.entries(ActivityFilter(search: "permission")).count == 1)
        // % y _ se buscan literales, no como comodines.
        #expect(try await log.entries(ActivityFilter(search: "100%")).count == 1)
        #expect(try await log.entries(ActivityFilter(search: "%")).count == 1)
        #expect(try await log.entries(ActivityFilter(search: "app_1")).count == 1)
        #expect(try await log.entries(ActivityFilter(search: "_")).count == 1)
        #expect(try await log.entries(limit: 2).count == 2)
    }

    @Test func appendFlattensAndClipsFields() async throws {
        let log = try log()
        let long = String(repeating: "x", count: 5_000)
        try await log.append(.files, .error, subject: "a\nb", message: "uno\ndos\tfin " + long,
                             detail: "línea 1\nlínea 2" + String(repeating: "y", count: 20_000), at: now)
        let entry = try #require(try await log.entries().first)
        #expect(entry.subject == "a b")
        #expect(entry.message.hasPrefix("uno dos fin") && entry.message.count == ActivityLog.messageLimit)
        #expect(entry.detail?.hasPrefix("línea 1\nlínea 2") == true && entry.detail?.count == ActivityLog.detailLimit)
    }

    @Test func redactsCredentialsInURLs() async throws {
        let log = try log()
        try await log.append(.git, .error, subject: "https://ana:tok3n@git.ejemplo.com/repo.git", message: "Falló: Push",
                             detail: "fatal: unable to access 'https://ana:ghp_SECRETO@github.com/a/b.git/': 403\n"
                                + "GET https://b.s3.amazonaws.com/k?X-Amz-Credential=AKIA%2F1&X-Amz-Signature=abc123&x=1", at: now)
        let entry = try #require(try await log.entries().first)
        #expect(entry.subject == "https://***@git.ejemplo.com/repo.git")
        #expect(entry.detail?.contains("ghp_SECRETO") == false && entry.detail?.contains("https://***@github.com/a/b.git/") == true)
        #expect(entry.detail?.contains("X-Amz-Credential=***&X-Amz-Signature=***&x=1") == true)
        // Correos y rutas sin esquema no se tocan.
        #expect(ActivityLog.redacted("ana@ejemplo.com /srv/a@b") == "ana@ejemplo.com /srv/a@b")
    }

    @Test func pruneByAgeAndCountAndClear() async throws {
        let log = try log()
        for day in 0..<5 {
            try await log.append(.agent, .info, message: "día \(day)", at: now.addingTimeInterval(-Double(day) * 86_400))
        }
        // Más de 2.5 días: se van los días 3 y 4.
        #expect(try await log.prune(now: now, maxAge: 2.5 * 86_400, maxRows: 100) == 2)
        #expect(try await log.entries().map(\.message) == ["día 0", "día 1", "día 2"])
        // Por cantidad: quedan las 2 más nuevas.
        #expect(try await log.prune(now: now, maxAge: 30 * 86_400, maxRows: 2) == 1)
        #expect(try await log.entries().map(\.message) == ["día 0", "día 1"])
        #expect(try await log.prune(now: now) == 0)
        try await log.clear()
        #expect(try await log.entries().isEmpty)
    }
}
