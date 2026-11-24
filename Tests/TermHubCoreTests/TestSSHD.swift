import Foundation
@testable import TermHubCore

/// sshd local sin privilegios para tests de integración (túneles, SFTP).
struct TestSSHD {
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
        // `waitUntilExit` a veces no se entera de que sshd ya salió y bloquea la suite: se
        // espera con plazo, preguntando al kernel si el pid sigue vivo.
        let pid = process.processIdentifier
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, kill(pid, 0) == 0 || errno != ESRCH {
            if !process.isRunning { return }
            usleep(20_000)
        }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// sshd sin privilegios en 127.0.0.1 y un config de cliente con alias `t` que lo usa.
    static func start(in dir: URL) throws -> TestSSHD? {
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
            if PortProbe.accepts(host: "127.0.0.1", port: port) { return TestSSHD(process: sshd, port: port, config: config) }
            if !sshd.isRunning { return nil }
        }
        sshd.terminate()
        return nil
    }
}
