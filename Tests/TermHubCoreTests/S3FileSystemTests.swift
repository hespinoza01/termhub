import Foundation
import Testing
@testable import TermHubCore

@Suite struct S3FileSystemTests {
    private func make(bucket: String? = nil) throws -> (FakeS3, S3FileSystem, URL) {
        let fake = FakeS3(buckets: ["datos", "otro"])
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("th-s3-\(UUID().uuidString.prefix(8))")
        let fs = S3FileSystem(client: try fake.client(), bucket: bucket, cacheDirectory: cache, cacheName: "cuenta")
        return (fake, fs, cache)
    }

    private func text(_ string: String) -> Data { Data(string.utf8) }

    @Test func listsBucketsPrefixesAndExists() async throws {
        let (fake, fs, _) = try make()
        for key in ["a.txt", "docs/", "docs/1.md", "docs/sub/2.md", "vacia/", "raro//x", ".oculto"] {
            fake.put("datos", key, text(key))
        }
        #expect(try await fs.home() == "/")
        #expect(try await fs.list("/").map(\.path) == ["/datos", "/otro"])

        let root = try await fs.list("/datos")
        #expect(root.map(\.name) == ["docs", "raro", "vacia", ".oculto", "a.txt"])
        #expect(root.first { $0.name == "a.txt" }?.size == 5)
        #expect(root.first { $0.name == "docs" }?.kind == .directory)

        // El marcador `docs/` no aparece como archivo sin nombre.
        #expect(try await fs.list("/datos/docs").map(\.name) == ["sub", "1.md"])
        #expect(try await fs.list("/datos/vacia").isEmpty)
        // `raro//x`: el segmento vacío no se puede mostrar.
        #expect(try await fs.list("/datos/raro").isEmpty)
        await #expect(throws: FileSystemError.notFound("/datos/nada")) { _ = try await fs.list("/datos/nada") }
        await #expect(throws: FileSystemError.notADirectory("/datos/a.txt")) { _ = try await fs.list("/datos/a.txt") }

        for (path, exists) in [("/datos/a.txt", true), ("/datos/docs", true), ("/datos/docs/sub", true),
                               ("/datos/vacia", true), ("/datos", true), ("/nada", false), ("/datos/nada", false)] {
            #expect(try await fs.exists(path) == exists, "\(path)")
        }

        // Cuenta con bucket fijo: no llama a ListBuckets.
        let (_, fixed, _) = try make(bucket: "datos")
        #expect(try await fixed.home() == "/datos")
        #expect(try await fixed.list("/").map(\.path) == ["/datos"])
    }

    @Test func createReadWriteRenameDelete() async throws {
        let (fake, fs, cache) = try make()
        defer { try? FileManager.default.removeItem(at: cache) }
        try await fs.createFile("/datos/nuevo.txt")
        #expect(fake.object("datos", "nuevo.txt") == Data())
        await #expect(throws: FileSystemError.alreadyExists("/datos/nuevo.txt")) { try await fs.createFile("/datos/nuevo.txt") }
        // Sin `If-None-Match` en el proveedor: igual crea (ya se revisó con HEAD).
        fake.rejectConditionalPut = true
        try await fs.createFile("/datos/otro.txt")
        #expect(fake.object("datos", "otro.txt") == Data())

        try await fs.write(text("hola"), to: "/datos/nuevo.txt", replacing: Data())
        #expect(try await fs.read("/datos/nuevo.txt", limit: 10) == text("hola"))
        await #expect(throws: FileSystemError.tooLarge(4)) { _ = try await fs.read("/datos/nuevo.txt", limit: 3) }
        await #expect(throws: FileSystemError.modifiedSinceOpened) {
            try await fs.write(text("x"), to: "/datos/nuevo.txt", replacing: text("otra cosa"))
        }
        await #expect(throws: FileSystemError.notFound("/datos/falta")) { _ = try await fs.read("/datos/falta", limit: 10) }

        let copy = try await fs.localCopy(of: "/datos/nuevo.txt")
        #expect(try Data(contentsOf: copy) == text("hola"))
        #expect(copy.path.hasPrefix(cache.path) && copy.path.hasSuffix("cuenta/datos/nuevo.txt"))
        let quarantine = try copy.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        #expect(quarantine?["LSQuarantineAgentName"] as? String == "TermHub")

        try await fs.makeDirectory("/datos/carpeta")
        #expect(fake.object("datos", "carpeta/") == Data())
        await #expect(throws: FileSystemError.alreadyExists("/datos/carpeta")) { try await fs.makeDirectory("/datos/carpeta") }
        await #expect(throws: FileSystemError.self) { try await fs.makeDirectory("/nuevo-bucket") }

        // Renombrar sin pisar: archivo y carpeta (con todo su contenido).
        fake.put("datos", "carpeta/a.txt", text("a"))
        fake.put("datos", "carpeta/sub/b.txt", text("b"))
        await #expect(throws: FileSystemError.alreadyExists("/datos/otro.txt")) {
            try await fs.rename("/datos/nuevo.txt", to: "/datos/otro.txt")
        }
        try await fs.rename("/datos/nuevo.txt", to: "/datos/carpeta/renombrado.txt")
        try await fs.rename("/datos/carpeta", to: "/datos/movida")
        #expect(fake.keys("datos") == ["movida/", "movida/a.txt", "movida/renombrado.txt", "movida/sub/b.txt", "otro.txt"])
        await #expect(throws: FileSystemError.self) { try await fs.rename("/datos/movida", to: "/datos/movida/dentro") }

        // Borrar: carpeta con contenido solo con `recursive`; nunca un bucket.
        await #expect(throws: FileSystemError.self) { try await fs.delete("/datos/movida", recursive: false) }
        try await fs.makeDirectory("/datos/vacia")
        try await fs.delete("/datos/vacia", recursive: false)
        try await fs.delete("/datos/movida", recursive: true)
        try await fs.delete("/datos/otro.txt", recursive: false)
        #expect(fake.keys("datos").isEmpty)
        await #expect(throws: FileSystemError.self) { try await fs.delete("/datos", recursive: true) }
        await #expect(throws: FileSystemError.self) { try await fs.delete("/", recursive: true) }
        await #expect(throws: FileSystemError.notFound("/datos/nada")) { try await fs.delete("/datos/nada", recursive: true) }
    }

    @Test func copyAndSearch() async throws {
        let (fake, fs, _) = try make()
        for key in ["src/Main.swift", "src/util/mainHelper.swift", "docs/MAIN.md", ".oculto/main.txt", ".git/main",
                    "node_modules/pkg/main.js", "otra/nada.txt", "star*main.txt", "util/"] {
            fake.put("datos", key, text("x"))
        }
        // Copiar entre buckets y dentro del mismo, sin pisar.
        try await fs.copy("/datos/src", to: "/otro/copia")
        #expect(fake.keys("otro") == ["copia/Main.swift", "copia/util/mainHelper.swift"])
        try await fs.copy("/datos/docs/MAIN.md", to: "/datos/docs/MAIN copia.md")
        #expect(fake.object("datos", "docs/MAIN copia.md") == text("x"))
        await #expect(throws: FileSystemError.alreadyExists("/otro/copia")) { try await fs.copy("/datos/src", to: "/otro/copia") }
        await #expect(throws: FileSystemError.self) { try await fs.copy("/datos/src", to: "/datos/src/dentro") }
        await #expect(throws: FileSystemError.notFound("/datos/nada")) { try await fs.copy("/datos/nada", to: "/datos/x") }

        let result = try await fs.search(in: "/datos", matching: "main", includeHidden: false, limit: 50)
        #expect(Set(result.entries.map(\.path)) == ["/datos/src/Main.swift", "/datos/src/util/mainHelper.swift",
                                                     "/datos/docs/MAIN.md", "/datos/docs/MAIN copia.md",
                                                     "/datos/star*main.txt"])
        #expect(!result.truncated)
        let hidden = try await fs.search(in: "/datos", matching: "main", includeHidden: true, limit: 50)
        #expect(hidden.entries.contains { $0.path == "/datos/.oculto/main.txt" })
        #expect(!hidden.entries.contains { $0.path.contains(".git/") || $0.path.contains("node_modules/") })

        let folders = try await fs.search(in: "/datos", matching: "util", includeHidden: false, limit: 50)
        #expect(folders.entries.map(\.path).sorted() == ["/datos/src/util", "/datos/util"])
        #expect(folders.entries.allSatisfy { $0.kind == .directory })

        let inside = try await fs.search(in: "/datos/src", matching: "main", includeHidden: false, limit: 50)
        #expect(inside.entries.count == 2)
        let limited = try await fs.search(in: "/datos", matching: "main", includeHidden: false, limit: 2)
        #expect(limited.entries.count == 2 && limited.truncated)
        await #expect(throws: FileSystemError.notADirectory("/datos/star*main.txt")) {
            _ = try await fs.search(in: "/datos/star*main.txt", matching: "x", includeHidden: false, limit: 5)
        }

        let url = try fs.presignedURL("/datos/docs/MAIN.md", expires: 3600)
        #expect(url.absoluteString.contains("/datos/docs/MAIN.md?") && url.absoluteString.contains("X-Amz-Expires=3600"))
    }

    @Test func publicURLOnlyForFixedBucketFiles() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fake = FakeS3()
        let base = URL(string: "https://cdn.ejemplo.com/assets")!
        let fs = S3FileSystem(client: try fake.client(), bucket: "fotos", cacheDirectory: cache, cacheName: "c",
                              publicBaseURL: base)
        #expect(fs.publicURL("/fotos/2026/día 1/a+b.jpg")?.absoluteString
                == "https://cdn.ejemplo.com/assets/2026/d%C3%ADa%201/a%2Bb.jpg")
        #expect(fs.publicURL("/otro/a.jpg") == nil)
        #expect(fs.publicURL("/fotos") == nil)
        // Sin bucket fijo no hay dominio que aplicar.
        let any = S3FileSystem(client: try fake.client(), bucket: nil, cacheDirectory: cache, cacheName: "c",
                               publicBaseURL: base)
        #expect(any.publicBaseURL == nil && any.publicURL("/fotos/a.jpg") == nil)
    }
}
