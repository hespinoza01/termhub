import Foundation

/// "Probar conexión" del editor de hosts: un `ssh … exit` con la configuración del
/// formulario, antes de guardarla. No toca `termhub.conf`: el bloque va a un archivo
/// temporal que después incluye `~/.ssh/config` (para `ProxyJump` y demás opciones que
/// TermHub no maneja); como en ssh_config gana el primer valor, mandan los del formulario.
public enum ConnectionTest {
    public enum Outcome: Equatable, Sendable {
        case success(seconds: Double)
        /// La llave del servidor no está en `known_hosts`: hay que verificarla antes.
        case unknownHostKey
        /// La llave del servidor cambió respecto de `known_hosts`: posible suplantación.
        case changedHostKey
        case authenticationFailed(String)
        case unreachable(String)
        case failed(String)
    }

    /// Contraseña escrita en el formulario y aún no guardada: el askpass de TermHub la
    /// usa en vez de la del Keychain. Solo vive en el entorno de este `ssh` de prueba.
    public static let secretVariable = "TERMHUB_ASKPASS_SECRET"
    /// En la prueba el askpass nunca abre diálogos: lo que no sea la contraseña conocida
    /// (un reintento, un OTP) se cancela en vez de dejar un modal colgado.
    public static let noUIVariable = "TERMHUB_ASKPASS_NOUI"

    public static func configText(for host: ManagedHost, userConfig: URL) -> String {
        // `Match all` para que el Include no quede dentro del bloque `Host` anterior.
        // Entre comillas: un home con espacios partiría la ruta en dos.
        host.block + "\n\nMatch all\n  Include \"\(userConfig.path)\"\n"
    }

    public static func arguments(for host: ManagedHost, configFile: URL, acceptNewHostKey: Bool) -> [String] {
        var options = [
            "ConnectTimeout=10",
            "StrictHostKeyChecking=\(acceptNewHostKey ? "accept-new" : "yes")",
            // Una sesión maestra abierta del mismo host respondería sin probar nada.
            "ControlMaster=no", "ControlPath=none",
            "RemoteCommand=none", "RequestTTY=no",
            "ClearAllForwardings=yes",
            // La contraseña de la prueba nunca viaja al servidor aunque el config tenga `SendEnv *`.
            "SendEnv=-\(secretVariable)",
        ]
        if host.passwordAuth {
            // Un solo intento: una contraseña equivocada no debe abrir un diálogo para escribir otra.
            options += ["BatchMode=no", "NumberOfPasswordPrompts=1", "KbdInteractiveAuthentication=no"]
        } else {
            options.append("BatchMode=yes")
        }
        return ["-F", configFile.path] + options.flatMap { ["-o", $0] } + ["-T", host.alias, "exit"]
    }

    public static func classify(status: Int32, stderr: String, seconds: Double) -> Outcome {
        if status == 0 { return .success(seconds: seconds) }
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("@@@") && !$0.hasPrefix("Warning: Permanently added") }
        let last = lines.last ?? "ssh terminó con código \(status)"
        let text = stderr.lowercased()
        if text.contains("remote host identification has changed")
            || (text.contains("host key for") && text.contains("has changed")) { return .changedHostKey }
        if text.contains("host key verification failed")
            || (text.contains("is known for") && text.contains("strict checking")) {
            return .unknownHostKey
        }
        if text.contains("permission denied") || text.contains("too many authentication failures") {
            return .authenticationFailed(last)
        }
        if text.contains("could not resolve hostname") || text.contains("connection refused")
            || text.contains("timed out") || text.contains("no route to host") || text.contains("network is unreachable") {
            return .unreachable(last)
        }
        return .failed(last)
    }

    /// Corre la prueba. `askpass` (ejecutable de TermHub + alias para el Keychain) solo
    /// para hosts con contraseña; `password` es la escrita en el formulario, si la hay.
    public static func run(_ host: ManagedHost, acceptNewHostKey: Bool, askpass: (executable: String, account: String)?,
                           password: String?, timeout: TimeInterval = 30) async throws -> Outcome {
        try host.validate()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("termhub-test-\(UUID().uuidString).conf")
        try writeExclusive(Data(configText(for: host, userConfig: home.appendingPathComponent(".ssh/config")).utf8),
                           to: configFile)
        defer { unlink(configFile.path) }

        var environment = ProcessInfo.processInfo.environment
        if host.passwordAuth, let askpass {
            environment["SSH_ASKPASS"] = askpass.executable
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment[noUIVariable] = "1"
            environment[Askpass.hostVariable] = askpass.account
            environment[Askpass.hostNameVariable] = host.hostName
            if let user = host.user { environment[Askpass.userVariable] = user }
            if let password, !password.isEmpty { environment[secretVariable] = password }
        }
        let start = Date()
        let (status, stderr) = try await runSSH(arguments(for: host, configFile: configFile, acceptNewHostKey: acceptNewHostKey),
                                                environment: environment, timeout: timeout)
        return classify(status: status, stderr: stderr, seconds: Date().timeIntervalSince(start))
    }

    /// Huellas de las llaves que presenta el servidor (`ssh-keyscan` | `ssh-keygen -lf -`),
    /// para que el usuario las compare antes de confiar en ellas.
    public static func hostKeyFingerprints(_ host: ManagedHost) async throws -> [String] {
        try host.validate()
        var scan = ["-T", "8"]
        if let port = host.port { scan += ["-p", String(port)] }
        let scanned = try await runProcess("/usr/bin/ssh-keyscan", scan + [host.hostName], input: Data(),
                                           environment: ProcessInfo.processInfo.environment, timeout: 15)
        let listed = try await runProcess("/usr/bin/ssh-keygen", ["-lf", "-"], input: scanned.stdout,
                                          environment: ProcessInfo.processInfo.environment, timeout: 10)
        return String(decoding: listed.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    // MARK: Privado

    private static func runSSH(_ arguments: [String], environment: [String: String], timeout: TimeInterval) async throws
        -> (Int32, String) {
        let result = try await runProcess("/usr/bin/ssh", arguments, input: Data(), environment: environment, timeout: timeout)
        return (result.status, String(decoding: result.stderr, as: UTF8.self))
    }

    private static func runProcess(_ executable: String, _ arguments: [String], input: Data,
                                   environment: [String: String], timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        try await Task.detached {
            try runBlocking(executable, arguments, input: input, environment: environment, timeout: timeout)
        }.value
    }

    private static func runBlocking(_ executable: String, _ arguments: [String], input: Data,
                                    environment: [String: String], timeout: TimeInterval) throws
        -> (status: Int32, stdout: Data, stderr: Data) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            (process.standardInput, process.standardOutput, process.standardError) = (stdin, stdout, stderr)
            try process.run()
            // Sin excepción si el proceso sale sin leer (tubería rota).
            if !input.isEmpty { try? stdin.fileHandleForWriting.write(contentsOf: input) }
            try? stdin.fileHandleForWriting.close()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                process.terminate()
                // Si ignora SIGTERM, SIGKILL tras una gracia corta.
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { kill(pid, SIGKILL) } }
            }
            // Leer ambas tuberías en paralelo: una llena bloquearía a ssh.
            let group = DispatchGroup()
            let errData = DataBox()
            group.enter()
            DispatchQueue.global().async {
                errData.data = stderr.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            process.waitUntilExit()
            return (process.terminationStatus, outData, errData.data)
    }

    private static func writeExclusive(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
        guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Escrito por un hilo y leído tras `group.wait()`.
    private final class DataBox: @unchecked Sendable { var data = Data() }
}
