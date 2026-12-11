import CryptoKit
import Foundation
import Testing
@testable import TermHubCore

/// Servidor = este Mac por un sshd local: las rutas "remotas" son carpetas temporales.
@Suite(.serialized) struct SFTPIntegrationTests {
    struct Fixture {
        let dir: URL
        let sshd: TestSSHD
        let master: MasterConnection
        let remote: RemoteFileSystem
        let local: URL
        let server: URL

        func close() {
            master.close()
            sshd.stop()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func fixture() async throws -> Fixture? {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-sftp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let sshd = try TestSSHD.start(in: dir) else {
            Issue.record("sshd local no arrancó")
            return nil
        }
        let socket = dir.appendingPathComponent("m.sock").path
        let master = MasterConnection(alias: "t", controlPath: socket, environment: ProcessInfo.processInfo.environment,
                                      extraArguments: ["-F", sshd.config.path])
        let state = await master.open(passwordAuth: false)
        #expect(state == .ready, "\(state)")
        let local = dir.appendingPathComponent("local"), server = dir.appendingPathComponent("server")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        let remote = RemoteFileSystem(alias: "t", controlPath: socket, cacheDirectory: dir.appendingPathComponent("cache"))
        return Fixture(dir: dir, sshd: sshd, master: master, remote: remote, local: local, server: server)
    }

    private func randomFile(_ url: URL, bytes: Int) throws {
        var generator = SystemRandomNumberGenerator()
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { buffer in
            for index in stride(from: 0, to: bytes, by: 8) {
                var value = generator.next()
                withUnsafeBytes(of: &value) { raw in
                    for offset in 0..<min(8, bytes - index) { buffer[index + offset] = raw[offset] }
                }
            }
        }
        try data.write(to: url)
    }

    private func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    final class Bytes: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func set(_ bytes: Int64) { lock.withLock { value = bytes } }
        var current: Int64 { lock.withLock { value } }
    }

    @Test func masterOpensChecksAndCloses() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        #expect(await f.master.check())
        #expect(try await f.remote.home().hasPrefix("/"))
        f.master.close()
        #expect(f.master.state == .closed)
        #expect(!FileManager.default.fileExists(atPath: f.master.controlPath))
    }

    @Test func remoteFileOperations() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let base = f.server.path
        let folder = FilePaths.join(base, "nueva carpeta")
        try await f.remote.makeDirectory(folder)
        await #expect(throws: FileSystemError.alreadyExists(folder)) { try await f.remote.makeDirectory(folder) }
        #expect(try await f.remote.exists(folder))
        try Data("x".utf8).write(to: f.server.appendingPathComponent("a.txt"))
        try Data("y".utf8).write(to: f.server.appendingPathComponent("b.txt"))
        let a = FilePaths.join(base, "a.txt"), b = FilePaths.join(base, "b.txt")
        await #expect(throws: FileSystemError.alreadyExists(b)) { try await f.remote.rename(a, to: b) }
        try await f.remote.rename(a, to: FilePaths.join(folder, "a'1.txt"))
        #expect(!(try await f.remote.exists(a)))
        await #expect(throws: (any Error).self) { try await f.remote.delete(folder, recursive: false) }
        try await f.remote.delete(folder, recursive: true)
        #expect(!(try await f.remote.exists(folder)))
        await #expect(throws: (any Error).self) { try await f.remote.delete("/", recursive: true) }
    }

    @Test func largeBinaryRoundTrip() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let source = f.local.appendingPathComponent("datos.bin")
        try randomFile(source, bytes: 20 * 1024 * 1024)
        let uploaded = Bytes()
        let remotePath = FilePaths.join(f.server.path, "subido.bin")
        try await FileTransfer.upload(source, to: f.remote, path: remotePath, replace: false) { uploaded.set($0) }
        #expect(uploaded.current == 20 * 1024 * 1024)
        #expect(try sha(f.server.appendingPathComponent("subido.bin")) == sha(source))
        // Sin reemplazar: el destino existente no se pisa.
        await #expect(throws: FileSystemError.alreadyExists(remotePath)) {
            try await FileTransfer.upload(source, to: f.remote, path: remotePath, replace: false) { _ in }
        }

        let downloaded = Bytes()
        let target = f.local.appendingPathComponent("bajado.bin")
        try await FileTransfer.download(from: f.remote, path: remotePath, isDirectory: false, to: target, replace: false) {
            downloaded.set($0)
        }
        #expect(downloaded.current == 20 * 1024 * 1024)
        #expect(try sha(target) == sha(source))
        #expect(try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.local.path).sorted() == ["bajado.bin", "datos.bin"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.server.path) == ["subido.bin"])
    }

    @Test func directoryRoundTripAndReplace() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let tree = f.local.appendingPathComponent("mi proyecto")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("sub carpeta/más"), withIntermediateDirectories: true)
        try Data("hola".utf8).write(to: tree.appendingPathComponent("léeme.txt"))
        try Data("dentro".utf8).write(to: tree.appendingPathComponent("sub carpeta/más/archivo con espacios.txt"))

        let remotePath = FilePaths.join(f.server.path, "copia")
        try await FileTransfer.upload(tree, to: f.remote, path: remotePath, replace: false) { _ in }
        #expect(try String(contentsOf: f.server.appendingPathComponent("copia/sub carpeta/más/archivo con espacios.txt"),
                           encoding: .utf8) == "dentro")
        #expect(!FileManager.default.fileExists(atPath: f.server.appendingPathComponent("copia/._léeme.txt").path))

        // Reemplazar: el contenido viejo desaparece y no quedan temporales.
        try Data("viejo".utf8).write(to: f.server.appendingPathComponent("copia/sobrante.txt"))
        try await FileTransfer.upload(tree, to: f.remote, path: remotePath, replace: true) { _ in }
        #expect(!FileManager.default.fileExists(atPath: f.server.appendingPathComponent("copia/sobrante.txt").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.server.path) == ["copia"])

        let back = f.local.appendingPathComponent("de vuelta")
        try await FileTransfer.download(from: f.remote, path: remotePath, isDirectory: true, to: back, replace: false) { _ in }
        #expect(try String(contentsOf: back.appendingPathComponent("léeme.txt"), encoding: .utf8) == "hola")
        #expect(try String(contentsOf: back.appendingPathComponent("sub carpeta/más/archivo con espacios.txt"),
                           encoding: .utf8) == "dentro")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.local.path).sorted() == ["de vuelta", "mi proyecto"])
    }

    @Test func cancelledTransfersLeaveNothingBehind() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let big = f.server.appendingPathComponent("grande.bin")
        try randomFile(big, bytes: 64 * 1024 * 1024)
        let target = f.local.appendingPathComponent("grande.bin")
        let download = Task {
            try await FileTransfer.download(from: f.remote, path: big.path, isDirectory: false, to: target, replace: false) { bytes in
                if bytes > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        // El progreso corre en otro hilo: se cancela desde aquí apenas hay bytes.
        try await Task.sleep(for: .milliseconds(50))
        download.cancel()
        let result = await download.result
        if case .success = result { Issue.record("la descarga terminó antes de cancelarse; archivo muy chico") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.local.path).isEmpty)

        let source = f.local.appendingPathComponent("subir.bin")
        try randomFile(source, bytes: 64 * 1024 * 1024)
        let upload = Task {
            try await FileTransfer.upload(source, to: f.remote, path: FilePaths.join(f.server.path, "subir.bin"),
                                          replace: false) { _ in }
        }
        try await Task.sleep(for: .milliseconds(50))
        upload.cancel()
        _ = await upload.result
        try await Task.sleep(for: .milliseconds(500))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.server.path) == ["grande.bin"])
    }
}

extension SFTPIntegrationTests {
    /// Servidor a servidor: origen y destino son dos carpetas del mismo sshd, cada una por su
    /// propia conexión (dos ssh unidos por una tubería en este Mac).
    @Test func relayFileAndDirectory() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let a = f.server.appendingPathComponent("a"), b = f.server.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)

        let big = a.appendingPathComponent("datos.bin")
        try randomFile(big, bytes: 20 * 1024 * 1024)
        let progress = Bytes()
        try await FileTransfer.relay(from: f.remote, path: big.path, isDirectory: false, size: 20 * 1024 * 1024,
                                     to: f.remote, path: FilePaths.join(b.path, "datos.bin"), replace: false) { progress.set($0) }
        #expect(try sha(b.appendingPathComponent("datos.bin")) == sha(big))
        #expect(progress.current == 20 * 1024 * 1024)

        let tree = a.appendingPathComponent("mi proyecto")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("sub carpeta/más"), withIntermediateDirectories: true)
        try Data("dentro".utf8).write(to: tree.appendingPathComponent("sub carpeta/más/archivo con espacios.txt"))
        try await FileTransfer.relay(from: f.remote, path: tree.path, isDirectory: true, size: nil,
                                     to: f.remote, path: FilePaths.join(b.path, "copia"), replace: false) { _ in }
        #expect(try String(contentsOf: b.appendingPathComponent("copia/sub carpeta/más/archivo con espacios.txt"),
                           encoding: .utf8) == "dentro")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.path).sorted() == ["copia", "datos.bin"])
    }

    @Test func relayConflictAndCancelLeaveNothingBehind() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let a = f.server.appendingPathComponent("a"), b = f.server.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let small = a.appendingPathComponent("nota.txt")
        try Data("nuevo".utf8).write(to: small)
        try Data("viejo".utf8).write(to: b.appendingPathComponent("nota.txt"))

        // Sin reemplazar: falla con alreadyExists y el destino queda igual.
        do {
            try await FileTransfer.relay(from: f.remote, path: small.path, isDirectory: false, size: 5,
                                         to: f.remote, path: FilePaths.join(b.path, "nota.txt"), replace: false) { _ in }
            Issue.record("debía fallar")
        } catch let error as FileSystemError {
            #expect(error == .alreadyExists(FilePaths.join(b.path, "nota.txt")), "\(error)")
        }
        #expect(try String(contentsOf: b.appendingPathComponent("nota.txt"), encoding: .utf8) == "viejo")

        // Origen inexistente: el error es el del origen, no el del destino incompleto.
        do {
            try await FileTransfer.relay(from: f.remote, path: a.appendingPathComponent("no-existe").path, isDirectory: false,
                                         size: 5, to: f.remote, path: FilePaths.join(b.path, "x"), replace: false) { _ in }
            Issue.record("debía fallar")
        } catch let error as FileSystemError {
            #expect(error == .notFound(a.appendingPathComponent("no-existe").path), "\(error)")
        }

        // Origen de 0 bytes que no se puede leer, con reemplazo: el destino no se toca.
        let unreadable = a.appendingPathComponent("vacio.txt")
        try Data().write(to: unreadable)
        chmod(unreadable.path, 0)
        defer { chmod(unreadable.path, 0o644) }
        do {
            try await FileTransfer.relay(from: f.remote, path: unreadable.path, isDirectory: false, size: 0,
                                         to: f.remote, path: FilePaths.join(b.path, "nota.txt"), replace: true) { _ in }
            Issue.record("debía fallar")
        } catch {}
        #expect(try String(contentsOf: b.appendingPathComponent("nota.txt"), encoding: .utf8) == "viejo")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.path) == ["nota.txt"])

        // Cancelar a mitad: no quedan temporales en el destino.
        let big = a.appendingPathComponent("grande.bin")
        try randomFile(big, bytes: 64 * 1024 * 1024)
        let relay = Task {
            try await FileTransfer.relay(from: f.remote, path: big.path, isDirectory: false, size: 64 * 1024 * 1024,
                                         to: f.remote, path: FilePaths.join(b.path, "grande.bin"), replace: false) { _ in }
        }
        try await Task.sleep(for: .milliseconds(80))
        relay.cancel()
        if case .success = await relay.result { Issue.record("el relay terminó antes de cancelarse") }
        try await Task.sleep(for: .milliseconds(500))
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.path) == ["nota.txt"])
    }
}

extension SFTPIntegrationTests {
    struct TimedOut: Error {}

    /// Falla en vez de colgar la suite si `operation` no termina a tiempo.
    private func within<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func entries(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    /// El origen manda parte de los datos y falla: `pipe` termina (sin colgarse esperando al
    /// destino) y el error informado es el del origen, no el del destino cortado.
    @Test func pipeSourceFailingMidStreamReportsSourceError() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let out = f.server.appendingPathComponent("out.bin")
        let source = "head -c 4000000 /dev/zero; exit 9"
        let destination = "cat > \(RemoteFileSystem.quoted(out.path))"
        do {
            try await within(30) {
                try await FileTransfer.pipe(from: f.remote, script: source, paths: [], to: f.remote,
                                            script: destination, paths: [out.path]) { _ in }
            }
            Issue.record("debía fallar")
        } catch let error as FileSystemError {
            #expect(error == .failed("El servidor respondió con código 9."), "\(error)")
        }
    }

    /// Cancelar `pipe` desde fuera corta los dos ssh y relanza la cancelación.
    @Test func pipeExternalCancelStopsBothSides() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let out = f.server.appendingPathComponent("out.bin")
        let started = Date()
        let task = Task {
            try await FileTransfer.pipe(from: f.remote, script: "cat /dev/zero", paths: [], to: f.remote,
                                        script: "cat > \(RemoteFileSystem.quoted(out.path))", paths: [out.path]) { _ in }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = try await within(30) { await task.result }
        if case .success = result { Issue.record("un flujo infinito no puede terminar bien") }
        #expect(Date().timeIntervalSince(started) < 30)
    }

    /// El destino rechaza el archivo (no llega al tamaño esperado): con reemplazo, el
    /// original queda intacto y no quedan temporales.
    @Test func relayIncompleteFileKeepsOriginal() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let a = f.server.appendingPathComponent("a"), b = f.server.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("nuevo".utf8).write(to: a.appendingPathComponent("nota.txt"))
        try Data("viejo".utf8).write(to: b.appendingPathComponent("nota.txt"))
        do {
            try await within(30) {
                try await FileTransfer.relay(from: f.remote, path: a.appendingPathComponent("nota.txt").path,
                                             isDirectory: false, size: 15, to: f.remote,
                                             path: FilePaths.join(b.path, "nota.txt"), replace: true) { _ in }
            }
            Issue.record("debía fallar")
        } catch let error as FileSystemError {
            #expect(error == .failed("El archivo no llegó completo al servidor; el original quedó intacto."), "\(error)")
        }
        #expect(try String(contentsOf: b.appendingPathComponent("nota.txt"), encoding: .utf8) == "viejo")
        #expect(try entries(b) == ["nota.txt"])
    }

    /// Carpeta cuyo origen falla (un archivo ilegible: `tar -c` termina con error aunque el
    /// destino extraiga lo demás): con reemplazo, la carpeta de destino no se toca.
    @Test func relayDirectoryWithFailingSourceKeepsDestination() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let a = f.server.appendingPathComponent("a"), b = f.server.appendingPathComponent("b")
        let tree = a.appendingPathComponent("proyecto")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b.appendingPathComponent("proyecto"), withIntermediateDirectories: true)
        try Data("viejo".utf8).write(to: b.appendingPathComponent("proyecto/leeme.txt"))
        try Data("nuevo".utf8).write(to: tree.appendingPathComponent("leeme.txt"))
        let secret = tree.appendingPathComponent("secreto.txt")
        try Data("x".utf8).write(to: secret)
        chmod(secret.path, 0)
        defer { chmod(secret.path, 0o644) }
        do {
            try await within(30) {
                try await FileTransfer.relay(from: f.remote, path: tree.path, isDirectory: true, size: nil,
                                             to: f.remote, path: FilePaths.join(b.path, "proyecto"), replace: true) { _ in }
            }
            Issue.record("debía fallar")
        } catch is TimedOut {
            Issue.record("el relay se colgó")
        } catch {}
        #expect(try String(contentsOf: b.appendingPathComponent("proyecto/leeme.txt"), encoding: .utf8) == "viejo")
        #expect(try entries(b.appendingPathComponent("proyecto")) == ["leeme.txt"])
        #expect(try entries(b) == ["proyecto"])
    }

    /// Cancelar una carpeta a mitad: ni destino ni temporales.
    @Test func relayDirectoryCancelLeavesNothingBehind() async throws {
        guard let f = try await fixture() else { return }
        defer { f.close() }
        let a = f.server.appendingPathComponent("a"), b = f.server.appendingPathComponent("b")
        let tree = a.appendingPathComponent("pesada")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try randomFile(tree.appendingPathComponent("uno.bin"), bytes: 48 * 1024 * 1024)
        try randomFile(tree.appendingPathComponent("dos.bin"), bytes: 48 * 1024 * 1024)
        let relay = Task {
            try await FileTransfer.relay(from: f.remote, path: tree.path, isDirectory: true, size: nil,
                                         to: f.remote, path: FilePaths.join(b.path, "pesada"), replace: false) { _ in }
        }
        try await Task.sleep(for: .milliseconds(80))
        relay.cancel()
        let result = try await within(30) { await relay.result }
        if case .success = result { Issue.record("el relay terminó antes de cancelarse") }
        try await Task.sleep(for: .milliseconds(500))
        #expect(try entries(b) == [])
    }
}

@Suite struct LocalFileOperationTests {
    @Test func makeRenameDeleteExists() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fs = LocalFileSystem()
        let folder = dir.appendingPathComponent("carpeta").path
        try await fs.makeDirectory(folder)
        await #expect(throws: FileSystemError.alreadyExists(folder)) { try await fs.makeDirectory(folder) }
        let a = dir.appendingPathComponent("a").path, b = dir.appendingPathComponent("b").path
        try Data("a".utf8).write(to: URL(fileURLWithPath: a))
        try Data("b".utf8).write(to: URL(fileURLWithPath: b))
        await #expect(throws: FileSystemError.alreadyExists(b)) { try await fs.rename(a, to: b) }
        try await fs.rename(a, to: FilePaths.join(folder, "a"))
        #expect(!(try await fs.exists(a)))
        // Enlace roto: existe, y borrarlo no toca su destino.
        let link = dir.appendingPathComponent("enlace").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/no/existe")
        #expect(try await fs.exists(link))
        try await fs.delete(link, recursive: false)
        await #expect(throws: (any Error).self) { try await fs.delete(folder, recursive: false) }
        try await fs.delete(folder, recursive: true)
        #expect(!(try await fs.exists(folder)))
        await #expect(throws: (any Error).self) { try await fs.delete("/", recursive: true) }
    }
}

@MainActor @Suite struct TransferQueueTests {
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        var existing: Set<String>
        private(set) var transferred: [(String, Bool)] = []
        private(set) var running = 0
        private(set) var maxRunning = 0

        init(existing: Set<String>) { self.existing = existing }

        func begin() { lock.withLock { running += 1; maxRunning = max(maxRunning, running) } }
        func end(_ destination: String, replace: Bool) {
            lock.withLock {
                running -= 1
                transferred.append((destination, replace))
                existing.insert(destination)
            }
        }
        func exists(_ path: String) -> Bool { lock.withLock { existing.contains(path) } }
    }

    private func queue(_ fake: Fake) -> TransferQueue {
        TransferQueue(operations: .init(
            exists: { _, path in fake.exists(path) },
            transfer: { _, destination, replace, progress in
                fake.begin()
                try await Task.sleep(for: .milliseconds(50))
                progress(10)
                fake.end(destination, replace: replace)
            }))
    }

    private func job(_ name: String) -> TransferJob {
        TransferJob(from: .local, to: .host("srv"), source: "/local/\(name)", destinationDirectory: "/srv",
                    destinationName: name, isDirectory: false, total: 10)
    }

    private func waitIdle(_ queue: TransferQueue) async {
        for _ in 0..<200 where queue.hasActiveTransfers { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func runsTwoAtATime() async {
        let fake = Fake(existing: [])
        let queue = queue(fake)
        queue.enqueue((1...5).map { job("f\($0)") })
        await waitIdle(queue)
        #expect(queue.jobs.allSatisfy { $0.state == .done })
        #expect(fake.maxRunning == 2)
    }

    @Test func conflictsSkipReplaceAndKeepBoth() async {
        let fake = Fake(existing: ["/srv/a.txt", "/srv/b.txt", "/srv/c.txt", "/srv/c (2).txt"])
        let queue = queue(fake)
        var asked: [String] = []
        queue.resolver = { job in
            asked.append(job.destinationName)
            return switch job.destinationName {
            case "a.txt": ConflictDecision(choice: .skip, applyToAll: false)
            case "b.txt": ConflictDecision(choice: .replace, applyToAll: false)
            default: ConflictDecision(choice: .keepBoth, applyToAll: false)
            }
        }
        queue.enqueue([job("a.txt"), job("b.txt"), job("c.txt")])
        await waitIdle(queue)
        #expect(queue.jobs.map(\.state) == [.skipped, .done, .done])
        #expect(queue.jobs[2].destinationName == "c (3).txt")
        let transferred = Dictionary(fake.transferred.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
        #expect(transferred["/srv/b.txt"] == true)
        #expect(transferred["/srv/c (3).txt"] == false)
        #expect(asked.sorted() == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func applyToAllAsksOnce() async {
        let fake = Fake(existing: ["/srv/x1", "/srv/x2", "/srv/x3"])
        let queue = queue(fake)
        var asked = 0
        queue.resolver = { _ in
            asked += 1
            return ConflictDecision(choice: .skip, applyToAll: true)
        }
        queue.enqueue([job("x1"), job("x2"), job("x3")])
        await waitIdle(queue)
        #expect(asked == 1)
        #expect(queue.jobs.allSatisfy { $0.state == .skipped })
    }

    /// `onCompleted` avisa cada estado final exactamente una vez, también lo cancelado en la cola.
    @Test func completedFiresOncePerFinalState() async {
        let fake = Fake(existing: ["/srv/dup"])
        let queue = TransferQueue(operations: .init(
            exists: { _, path in fake.exists(path) },
            transfer: { job, destination, replace, _ in
                if job.name == "bad" { throw FileSystemError.failed("sin permiso") }
                try await Task.sleep(for: .milliseconds(job.name == "slow" ? 2_000 : 30))
                fake.end(destination, replace: replace)
            }), maxConcurrent: 1)
        queue.resolver = { _ in ConflictDecision(choice: .skip, applyToAll: false) }
        var completed: [String: [TransferJob.State]] = [:]
        queue.onCompleted = { job, _ in completed[job.name, default: []].append(job.state) }
        let jobs = ["ok", "dup", "bad", "slow", "queued"].map(job)
        queue.enqueue(jobs)
        queue.cancel(jobs[4].id)
        for _ in 0..<200 {
            if case .running = queue.jobs[3].state { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        queue.cancel(jobs[3].id)
        await waitIdle(queue)
        #expect(completed["ok"] == [.done])
        #expect(completed["dup"] == [.skipped])
        #expect(completed["bad"] == [.failed("sin permiso")])
        #expect(completed["slow"] == [.cancelled])
        #expect(completed["queued"] == [.cancelled])
    }

    @Test func numberedNames() {
        #expect(TransferQueue.numberedName("foto.jpg", 2, isDirectory: false) == "foto (2).jpg")
        #expect(TransferQueue.numberedName("archivo.tar.gz", 3, isDirectory: false) == "archivo.tar (3).gz")
        #expect(TransferQueue.numberedName(".bashrc", 2, isDirectory: false) == ".bashrc (2)")
        #expect(TransferQueue.numberedName("carpeta.v1", 2, isDirectory: true) == "carpeta.v1 (2)")
    }
}
