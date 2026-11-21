import Foundation
import Testing
@testable import TermHubCore

/// Agente de prueba con llaves en memoria (sin Keychain) contra `ssh-add` y `ssh-keygen` reales.
@Suite struct AgentServerTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [SSHAgentServer.SignRequest] = []
        func append(_ request: SSHAgentServer.SignRequest) { lock.withLock { requests.append(request) } }
        var count: Int { lock.withLock { requests.count } }
    }

    struct Fixture {
        let server: SSHAgentServer
        let directory: URL
        let keys: [(stored: StoredKey, key: SSHKey)]
        let calls: Calls
    }

    /// Socket en una ruta corta (`sun_path` admite ~104 bytes).
    private func start(confirm: Bool, approve: Bool) throws -> Fixture {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-\(UUID().uuidString.prefix(8))")
        let keys = try SSHKey.Kind.allCases.map { kind -> (StoredKey, SSHKey) in
            let key = try SSHKey.generate(kind, comment: "agente@\(kind.rawValue)")
            let stored = StoredKey(id: UUID(), name: kind.rawValue, type: kind.rawValue, publicBlob: key.publicBlob,
                                   comment: key.comment, confirm: confirm, createdAt: Date())
            return (stored, key)
        }
        let calls = Calls()
        let server = SSHAgentServer(
            socketPath: directory.appendingPathComponent("agent.sock").path,
            identities: { keys.map(\.0) },
            privateKey: { stored in
                guard let match = keys.first(where: { $0.0.id == stored.id }) else { throw AgentKeyStore.Failure.notFound }
                return match.1
            },
            confirm: { request in
                calls.append(request)
                return approve
            })
        try server.start()
        return Fixture(server: server, directory: directory, keys: keys, calls: calls)
    }

    private func run(_ tool: String, _ arguments: [String], socket: String, input: Data = Data()) async throws
        -> (status: Int32, output: String) {
        let result = try await RemoteFileSystem.execute(
            "/usr/bin/env", arguments: ["SSH_AUTH_SOCK=\(socket)", tool] + arguments, input: input, timeout: 60)
        return (result.status, String(decoding: result.stdout + result.stderr, as: UTF8.self))
    }

    @Test func sshAddListsAllKeyTypes() async throws {
        let fixture = try start(confirm: false, approve: true)
        defer { fixture.server.stop() }

        let listed = try await run("/usr/bin/ssh-add", ["-L"], socket: fixture.server.socketPath)
        #expect(listed.status == 0)
        let lines = listed.output.split(separator: "\n").map(String.init)
        #expect(lines == fixture.keys.map(\.stored.publicKeyLine))

        var info = stat()
        #expect(lstat(fixture.server.socketPath, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(lstat(fixture.directory.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    }

    /// `ssh-keygen -Y sign` con solo la `.pub` firma a través del agente; `-Y verify` valida.
    @Test func sshKeygenSignsThroughAgentAndVerifies() async throws {
        let fixture = try start(confirm: false, approve: true)
        defer { fixture.server.stop() }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let message = work.appendingPathComponent("mensaje")
        try Data("hola desde TermHub".utf8).write(to: message)

        for (stored, _) in fixture.keys {
            let pub = work.appendingPathComponent("\(stored.name).pub")
            try Data(stored.publicKeyLine.utf8).write(to: pub)
            let signed = try await run("/usr/bin/ssh-keygen", ["-Y", "sign", "-f", pub.path, "-n", "termhub", message.path],
                                       socket: fixture.server.socketPath)
            #expect(signed.status == 0, "\(stored.type): \(signed.output)")

            let signers = work.appendingPathComponent("signers")
            try Data("prueba \(stored.publicKeyLine)\n".utf8).write(to: signers)
            let signature = work.appendingPathComponent("mensaje.sig")
            let verified = try await run(
                "/usr/bin/ssh-keygen", ["-Y", "verify", "-f", signers.path, "-I", "prueba", "-n", "termhub", "-s", signature.path],
                socket: fixture.server.socketPath, input: Data(contentsOf: message))
            #expect(verified.status == 0, "\(stored.type): \(verified.output)")
            try FileManager.default.removeItem(at: signature)
        }
    }

    @Test func rejectedConfirmationFailsSignature() async throws {
        let fixture = try start(confirm: true, approve: false)
        defer { fixture.server.stop() }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let message = work.appendingPathComponent("mensaje")
        try Data("x".utf8).write(to: message)
        let pub = work.appendingPathComponent("k.pub")
        try Data(fixture.keys[0].stored.publicKeyLine.utf8).write(to: pub)

        let signed = try await run("/usr/bin/ssh-keygen", ["-Y", "sign", "-f", pub.path, "-n", "termhub", message.path],
                                   socket: fixture.server.socketPath)
        #expect(signed.status != 0)
        #expect(fixture.calls.count >= 1)
    }

    @Test func refusesAddingKeysAndOversizedMessages() throws {
        let fixture = try start(confirm: false, approve: true)
        defer { fixture.server.stop() }

        // SSH_AGENTC_ADD_IDENTITY (17) y desconocidos: FAILURE.
        #expect(fixture.server.handle(Data([17, 0, 0, 0, 0]), peerPID: 0) == Data([SSHAgentServer.Message.failure]))
        #expect(fixture.server.handle(Data(), peerPID: 0) == Data([SSHAgentServer.Message.failure]))

        // Largo de 1 MB: el agente cierra la conexión sin responder.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(fixture.server.socketPath.utf8)) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(connected == 0)
        let header: [UInt8] = [0x00, 0x10, 0x00, 0x00]
        #expect(header.withUnsafeBytes { write(fd, $0.baseAddress, 4) } == 4)
        var byte: UInt8 = 0
        #expect(read(fd, &byte, 1) == 0)
    }

    @Test func secondInstanceIsRefusedAndStopRemovesSocket() throws {
        let fixture = try start(confirm: false, approve: true)
        let second = SSHAgentServer(socketPath: fixture.server.socketPath, identities: { [] },
                                    privateKey: { _ in throw AgentKeyStore.Failure.notFound }, confirm: { _ in false })
        #expect(throws: SSHAgentServer.Failure.alreadyRunning) { try second.start() }

        fixture.server.stop()
        #expect(!FileManager.default.fileExists(atPath: fixture.server.socketPath))
        // Un socket huérfano (nadie escucha) se reemplaza al arrancar.
        try second.start()
        second.stop()
    }
}
