import Foundation
import Testing
@testable import TermHubCore

/// Agente con llaves `confirm = true` cuya confirmación aplica la regla de la app:
/// sin preguntar solo si ssh de Apple, hijo de este proceso y ligado a su sesión.
@Suite(.serialized) struct PeerTrustTests {
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(request: SSHAgentServer.SignRequest, trusted: Bool)] = []
        func append(_ request: SSHAgentServer.SignRequest, _ trusted: Bool) { lock.withLock { items.append((request, trusted)) } }
        var all: [(request: SSHAgentServer.SignRequest, trusted: Bool)] { lock.withLock { items } }
    }

    private func agent(_ key: SSHKey, requests: Requests) throws -> SSHAgentServer {
        let stored = StoredKey(id: UUID(), name: "k", type: key.kind.rawValue, publicBlob: key.publicBlob,
                               comment: key.comment, confirm: true, createdAt: Date())
        let server = SSHAgentServer(
            socketPath: "/tmp/th-pt-\(UUID().uuidString.prefix(8))/agent.sock",
            identities: { [stored] }, privateKey: { _ in key },
            confirm: { request in
                let trusted = request.boundForAuthentication && PeerTrust.isAppSSH(auditToken: request.peerAuditToken)
                requests.append(request, trusted)
                return trusted
            })
        try server.start()
        return server
    }

    /// sshd local sin privilegios (puerto alto, solo 127.0.0.1); `nil` si no arranca aquí.
    private func startSSHD(authorizing key: SSHKey, in dir: URL) throws -> (Process, Int)? {
        let port = Int.random(in: 30000...39000)
        let hostKey = dir.appendingPathComponent("hostkey")
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", hostKey.path]
        try keygen.run()
        keygen.waitUntilExit()
        try Data((key.publicKeyLine + "\n").utf8).write(to: dir.appendingPathComponent("authorized_keys"))
        let config = """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(hostKey.path)
            AuthorizedKeysFile \(dir.appendingPathComponent("authorized_keys").path)
            PidFile \(dir.appendingPathComponent("sshd.pid").path)
            StrictModes no
            UsePAM no
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("sshd_config"))
        let sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-D", "-e", "-f", dir.appendingPathComponent("sshd_config").path]
        sshd.standardError = FileHandle.nullDevice
        try sshd.run()
        for _ in 0..<50 {
            usleep(100_000)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            } == 0
            close(fd)
            if ok { return (sshd, port) }
            if !sshd.isRunning { return nil }
        }
        sshd.terminate()
        return nil
    }

    @Test func appLaunchedSSHSignsWithoutPromptOthersDoNot() async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-sshd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = try SSHKey.generate(.ed25519, comment: "peertrust")
        let requests = Requests()
        let server = try agent(key, requests: requests)
        defer { server.stop() }
        guard let (sshd, port) = try startSSHD(authorizing: key, in: dir) else {
            Issue.record("sshd local no arrancó")
            return
        }
        defer { sshd.terminate() }

        // 1. ssh de Apple, hijo de este proceso: se liga a la sesión y firma sin preguntar.
        let ssh = try await RemoteFileSystem.execute("/usr/bin/ssh", arguments: [
            "-F", "/dev/null", "-o", "IdentityAgent=\(server.socketPath)", "-o", "IdentitiesOnly=no",
            "-o", "UserKnownHostsFile=/dev/null", "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
            "-o", "LogLevel=ERROR", "-p", String(port), "127.0.0.1", "true",
        ], input: Data(), timeout: 30)
        #expect(ssh.status == 0, "\(String(decoding: ssh.stderr, as: UTF8.self))")
        let first = try #require(requests.all.first)
        #expect(first.request.boundForAuthentication)
        #expect(first.trusted)

        // 2. Otro programa (ssh-keygen) hijo de este proceso: no es ssh, se pregunta (aquí: se niega).
        let message = dir.appendingPathComponent("m")
        try Data("x".utf8).write(to: message)
        let pub = dir.appendingPathComponent("k.pub")
        try Data(key.publicKeyLine.utf8).write(to: pub)
        let signed = try await RemoteFileSystem.execute("/usr/bin/env", arguments: [
            "SSH_AUTH_SOCK=\(server.socketPath)", "/usr/bin/ssh-keygen", "-Y", "sign", "-f", pub.path, "-n", "t", message.path,
        ], input: Data(), timeout: 30)
        #expect(signed.status != 0)
        #expect(requests.all.last?.trusted == false)
    }

    /// Un `session-bind` con reenvío marca la conexión: aunque sea ssh, no se confía.
    @Test func forwardedSessionIsNeverBoundForAuthentication() throws {
        let key = try SSHKey.generate(.ed25519, comment: "fwd")
        let requests = Requests()
        let server = try agent(key, requests: requests)
        defer { server.stop() }
        func bind(_ forwarding: UInt8) -> Data {
            var writer = SSHWireWriter()
            writer.uint8(SSHAgentServer.Message.extensionRequest)
            writer.string(Data("session-bind@openssh.com".utf8))
            writer.string(Data("hostkey".utf8))
            writer.string(Data("session".utf8))
            writer.string(Data("sig".utf8))
            writer.uint8(forwarding)
            return writer.data
        }
        var sign = SSHWireWriter()
        sign.uint8(SSHAgentServer.Message.signRequest)
        sign.string(key.publicBlob)
        sign.string(Data("datos".utf8))
        sign.uint32(0)

        var connection = SSHAgentServer.Connection(peerPID: getpid())
        #expect(server.handle(bind(1), connection: &connection) == Data([SSHAgentServer.Message.success]))
        #expect(server.handle(bind(0), connection: &connection) == Data([SSHAgentServer.Message.success]))
        _ = server.handle(sign.data, connection: &connection)
        #expect(requests.all.last?.request.boundForAuthentication == false)

        // Bind sin reenvío pero no como primer mensaje (p. ej. inyectado tras listar): sin confianza.
        var late = SSHAgentServer.Connection(peerPID: getpid())
        _ = server.handle(Data([SSHAgentServer.Message.requestIdentities]), connection: &late)
        _ = server.handle(bind(0), connection: &late)
        _ = server.handle(sign.data, connection: &late)
        #expect(requests.all.last?.request.boundForAuthentication == false)

        // Un segundo bind, aunque sea sin reenvío: sin confianza.
        var twice = SSHAgentServer.Connection(peerPID: getpid())
        _ = server.handle(bind(0), connection: &twice)
        _ = server.handle(bind(0), connection: &twice)
        _ = server.handle(sign.data, connection: &twice)
        #expect(requests.all.last?.request.boundForAuthentication == false)

        // Solo el caso de ssh autenticándose: un bind sin reenvío como primer mensaje.
        var direct = SSHAgentServer.Connection(peerPID: getpid())
        _ = server.handle(bind(0), connection: &direct)
        _ = server.handle(sign.data, connection: &direct)
        #expect(requests.all.last?.request.boundForAuthentication == true)
        // Otra extensión: FAILURE.
        var other = SSHWireWriter()
        other.uint8(SSHAgentServer.Message.extensionRequest)
        other.string(Data("query".utf8))
        #expect(server.handle(other.data, connection: &connection) == Data([SSHAgentServer.Message.failure]))
    }

    @Test func descendantsAndStaleTokens() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        #expect(PeerTrust.isDescendant(process.processIdentifier, of: getpid()))
        #expect(!PeerTrust.isDescendant(getpid(), of: process.processIdentifier))
        #expect(!PeerTrust.isDescendant(1, of: getpid()))
        #expect(!PeerTrust.isAppSSH(auditToken: nil))
        #expect(!PeerTrust.isAppSSH(auditToken: Data(repeating: 0, count: 32)))
    }
}
