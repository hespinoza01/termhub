import Foundation

/// Mantiene vivo un túnel: lanza `ssh -N`, detecta cuándo quedó activo y lo vuelve a
/// lanzar con espera creciente si se cae. Los errores que no se arreglan solos
/// (autenticación, llave del servidor, puerto ocupado) lo dejan en `failed`.
///
/// Thread-safe: todo el estado va bajo un lock y los cambios se avisan por `onChange`
/// (desde cualquier hilo).
public final class TunnelSupervisor: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(since: Date)
        case reconnecting(attempt: Int, retryAt: Date, lastError: String)
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .stopped, .failed: false
            case .starting, .running, .reconnecting: true
            }
        }
    }

    public let forward: PortForward
    public var onChange: (@Sendable (State) -> Void)?

    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let lock = NSLock()
    private var state = State.stopped
    private var process: Process?
    /// Cambia en cada `start`/`stop`: un reintento o un sondeo de una corrida vieja se descarta.
    private var generation = 0
    /// stderr de la corrida actual; se vacía al quedar activo (lo anterior no explica una caída posterior).
    private var output: StderrBuffer?
    private var attempt = 0

    static let maxBackoff: TimeInterval = 60
    static let remoteGrace: TimeInterval = 5
    static let pollInterval: TimeInterval = 0.5

    public init(forward: PortForward, arguments: [String], environment: [String: String],
                executable: String = "/usr/bin/ssh") {
        self.forward = forward
        self.arguments = arguments
        self.environment = environment
        self.executable = executable
    }

    public var currentState: State { lock.withLock { state } }

    deinit {
        if let process, process.isRunning { process.terminate() }
    }

    // MARK: Ciclo de vida

    public func start() {
        let run: Int? = lock.withLock {
            guard !state.isActive else { return nil }
            generation += 1
            attempt = 0
            return generation
        }
        guard let run else { return }
        // Fuera del hilo de quien llama: el sondeo del puerto puede esperar a `lsof`.
        DispatchQueue.global(qos: .userInitiated).async { self.launch(run) }
    }

    /// Cancela reintentos y termina el proceso (SIGTERM; SIGKILL a los 3 s si sigue).
    public func stop() {
        let running: Process? = lock.withLock {
            generation += 1
            let current = process
            process = nil
            return current
        }
        set(.stopped)
        guard let running, running.isRunning else { return }
        running.terminate()
        let pid = running.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if running.isRunning { kill(pid, SIGKILL) }
        }
    }

    // MARK: Privado

    private func launch(_ run: Int) {
        guard isCurrent(run) else { return }
        // Puerto local ocupado: ssh fallaría igual, pero así se sabe por quién.
        if forward.kind != .remote, !Self.waitUntilFree(forward) {
            let owner = PortProbe.listener(port: forward.listenPort).map { " por \($0)" } ?? ""
            fail(run, "El puerto \(forward.listenPort) ya está ocupado\(owner).")
            return
        }
        set(.starting, if: run)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderr = Pipe()
        process.standardError = stderr
        // Buffer propio de esta corrida: un handler viejo no escribe en el de la siguiente.
        let output = StderrBuffer()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { output.append(chunk) }
        }
        process.terminationHandler = { [weak self] finished in
            stderr.fileHandleForReading.readabilityHandler = nil
            // Lo que ssh escribió justo antes de salir (el motivo del error suele estar ahí).
            // Lectura no bloqueante: un hijo de ProxyCommand puede tener la tubería abierta.
            output.append(Self.drain(stderr.fileHandleForReading.fileDescriptor))
            self?.exited(run, process: finished, output: output)
        }
        // Asignar y lanzar bajo la misma generación: un `stop()` en medio no deja un ssh suelto.
        let current: Bool = lock.withLock {
            guard run == generation else { return false }
            self.process = process
            return true
        }
        guard current else {
            stderr.fileHandleForReading.readabilityHandler = nil
            return
        }
        do {
            try process.run()
        } catch {
            stderr.fileHandleForReading.readabilityHandler = nil
            lock.withLock { if self.process === process { self.process = nil } }
            fail(run, "No se pudo lanzar ssh: \(error.localizedDescription)")
            return
        }
        if !isCurrent(run) {
            process.terminate()
            return
        }
        lock.withLock { self.output = output }
        watchUntilRunning(run, process: process, started: Date())
    }

    /// `-L`/`-D`: activo cuando el puerto local acepta conexiones. `-R`: cuando ssh sigue
    /// vivo unos segundos (el puerto está en el servidor y `ExitOnForwardFailure` lo
    /// habría terminado si no se pudo abrir).
    private func watchUntilRunning(_ run: Int, process: Process, started: Date) {
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.pollInterval) { [weak self] in
            guard let self, self.isCurrent(run), process.isRunning, self.currentState == .starting else { return }
            let host = PortProbe.connectHost(forBind: self.forward.bindAddress)
            // -R, o un bind por nombre que no se puede sondear sin resolverlo: basta seguir vivo.
            let probeable = self.forward.kind != .remote
                && PortProbe.SocketAddress(bind: host, port: self.forward.listenPort) != nil
            let ready = probeable ? PortProbe.accepts(host: host, port: self.forward.listenPort)
                : Date().timeIntervalSince(started) >= Self.remoteGrace
            if ready {
                self.lock.withLock {
                    guard run == self.generation else { return }
                    self.attempt = 0
                    self.output?.clear()
                }
                self.set(.running(since: Date()), if: run)
            } else {
                self.watchUntilRunning(run, process: process, started: started)
            }
        }
    }

    private func exited(_ run: Int, process finished: Process, output: StderrBuffer) {
        let current: Bool = lock.withLock {
            guard run == generation, process === finished else { return false }
            process = nil
            return true
        }
        guard current else { return }
        let data = output.data
        let message = Self.lastLine(of: data) ?? "ssh terminó con código \(finished.terminationStatus)"
        if let fatal = Self.fatalReason(message, stderr: data) {
            fail(run, fatal)
            return
        }
        let next: (attempt: Int, delay: TimeInterval) = lock.withLock {
            attempt += 1
            return (attempt, min(pow(2, Double(attempt)), Self.maxBackoff))
        }
        set(.reconnecting(attempt: next.attempt, retryAt: Date().addingTimeInterval(next.delay), lastError: message), if: run)
        DispatchQueue.global().asyncAfter(deadline: .now() + next.delay) { [weak self] in
            self?.launch(run)
        }
    }

    /// Hasta 2 s: tras un stop/start rápido, el ssh anterior puede tardar en soltar el puerto.
    static func waitUntilFree(_ forward: PortForward) -> Bool {
        for _ in 0..<10 {
            if PortProbe.isFree(bind: forward.bindAddress, port: forward.listenPort) { return true }
            usleep(200_000)
        }
        return PortProbe.isFree(bind: forward.bindAddress, port: forward.listenPort)
    }

    static func drain(_ fd: Int32) -> Data {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < 65536 {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 4096) }
            guard count > 0 else { break }
            result.append(contentsOf: buffer[0..<count])
        }
        return result
    }

    /// Errores que reintentar no arregla: se muestran y el túnel queda detenido.
    static func fatalReason(_ last: String, stderr: Data) -> String? {
        let text = String(decoding: stderr, as: UTF8.self).lowercased()
        if text.contains("remote host identification has changed") {
            return "La llave del servidor cambió. Verifícala y olvida el host en Known Hosts si es legítimo."
        }
        if text.contains("host key verification failed") {
            return "TermHub aún no conoce la llave del servidor: conéctate una vez desde una pestaña para verificarla."
        }
        if text.contains("permission denied") || text.contains("too many authentication failures") {
            return "El servidor rechazó la autenticación: \(last)"
        }
        if text.contains("remote port forwarding failed") {
            return "El servidor no pudo abrir el puerto remoto (¿ocupado o no permitido?): \(last)"
        }
        if text.contains("address already in use") || text.contains("cannot listen to port")
            || text.contains("could not request local forwarding") {
            return "No se pudo abrir el puerto local: \(last)"
        }
        if text.contains("bad configuration option") || text.contains("bad port") || text.contains("usage:") {
            return "Configuración inválida: \(last)"
        }
        return nil
    }

    static func lastLine(of data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
    }

    private func isCurrent(_ run: Int) -> Bool { lock.withLock { run == generation } }

    private func fail(_ run: Int, _ reason: String) {
        set(.failed(reason), if: run)
    }

    private func set(_ new: State, if run: Int? = nil) {
        let changed: Bool = lock.withLock {
            if let run, run != generation { return false }
            guard state != new else { return false }
            state = new
            return true
        }
        if changed { onChange?(new) }
    }
}

/// Últimos 4 KB del stderr de una corrida de ssh.
final class StderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func append(_ chunk: Data) {
        lock.withLock {
            bytes.append(chunk)
            if bytes.count > 4096 { bytes = Data(bytes.suffix(4096)) }
        }
    }

    func clear() { lock.withLock { bytes.removeAll() } }
    var data: Data { lock.withLock { bytes } }
}
