import Foundation
import Testing
@testable import TermHubCore

/// Vectores de la documentación de AWS ("Signature Calculations for the Authorization
/// Header: Transferring Payload in a Single Chunk" y "Query Parameters").
@Suite struct S3SignerTests {
    private let signer = S3Signer(key: S3AccessKey(id: "AKIAIOSFODNN7EXAMPLE",
                                                   secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
                                  region: "us-east-1")
    private let date = try! Date("2013-05-24T00:00:00Z", strategy: .iso8601)
    private let host = "examplebucket.s3.amazonaws.com"

    private func signature(_ headers: [String: String]) -> String? {
        headers["Authorization"]?.components(separatedBy: "Signature=").last
    }

    @Test func getObject() {
        let request = S3Signer.Request(method: "GET", host: host, path: "/test.txt", headers: ["Range": "bytes=0-9"])
        let headers = signer.sign(request, payloadHash: S3Signer.emptyPayloadHash, date: date)
        #expect(signature(headers) == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        #expect(headers["Authorization"]?.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,") == true)
        #expect(headers["x-amz-date"] == "20130524T000000Z")
    }

    @Test func putObject() {
        let body = Data("Welcome to Amazon S3.".utf8)
        let request = S3Signer.Request(method: "PUT", host: host, path: "/test$file.text", headers: [
            "Date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY",
        ])
        let headers = signer.sign(request, payloadHash: S3Signer.sha256Hex(body), date: date)
        #expect(signature(headers) == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
        #expect(request.url.absoluteString == "https://examplebucket.s3.amazonaws.com/test%24file.text")
    }

    @Test func queryRequests() {
        let lifecycle = S3Signer.Request(method: "GET", host: host, path: "/", query: [("lifecycle", "")])
        #expect(signature(signer.sign(lifecycle, payloadHash: S3Signer.emptyPayloadHash, date: date))
            == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543")
        let list = S3Signer.Request(method: "GET", host: host, path: "/", query: [("prefix", "J"), ("max-keys", "2")])
        #expect(signature(signer.sign(list, payloadHash: S3Signer.emptyPayloadHash, date: date))
            == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
        #expect(list.url.absoluteString == "https://\(host)/?max-keys=2&prefix=J")
    }

    @Test func presignedURL() {
        let url = signer.presign(S3Signer.Request(method: "GET", host: host, path: "/test.txt"), expires: 86400, date: date)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "X-Amz-Signature" }?.value
            == "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")
        #expect(items.first { $0.name == "X-Amz-Expires" }?.value == "86400")
        // Fuera de rango se acota a 7 días.
        let long = signer.presign(S3Signer.Request(method: "GET", host: host, path: "/a"), expires: 10_000_000, date: date)
        #expect(long.absoluteString.contains("X-Amz-Expires=604800"))
    }

    @Test func encoding() {
        #expect(S3Signer.encode("a b+c/ñ~") == "a%20b%2Bc%2F%C3%B1~")
        #expect(S3Signer.encodePath("/b/mi carpeta/x.txt") == "/b/mi%20carpeta/x.txt")
    }
}

@Suite struct S3ClientTests {
    @Test func requiresHTTPS() throws {
        let key = S3AccessKey(id: "a", secret: "b")
        #expect(throws: FileSystemError.self) {
            _ = try S3Client(endpoint: URL(string: "http://s3.example.com")!, region: "r", pathStyle: true, key: key)
        }
        #expect(throws: FileSystemError.self) {
            _ = try S3Client(endpoint: URL(string: "https://s3.example.com/algo")!, region: "r", pathStyle: true, key: key)
        }
        let client = try S3Client(endpoint: URL(string: "https://S3.Example.com:8443")!, region: "r",
                                  pathStyle: false, key: key)
        #expect(client.location(bucket: "mi-bucket", key: "a/b").host == "mi-bucket.s3.example.com:8443")
        // Con puntos rompería el certificado *.host: va en la ruta.
        #expect(client.location(bucket: "mi.bucket", key: "a").path == "/mi.bucket/a")
    }

    @Test func listsBucketsAndPages() async throws {
        let fake = FakeS3(buckets: ["datos", "fotos"])
        for key in ["a.txt", "b.txt", "docs/1.md", "docs/2.md", "docs/sub/3.md", "z/"] { fake.put("datos", key, Data(key.utf8)) }
        let client = try fake.client()
        #expect(try await client.listBuckets().map(\.name) == ["datos", "fotos"])

        let first = try await client.listObjects(bucket: "datos", prefix: "", delimiter: "/", maxKeys: 2)
        #expect(first.objects.map(\.key) == ["a.txt", "b.txt"])
        #expect(first.nextToken != nil)
        let second = try await client.listObjects(bucket: "datos", prefix: "", delimiter: "/", token: first.nextToken)
        #expect(second.prefixes == ["docs/", "z/"] && second.nextToken == nil)

        let docs = try await client.listAll(bucket: "datos", prefix: "docs/", delimiter: "/")
        #expect(docs.objects.map(\.key) == ["docs/1.md", "docs/2.md"] && docs.prefixes == ["docs/sub/"])
        #expect(docs.objects.first?.size == 9 && docs.objects.first?.modified != nil)

        let all = try await client.listAll(bucket: "datos", prefix: "", delimiter: nil, limit: 3)
        #expect(all.objects.count == 3 && all.truncated)
    }

    @Test func putGetHeadAndConditional() async throws {
        let fake = FakeS3(buckets: ["datos"])
        // Virtual-host: el bucket va en el host.
        let client = try fake.client(pathStyle: false)
        let key = "carpeta/mi archivo ñ+%?#.txt"
        try await client.put(bucket: "datos", key: key, data: Data("hola".utf8))
        #expect(fake.object("datos", key) == Data("hola".utf8))
        #expect(try await client.getData(bucket: "datos", key: key) == Data("hola".utf8))
        let head = try await client.head(bucket: "datos", key: key)
        #expect(head?.size == 4 && head?.modified != nil && head?.etag != nil)
        #expect(try await client.head(bucket: "datos", key: "no-existe") == nil)

        await #expect(throws: FileSystemError.alreadyExists("/datos/\(key)")) {
            try await client.put(bucket: "datos", key: key, data: Data(), ifNoneMatch: true)
        }
        try await client.put(bucket: "datos", key: "nuevo", data: Data(), ifNoneMatch: true)
        #expect(fake.object("datos", "nuevo") == Data())
    }

    @Test func multipartUploadAndChunkedDownload() async throws {
        let fake = FakeS3(buckets: ["datos"])
        let client = try fake.client()
        let size = S3Client.partSize * 2 + 1234
        let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let uploaded = Counter()
        var offset = 0
        try await client.upload(bucket: "datos", key: "grande.bin", progress: { uploaded.add($0) }) { count in
            // Lecturas cortas: el cliente junta hasta completar cada parte.
            let piece = payload[offset..<min(offset + min(count, 5_000_000), payload.count)]
            offset += piece.count
            return Data(piece)
        }
        #expect(fake.object("datos", "grande.bin") == payload)
        #expect(fake.partsReceived == 3 && fake.pendingUploads == 0)
        #expect(uploaded.value == Int64(size))

        let downloaded = Counter()
        var received = Data()
        try await client.download(bucket: "datos", key: "grande.bin", progress: { downloaded.add($0) }) {
            received.append($0)
        }
        #expect(received == payload && downloaded.value == Int64(size))

        // Chico: un solo PUT, sin multipart.
        try await client.upload(bucket: "datos", key: "chico.txt", read: OneShot(Data("abc".utf8)).read)
        #expect(fake.object("datos", "chico.txt") == Data("abc".utf8))
        #expect(!fake.requests.contains { $0.hasPrefix("POST datos chico") })
    }

    @Test func failedPartAbortsUpload() async throws {
        let fake = FakeS3(buckets: ["datos"])
        fake.failPart = 2
        let client = try fake.client()
        let payload = Data(count: S3Client.partSize * 2 + 10)
        await #expect(throws: FileSystemError.self) {
            try await client.upload(bucket: "datos", key: "x.bin", read: OneShot(payload).read)
        }
        #expect(fake.pendingUploads == 0 && fake.object("datos", "x.bin") == nil)
        #expect(fake.requests.contains { $0.hasPrefix("DELETE datos x.bin") })
    }

    @Test func cancellationAbortsUpload() async throws {
        let fake = FakeS3(buckets: ["datos"])
        let client = try fake.client()
        let part = Data(count: S3Client.partSize)
        let task = Task {
            var sent = 0
            try await client.upload(bucket: "datos", key: "x.bin") { _ in
                sent += 1
                if sent > 2 { try await Task.sleep(for: .seconds(30)) }
                return part
            }
        }
        while fake.partsReceived < 1 { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fake.pendingUploads == 0 && fake.object("datos", "x.bin") == nil)
    }

    @Test func copyAndBatchDelete() async throws {
        let fake = FakeS3(buckets: ["datos", "otro"])
        let client = try fake.client()
        fake.put("datos", "orig ñ.txt", Data("x".utf8))
        try await client.copy(bucket: "otro", key: "copia.txt", from: "datos", sourceKey: "orig ñ.txt")
        #expect(fake.object("otro", "copia.txt") == Data("x".utf8))
        await #expect(throws: FileSystemError.notFound("/datos/no")) {
            try await client.copy(bucket: "otro", key: "y", from: "datos", sourceKey: "no")
        }

        let keys = (0..<1500).map { "lote/\($0) & <x>" }
        for key in keys { fake.put("datos", key, Data()) }
        try await client.deleteObjects(bucket: "datos", keys: keys)
        #expect(fake.keys("datos") == ["orig ñ.txt"])
        #expect(fake.requests.filter { $0.hasPrefix("POST datos") }.count == 2)

        try await client.delete(bucket: "datos", key: "orig ñ.txt")
        #expect(fake.keys("datos").isEmpty)
    }

    @Test func errorsAreTranslated() async throws {
        let fake = FakeS3(buckets: ["datos"])
        let client = try fake.client()
        await #expect(throws: FileSystemError.notFound("/datos/falta.txt")) {
            _ = try await client.getData(bucket: "datos", key: "falta.txt")
        }
        await #expect(throws: FileSystemError.notFound("/nada")) {
            _ = try await client.listObjects(bucket: "nada", prefix: "", delimiter: "/")
        }
        await #expect(throws: FileSystemError.notFound("/datos/falta.txt")) {
            try await client.download(bucket: "datos", key: "falta.txt") { _ in }
        }

        let wrongKey = try fake.client(key: S3AccessKey(id: "OTRA", secret: "x"))
        do {
            _ = try await wrongKey.listBuckets()
            Issue.record("debió fallar")
        } catch let error as FileSystemError {
            #expect(error.message.contains("rechazó el acceso"))
            #expect(!error.message.contains("secreto"))
        }
        fake.denyAll = true
        await #expect(throws: FileSystemError.self) { _ = try await client.listBuckets() }

        let url = client.presignedURL(bucket: "datos", key: "a b.txt", expires: 3600)
        #expect(url.absoluteString.hasPrefix("https://\(fake.host)/datos/a%20b.txt?"))
        #expect(!url.absoluteString.contains(fake.key.secret))
    }
}

/// Suma de progreso desde callbacks `@Sendable`.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    func add(_ value: Int64) { lock.withLock { total += value } }
    var value: Int64 { lock.withLock { total } }
}

/// Fuente de lectura sobre unos datos fijos.
final class OneShot: @unchecked Sendable {
    private var data: Data
    init(_ data: Data) { self.data = data }
    func read(_ count: Int) -> Data {
        let piece = data.prefix(count)
        data.removeFirst(piece.count)
        return Data(piece)
    }
}
