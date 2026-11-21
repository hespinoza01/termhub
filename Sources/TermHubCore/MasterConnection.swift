import Foundation

/// Conexión ssh propia a un host, sin terminal: un `ssh -M -N` que deja un socket de
/// ControlMaster. `RemoteFileSystem` y las transferencias van por ese socket, así que la
/// sección SFTP funciona sin tener una pestaña abierta del host.
public final class MasterConnection: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case closed
        case connecting
        case ready
        case failed(String)
    }

    public static let tagPrefix = "termhub-sftp-"

    public let alias: String
    public let controlPath: String
    private let environment: [String: String]
    private let extraArguments: [String]
    private let lock = NSLock()
    private var process: Process?
    private var stateValue = State.closed
    private let stderr = StderrBuffer()

    static let readyTimeout: TimeInterval = 45

    /// `extraArguments` va antes de las opciones (p. ej. `-F` en los tests).
    public init(alias: String, controlPath: String, environment: [String: String], extraArguments: [String] = []) {
        self.alias = alias
        self.controlPath = controlPath
        self.environment = environment
        self.extraArguments = extraArguments
    }

    public var state: State { lock.withLock { stateValue } }
    /// Cada cambio de estado (desde cualquier hilo), p. ej. el maestro se cayó.
    public var onStateChange: (@Sendable (State) -> Void)?

    /// argv del maestro. `passwordAuth`: el askpass de TermHub responde con la contraseña
    /// guardada (sin UI); si no, `BatchMode` para no quedar esperando un prompt sin terminal.
    public func arguments(passwordAuth: Bool) -> [String] {
        var options = [
            "ControlMaster=yes", "ControlPersist=no", "ControlPath=\(controlPath)",
            "ServerAliveInterval=15", "ServerAliveCountMax=3", "ConnectTimeout=15",
            "SendEnv=-TERMHUB_*", "Tag=\(Self.tagPrefix)\(alias)",
        ]
        options += passwordAuth ? ["BatchMode=no", "NumberOfPasswordPrompts=1", "KbdInteractiveAuthentication=no"]
            : ["BatchMode=yes"]
        return extraArguments + ["-M", "-N", "-T"] + options.flatMap { ["-o", $0] } + ["--", alias]
    }

    /// Abre la conexión y espera a que el socket responda (`ssh -O check`). Devuelve el
    /// estado final: `ready` o `failed` con el motivo.
    @discardableResult
    public func open(passwordAuth: Bool) async -> State {
        guard SSHHost(alias: alias).isSafeAlias, RemoteFileSystem.isCommandSafe(controlPath) else {
            return finish(.failed("Host o ruta de conexión inválidos."))
        }
        let current = state
        if current == .ready || current == .connecting { return current }
        set(.connecting)
        unlink(controlPath)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments(passwordAuth: passwordAuth)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        let buffer = stderr
        buffer.clear()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { buffer.append(chunk) }
        }
        process.terminationHandler = { [weak self] finished in
            errors.fileHandleForReading.readabilityHandler = nil
            buffer.append(TunnelSupervisor.drain(errors.fileHandleForReading.fileDescriptor))
            self?.exited(finished)
        }
        // Antes de `run`: si ssh muere enseguida, `exited` lo reconoce como el actual.
        lock.withLock { self.process = process }
        do {
            try process.run()
        } catch {
            lock.withLock { if self.process === process { self.process = nil } }
            return finish(.failed("No se pudo lanzar ssh: \(error.localizedDescription)"))
        }

        let deadline = Date().addingTimeInterval(Self.readyTimeout)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(300))
            guard state == .connecting else { return state }
            if await check() { return finish(.ready, ifConnecting: true) }
        }
        close()
        return finish(.failed("El servidor no terminó de conectar en \(Int(Self.readyTimeout)) s."))
    }

    /// `ssh -O check`: el maestro está vivo y acepta sesiones.
    public func check() async -> Bool {
        guard FileManager.default.fileExists(atPath: controlPath) else { return false }
        let arguments = extraArguments + ["-o", "ControlPath=\(controlPath)", "-O", "check", "--", alias]
        let result = try? await RemoteFileSystem.execute("/usr/bin/ssh", arguments: arguments, input: Data(), timeout: 10)
        return result?.status == 0
    }

    /// Cierra el maestro (`-O exit`) y, si no responde, lo termina. Borra el socket.
    public func close() {
        let running: Process? = lock.withLock {
            let current = process
            process = nil
            stateValue = .closed
            return current
        }
        onStateChange?(.closed)
        if FileManager.default.fileExists(atPath: controlPath) {
            let exit = Process()
            exit.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            exit.arguments = extraArguments + ["-o", "ControlPath=\(controlPath)", "-O", "exit", "--", alias]
            exit.standardOutput = FileHandle.nullDevice
            exit.standardError = FileHandle.nullDevice
            try? exit.run()
            exit.waitUntilExit()
        }
        if let running, running.isRunning {
            running.terminate()
            let pid = running.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if running.isRunning { kill(pid, SIGKILL) } }
        }
        unlink(controlPath)
    }

    deinit {
        if let process, process.isRunning { process.terminate() }
        unlink(controlPath)
    }

    // MARK: Privado

    private func exited(_ finished: Process) {
        let current: Bool = lock.withLock {
            guard process === finished else { return false }
            process = nil
            return true
        }
        guard current else { return }
        let data = stderr.data
        let last = TunnelSupervisor.lastLine(of: data) ?? "ssh terminó con código \(finished.terminationStatus)"
        let reason = TunnelSupervisor.fatalReason(last, stderr: data) ?? "Se cerró la conexión: \(last)"
        set(.failed(reason))
        unlink(controlPath)
    }

    private func set(_ new: State) {
        lock.withLock { stateValue = new }
        onStateChange?(new)
    }

    @discardableResult
    private func finish(_ new: State, ifConnecting: Bool = false) -> State {
        let result: State = lock.withLock {
            if !ifConnecting || stateValue == .connecting { stateValue = new }
            return stateValue
        }
        onStateChange?(result)
        return result
    }
}
