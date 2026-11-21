import Foundation
import GRDB
import Testing
@testable import TermHubCore

@Suite struct PortForwardModelTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func local(_ alias: String = "web", port: Int = 15432) -> PortForward {
        PortForward(name: "Postgres", hostAlias: alias, kind: .local, listenPort: port, targetHost: "db.interno", targetPort: 5432)
    }

    @Test func v4MigratesV3DataAndChecksTargets() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v3")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO host (id, alias, host_name, use_bitwarden_agent, created_at, updated_at)
                    VALUES ('1', 'web', '10.0.0.5', 0, 'x', 'x')
                    """)
            }
            try queue.close()
        }
        let database = try TermHubDatabase.open(at: url)
        #expect(try database.snapshot().hosts.map(\.alias) == ["web"])
        #expect(try database.portForwards().isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("termhub.sqlite.v3-") && $0.hasSuffix(".bak") })

        // La BD rechaza un SOCKS con destino y un -L sin él, aunque no pase por validate().
        for (kind, host, port) in [("dynamic", "'x'", "1"), ("local", "NULL", "NULL"), ("remote", "'x'", "NULL")] {
            #expect(throws: (any Error).self) {
                try database.writer.write { db in
                    try db.execute(sql: """
                        INSERT INTO port_forward (id, host_alias, kind, listen_port, target_host, target_port, created_at, updated_at)
                        VALUES ('\(UUID().uuidString)', 'web', '\(kind)', 1080, \(host), \(port), 'x', 'x')
                        """)
                }
            }
        }
    }

    @Test func crudSoftDeleteAndRenameMovesTunnels() throws {
        let database = try TermHubDatabase.inMemory()
        try database.upsertHost(ManagedHost(alias: "web", hostName: "10.0.0.5"), replacing: nil, externalAliases: [], now: now)
        var tunnel = local()
        let socks = PortForward(hostAlias: "web", kind: .dynamic, listenPort: 1080, autoStart: true)
        let other = local("otro", port: 15433)
        try database.upsertPortForward(tunnel, now: now)
        try database.upsertPortForward(socks, now: now)
        try database.upsertPortForward(other, now: now)
        #expect(try database.portForwards() == [tunnel, socks, other])

        tunnel.listenPort = 25432
        tunnel.autoStart = true
        try database.upsertPortForward(tunnel, now: now)
        #expect(try database.portForwards().first == tunnel)

        try database.upsertHost(ManagedHost(alias: "web2", hostName: "10.0.0.5"), replacing: "web", externalAliases: [], now: now)
        #expect(try database.portForwards().map(\.hostAlias) == ["web2", "web2", "otro"])

        try database.deletePortForward(socks.id, now: now)
        #expect(try database.portForwards().map(\.id) == [tunnel.id, other.id])
        // Borrar el host no borra sus túneles.
        try database.deleteHost("web2", now: now)
        #expect(try database.portForwards().count == 2)
    }

    @Test func validateRejectsUnsafeValues() {
        #expect((try? local().validate()) != nil)
        #expect((try? PortForward(hostAlias: "web", kind: .local, bindAddress: "::1", listenPort: 8080,
                                  targetHost: "fe80::1", targetPort: 80).validate()) != nil)
        var cases: [(PortForward, PortForward.Invalid)] = []
        var value = local(); value.listenPort = 0; cases.append((value, .listenPort))
        value = local(); value.targetPort = 70000; cases.append((value, .targetPort))
        value = local("-oProxyCommand=x"); cases.append((value, .hostAlias))
        value = local(); value.targetHost = "-oProxyCommand"; cases.append((value, .targetHost))
        value = local(); value.targetHost = "x:22:y"; cases.append((value, .targetHost))
        value = local(); value.bindAddress = "a b"; cases.append((value, .bindAddress))
        value = local(); value.targetHost = nil; cases.append((value, .target))
        value = local(); value.name = "a\nb"; cases.append((value, .name))
        value = PortForward(hostAlias: "web", kind: .dynamic, listenPort: 1080, targetHost: "x", targetPort: 1)
        cases.append((value, .target))
        for (forward, expected) in cases {
            #expect(throws: expected) { try forward.validate() }
        }
    }

    @Test func loopbackDetection() {
        for bind in ["127.0.0.1", "127.1.2.3", "localhost", "::1"] {
            #expect(PortForward(hostAlias: "w", kind: .dynamic, bindAddress: bind, listenPort: 1).isLoopbackBind)
        }
        for bind in ["0.0.0.0", "*", "192.168.1.5", "127.evil.com"] {
            #expect(!PortForward(hostAlias: "w", kind: .dynamic, bindAddress: bind, listenPort: 1).isLoopbackBind)
        }
    }

    @Test func sshArgumentsForEachKind() throws {
        let tunnel = local()
        let args = try tunnel.sshArguments(passwordAuth: false)
        #expect(args.prefix(2) == ["-N", "-T"])
        #expect(args.suffix(4) == ["-L", "127.0.0.1:15432:db.interno:5432", "--", "web"])
        #expect(args.contains("BatchMode=yes"))
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("Tag=\(tunnel.tag)"))

        let remote = PortForward(hostAlias: "web", kind: .remote, bindAddress: "::1", listenPort: 9000,
                                 targetHost: "localhost", targetPort: 3000)
        #expect(try remote.sshArguments(passwordAuth: true).suffix(4) == ["-R", "[::1]:9000:localhost:3000", "--", "web"])
        #expect(try remote.sshArguments(passwordAuth: true).contains("BatchMode=no"))

        let socks = PortForward(hostAlias: "web", kind: .dynamic, bindAddress: "*", listenPort: 1080)
        #expect(try socks.sshArguments(passwordAuth: false).suffix(4) == ["-D", "*:1080", "--", "web"])

        var bad = tunnel
        bad.targetHost = "-x"
        #expect(throws: PortForward.Invalid.targetHost) { try bad.sshArguments(passwordAuth: false) }
    }

    @Test func fatalErrorsAreClassified() {
        func fatal(_ text: String) -> String? {
            TunnelSupervisor.fatalReason(text, stderr: Data(text.utf8))
        }
        #expect(fatal("user@h: Permission denied (publickey).") != nil)
        #expect(fatal("Host key verification failed.") != nil)
        #expect(fatal("Error: remote port forwarding failed for listen port 9000") != nil)
        #expect(fatal("bind [127.0.0.1]:5432: Address already in use") != nil)
        #expect(fatal("Connection to h closed by remote host.") == nil)
        #expect(fatal("ssh: connect to host h port 22: Operation timed out") == nil)
        #expect(TunnelSupervisor.lastLine(of: Data("a\nWarning: Permanently added x\n".utf8)) == "a")
    }
}

/// Servidor TCP de prueba en 127.0.0.1 con puerto asignado por el sistema.
final class TestListener {
    let fd: Int32
    let port: Int

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.fd = fd
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { Darwin.close(fd) }

    /// Puerto libre ahora (se cierra enseguida).
    static func freePort() throws -> Int {
        let listener = try TestListener()
        defer { listener.close() }
        return listener.port
    }
}

@Suite(.serialized) struct PortProbeAndTunnelTests {
    @Test func probeSeesBusyAndFreePorts() throws {
        let listener = try TestListener()
        #expect(!PortProbe.isFree(bind: "127.0.0.1", port: listener.port))
        #expect(PortProbe.accepts(host: "127.0.0.1", port: listener.port))
        #expect(PortProbe.listener(port: listener.port)?.contains("pid \(getpid())") == true)
        listener.close()
        #expect(PortProbe.isFree(bind: "127.0.0.1", port: listener.port))
        #expect(!PortProbe.accepts(host: "127.0.0.1", port: listener.port))
        // Un nombre que no es IP no se puede probar sin resolverlo: decide ssh.
        #expect(PortProbe.isFree(bind: "miequipo.local", port: listener.port))
    }

    // MARK: sshd local

    private struct SSHD {
        let process: Process
        let port: Int
        let config: URL

        func stop() {
            // sshd -D deja una sesión hija por conexión: se cortan también.
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-P", String(process.processIdentifier)]
            try? pkill.run()
            pkill.waitUntilExit()
            process.terminate()
            process.waitUntilExit()
        }
    }

    /// sshd sin privilegios en 127.0.0.1 y un config de cliente con alias `t` que lo usa.
    private func startSSHD(in dir: URL) throws -> SSHD? {
        func keygen(_ path: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", path.path]
            try process.run()
            process.waitUntilExit()
        }
        let hostKey = dir.appendingPathComponent("hostkey"), clientKey = dir.appendingPathComponent("clientkey")
        try keygen(hostKey)
        try keygen(clientKey)
        try FileManager.default.copyItem(at: clientKey.appendingPathExtension("pub"),
                                         to: dir.appendingPathComponent("authorized_keys"))
        let port = try TestListener.freePort()
        try Data("""
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(hostKey.path)
            AuthorizedKeysFile \(dir.appendingPathComponent("authorized_keys").path)
            PidFile \(dir.appendingPathComponent("sshd.pid").path)
            StrictModes no
            UsePAM no
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            AllowTcpForwarding yes
            """.utf8).write(to: dir.appendingPathComponent("sshd_config"))
        let config = dir.appendingPathComponent("ssh_config")
        try Data("""
            Host t
              HostName 127.0.0.1
              Port \(port)
              IdentityFile \(clientKey.path)
              IdentitiesOnly yes
              IdentityAgent none
              UserKnownHostsFile /dev/null
              StrictHostKeyChecking no
              LogLevel ERROR
            """.utf8).write(to: config)
        let sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-D", "-e", "-f", dir.appendingPathComponent("sshd_config").path]
        sshd.standardError = FileHandle.nullDevice
        try sshd.run()
        for _ in 0..<50 {
            usleep(100_000)
            if PortProbe.accepts(host: "127.0.0.1", port: port) { return SSHD(process: sshd, port: port, config: config) }
            if !sshd.isRunning { return nil }
        }
        sshd.terminate()
        return nil
    }

    private func wait(for supervisor: TunnelSupervisor, seconds: Double = 15,
                      until condition: (TunnelSupervisor.State) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition(supervisor.currentState) { return true }
            usleep(100_000)
        }
        return condition(supervisor.currentState)
    }

    private func supervisor(_ forward: PortForward, config: URL) throws -> TunnelSupervisor {
        try TunnelSupervisor(forward: forward, arguments: ["-F", config.path] + forward.sshArguments(passwordAuth: false),
                         environment: ProcessInfo.processInfo.environment)
    }

    @Test func localTunnelRunsReconnectsAndStops() throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-pf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let sshd = try startSSHD(in: dir) else {
            Issue.record("sshd local no arrancó")
            return
        }
        let target = try TestListener()
        defer { target.close() }
        let forward = PortForward(hostAlias: "t", kind: .local, listenPort: try TestListener.freePort(),
                                  targetHost: "127.0.0.1", targetPort: target.port)
        let tunnel = try supervisor(forward, config: sshd.config)
        defer { tunnel.stop() }

        tunnel.start()
        #expect(wait(for: tunnel) { if case .running = $0 { true } else { false } }, "\(tunnel.currentState)")
        #expect(PortProbe.accepts(host: "127.0.0.1", port: forward.listenPort))

        // Se cae el servidor: reintenta en vez de quedar en failed.
        sshd.stop()
        #expect(wait(for: tunnel) { if case .reconnecting = $0 { true } else { false } }, "\(tunnel.currentState)")

        tunnel.stop()
        #expect(tunnel.currentState == .stopped)
        usleep(500_000)
        #expect(PortProbe.isFree(bind: "127.0.0.1", port: forward.listenPort))
    }

    @Test func busyLocalPortFailsWithoutRetrying() throws {
        let busy = try TestListener()
        defer { busy.close() }
        let forward = PortForward(hostAlias: "t", kind: .local, listenPort: busy.port, targetHost: "127.0.0.1", targetPort: 1)
        // Nunca llega a ssh: el sondeo previo lo detiene.
        let tunnel = TunnelSupervisor(forward: forward, arguments: [], environment: [:], executable: "/usr/bin/false")
        tunnel.start()
        #expect(wait(for: tunnel, seconds: 10) { if case .failed = $0 { true } else { false } })
        if case .failed(let reason) = tunnel.currentState {
            #expect(reason.contains("ocupado"))
            #expect(reason.contains("pid \(getpid())"))
        }
    }
}
