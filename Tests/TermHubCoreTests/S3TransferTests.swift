import Foundation
import Testing
@testable import TermHubCore

@Suite struct S3TransferTests {
    private func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("th-s3t-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileSystem(_ fake: FakeS3, cache: URL, name: String = "cuenta") throws -> S3FileSystem {
        S3FileSystem(client: try fake.client(), bucket: nil, cacheDirectory: cache, cacheName: name)
    }

    @Test func macToS3AndBack() async throws {
        let dir = try temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeS3(buckets: ["datos"])
        let s3 = try fileSystem(fake, cache: dir)

        // Archivo grande: multipart, con progreso hasta el total.
        let big = dir.appendingPathComponent("grande.bin")
        let payload = Data((0..<(S3Client.partSize * 2 + 77)).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: big)
        let progress = Counter()
        try await S3Transfer.transfer(from: .local, path: big.path, isDirectory: false, size: nil, to: .s3(s3),
                                      path: "/datos/grande.bin", replace: false) { progress.set($0) }
        #expect(fake.object("datos", "grande.bin") == payload)
        #expect(progress.value == Int64(payload.count) && fake.pendingUploads == 0)
        await #expect(throws: FileSystemError.alreadyExists("/datos/grande.bin")) {
            try await S3Transfer.transfer(from: .local, path: big.path, isDirectory: false, size: nil, to: .s3(s3),
                                          path: "/datos/grande.bin", replace: false) { _ in }
        }

        // Carpeta: archivos normales, carpeta vacía como marcador, sin seguir enlaces.
        let folder = dir.appendingPathComponent("proyecto")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("src/vacia"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("main".utf8).write(to: folder.appendingPathComponent("src/main.swift"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("enlace").path,
                                                   withDestinationPath: "/etc/hosts")
        try await S3Transfer.transfer(from: .local, path: folder.path, isDirectory: true, size: nil, to: .s3(s3),
                                      path: "/datos/proyecto", replace: false) { _ in }
        #expect(fake.keys("datos") == ["grande.bin", "proyecto/a.txt", "proyecto/src/main.swift", "proyecto/src/vacia/"])

        // Reemplazar la carpeta borra lo que sobraba.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.txt"))
        fake.put("datos", "proyecto/viejo.txt", Data())
        try await S3Transfer.transfer(from: .local, path: folder.path, isDirectory: true, size: nil, to: .s3(s3),
                                      path: "/datos/proyecto", replace: true) { _ in }
        #expect(fake.keys("datos") == ["grande.bin", "proyecto/src/main.swift", "proyecto/src/vacia/"])

        // Bajar: archivo y carpeta, en cuarentena; una clave con `..` no sale del destino.
        fake.put("datos", "proyecto/../fuera.txt", Data("x".utf8))
        let down = dir.appendingPathComponent("bajadas")
        try FileManager.default.createDirectory(at: down, withIntermediateDirectories: true)
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/grande.bin", isDirectory: false, size: nil, to: .local,
                                      path: down.appendingPathComponent("grande.bin").path, replace: false) { _ in }
        #expect(try Data(contentsOf: down.appendingPathComponent("grande.bin")) == payload)
        let downloadedProgress = Counter()
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/proyecto", isDirectory: true, size: nil, to: .local,
                                      path: down.appendingPathComponent("proyecto").path, replace: false) {
            downloadedProgress.set($0)
        }
        let copy = down.appendingPathComponent("proyecto")
        #expect(try String(contentsOf: copy.appendingPathComponent("src/main.swift"), encoding: .utf8) == "main")
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("src/vacia").path, isDirectory: &isDirectory)
            && isDirectory.boolValue)
        #expect(!FileManager.default.fileExists(atPath: down.appendingPathComponent("fuera.txt").path))
        #expect(downloadedProgress.value == 4)
        let quarantine = try copy.appendingPathComponent("src/main.swift")
            .resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        #expect(quarantine?["LSQuarantineAgentName"] as? String == "TermHub")

        // Sin reemplazo no se pisa, y no quedan temporales.
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .s3(s3), path: "/datos/proyecto", isDirectory: true, size: nil, to: .local,
                                          path: copy.path, replace: false) { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: down.path).sorted() == ["grande.bin", "proyecto"])
    }

    @Test func failedOrCancelledUploadsLeaveNothing() async throws {
        let dir = try temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeS3(buckets: ["datos"])
        let s3 = try fileSystem(fake, cache: dir)

        // Falla una parte: multipart abortado, sin objeto.
        let big = dir.appendingPathComponent("grande.bin")
        try Data(count: S3Client.partSize * 2 + 1).write(to: big)
        fake.failPart = 2
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .local, path: big.path, isDirectory: false, size: nil, to: .s3(s3),
                                          path: "/datos/grande.bin", replace: false) { _ in }
        }
        #expect(fake.object("datos", "grande.bin") == nil && fake.pendingUploads == 0)
        fake.failPart = nil

        // Carpeta que falla a medias sin reemplazo: se borra lo ya subido.
        let folder = dir.appendingPathComponent("carpeta")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data(count: S3Client.partSize + 1).write(to: folder.appendingPathComponent("b.bin"))
        fake.failPart = 1
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .local, path: folder.path, isDirectory: true, size: nil, to: .s3(s3),
                                          path: "/datos/carpeta", replace: false) { _ in }
        }
        #expect(fake.keys("datos").isEmpty)
        fake.failPart = nil

        // Origen que se queda sin mandar: cancelar aborta el multipart.
        let part = Data(count: S3Client.partSize)
        let task = Task {
            try await S3Transfer.bytePipe { sink in
                try await S3Transfer.write(part + part, to: sink)
                try await Task.sleep(for: .seconds(30))
            } consume: { input in
                let source = HandleSource(input, expected: nil, counter: ByteCounter { _ in })
                try await fake.client().upload(bucket: "datos", key: "colgado.bin", read: source.read)
            }
        }
        while fake.partsReceived < 1 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fake.object("datos", "colgado.bin") == nil && fake.pendingUploads == 0)

        // Origen que falla o que se corta antes del tamaño esperado: nunca queda un objeto.
        struct Broken: Error {}
        await #expect(throws: Broken.self) {
            try await S3Transfer.bytePipe { sink in
                try await S3Transfer.write(Data(count: 100), to: sink)
                throw Broken()
            } consume: { input in
                let source = HandleSource(input, expected: 1000, counter: ByteCounter { _ in })
                try await fake.client().upload(bucket: "datos", key: "roto.bin", read: source.read)
            }
        }
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.bytePipe { sink in
                try await S3Transfer.write(Data(count: 100), to: sink)
            } consume: { input in
                let source = HandleSource(input, expected: 1000, counter: ByteCounter { _ in })
                try await fake.client().upload(bucket: "datos", key: "corto.bin", read: source.read)
            }
        }
        #expect(fake.keys("datos").isEmpty)
    }

    @Test func betweenBuckets() async throws {
        let dir = try temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeS3(buckets: ["datos", "otro"])
        let other = FakeS3(buckets: ["lejos"])
        let s3 = try fileSystem(fake, cache: dir)
        let far = try fileSystem(other, cache: dir, name: "otra-cuenta")
        fake.put("datos", "a.txt", Data("a".utf8))
        fake.put("datos", "dir/b.txt", Data("b".utf8))
        fake.put("datos", "dir/sub/", Data())

        // Misma cuenta: copia en el servidor (sin GET).
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/dir", isDirectory: true, size: nil, to: .s3(s3),
                                      path: "/otro/dir", replace: false) { _ in }
        #expect(fake.keys("otro") == ["dir/b.txt", "dir/sub/"])
        #expect(!fake.requests.contains { $0.hasPrefix("GET datos dir/") })
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .s3(s3), path: "/datos/dir", isDirectory: true, size: nil, to: .s3(s3),
                                          path: "/datos/dir/dentro", replace: false) { _ in }
        }

        // Otra cuenta: los bytes pasan por este Mac.
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/a.txt", isDirectory: false, size: nil, to: .s3(far),
                                      path: "/lejos/a.txt", replace: false) { _ in }
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/dir", isDirectory: true, size: nil, to: .s3(far),
                                      path: "/lejos/dir", replace: false) { _ in }
        #expect(other.keys("lejos") == ["a.txt", "dir/b.txt", "dir/sub/"])
        #expect(other.object("lejos", "a.txt") == Data("a".utf8))
        #expect(await S3Transfer.size(of: "/datos/dir", in: s3) == 1)
    }
}

@Suite struct S3ReplaceSafetyTests {
    @Test func replaceNeverDeletesMoreThanConfirmed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("th-s3r-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeS3(buckets: ["datos"])
        let s3 = S3FileSystem(client: try fake.client(), bucket: nil, cacheDirectory: dir, cacheName: "c")
        let file = dir.appendingPathComponent("report")
        try Data("nuevo".utf8).write(to: file)

        // Objeto y carpeta homónimos: reemplazar el archivo no toca la carpeta.
        fake.put("datos", "report", Data("viejo".utf8))
        fake.put("datos", "report/2024/a.txt", Data("a".utf8))
        try await S3Transfer.transfer(from: .local, path: file.path, isDirectory: false, size: nil, to: .s3(s3),
                                      path: "/datos/report", replace: true) { _ in }
        #expect(fake.keys("datos") == ["report", "report/2024/a.txt"])
        #expect(fake.object("datos", "report") == Data("nuevo".utf8))

        // Solo había carpeta (lo que el usuario vio): el archivo la reemplaza.
        fake.put("datos", "solo/x.txt", Data())
        try await S3Transfer.transfer(from: .local, path: file.path, isDirectory: false, size: nil, to: .s3(s3),
                                      path: "/datos/solo", replace: true) { _ in }
        #expect(fake.keys("datos").filter { $0.hasPrefix("solo") } == ["solo"])

        // Reemplazar una carpeta con algo que está dentro de ella: rechazado sin borrar nada.
        fake.put("datos", "fotos/fotos/1.jpg", Data())
        fake.put("datos", "fotos/otra.jpg", Data())
        await #expect(throws: FileSystemError.failed("No se puede reemplazar una carpeta con algo que está dentro de ella.")) {
            try await S3Transfer.transfer(from: .s3(s3), path: "/datos/fotos/fotos", isDirectory: true, size: nil,
                                          to: .s3(s3), path: "/datos/fotos", replace: true) { _ in }
        }
        #expect(fake.object("datos", "fotos/otra.jpg") != nil && fake.object("datos", "fotos/fotos/1.jpg") != nil)

        // Una subcarpeta local ilegible aborta: con reemplazo no borra lo que no pudo leer.
        let folder = dir.appendingPathComponent("proyecto")
        let secret = folder.appendingPathComponent("privado")
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: secret.appendingPathComponent("x"))
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: secret.path) }
        fake.put("datos", "proyecto/privado/x", Data("x".utf8))
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .local, path: folder.path, isDirectory: true, size: nil, to: .s3(s3),
                                          path: "/datos/proyecto", replace: true) { _ in }
        }
        #expect(fake.object("datos", "proyecto/privado/x") != nil)
    }
}

@Suite(.serialized) struct S3ServerTransferTests {
    @Test func serverToS3AndBack() async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-s3s-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let sshd = try TestSSHD.start(in: dir) else {
            Issue.record("sshd local no arrancó")
            return
        }
        defer { sshd.stop() }
        let socket = dir.appendingPathComponent("m.sock").path
        let master = MasterConnection(alias: "t", controlPath: socket, environment: ProcessInfo.processInfo.environment,
                                      extraArguments: ["-F", sshd.config.path])
        defer { master.close() }
        let state = await master.open(passwordAuth: false)
        try #require(state == .ready, "\(state)")
        let remote = RemoteFileSystem(alias: "t", controlPath: socket, cacheDirectory: dir.appendingPathComponent("cache"))
        let root = dir.appendingPathComponent("server")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("carpeta/sub"), withIntermediateDirectories: true)
        let payload = Data((0..<(S3Client.partSize + 999)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try payload.write(to: root.appendingPathComponent("grande.bin"))
        try Data("hola".utf8).write(to: root.appendingPathComponent("carpeta/sub/hola.txt"))

        let fake = FakeS3(buckets: ["datos"])
        let s3 = S3FileSystem(client: try fake.client(), bucket: nil, cacheDirectory: dir, cacheName: "cuenta")

        // Servidor → S3: archivo en streaming (multipart) y carpeta.
        let progress = Counter()
        try await S3Transfer.transfer(from: .remote(remote), path: root.appendingPathComponent("grande.bin").path,
                                      isDirectory: false, size: Int64(payload.count), to: .s3(s3),
                                      path: "/datos/grande.bin", replace: false) { progress.set($0) }
        #expect(fake.object("datos", "grande.bin") == payload)
        #expect(progress.value == Int64(payload.count))
        try await S3Transfer.transfer(from: .remote(remote), path: root.appendingPathComponent("carpeta").path,
                                      isDirectory: true, size: nil, to: .s3(s3), path: "/datos/carpeta",
                                      replace: false) { _ in }
        #expect(fake.keys("datos") == ["carpeta/sub/hola.txt", "grande.bin"])

        // Tamaño equivocado (el archivo cambió): no se sube nada.
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .remote(remote), path: root.appendingPathComponent("grande.bin").path,
                                          isDirectory: false, size: 10, to: .s3(s3), path: "/datos/mal.bin",
                                          replace: false) { _ in }
        }
        #expect(fake.object("datos", "mal.bin") == nil && fake.pendingUploads == 0)

        // S3 → servidor: archivo y carpeta, sin pisar.
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/grande.bin", isDirectory: false, size: nil,
                                      to: .remote(remote), path: root.appendingPathComponent("copia.bin").path,
                                      replace: false) { _ in }
        #expect(try Data(contentsOf: root.appendingPathComponent("copia.bin")) == payload)
        await #expect(throws: FileSystemError.self) {
            try await S3Transfer.transfer(from: .s3(s3), path: "/datos/grande.bin", isDirectory: false, size: nil,
                                          to: .remote(remote), path: root.appendingPathComponent("copia.bin").path,
                                          replace: false) { _ in }
        }
        try await S3Transfer.transfer(from: .s3(s3), path: "/datos/carpeta", isDirectory: true, size: nil,
                                      to: .remote(remote), path: root.appendingPathComponent("vuelta").path,
                                      replace: false) { _ in }
        #expect(try String(contentsOf: root.appendingPathComponent("vuelta/sub/hola.txt"), encoding: .utf8) == "hola")
        // Sin temporales sueltos en el servidor.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            == ["carpeta", "copia.bin", "grande.bin", "vuelta"])
    }
}

extension Counter {
    /// Para callbacks que ya traen el total acumulado.
    func set(_ value: Int64) {
        let delta = value - self.value
        add(delta)
    }
}
