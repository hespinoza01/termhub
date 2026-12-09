import Combine
import Foundation
import TermHubCore

/// Sección SFTP: una conexión propia por host (sin pestaña), la cola de transferencias y
/// la pregunta de conflictos. Todo se cierra al salir de la app.
@MainActor
final class SFTPService: ObservableObject {
    struct PendingConflict: Identifiable {
        let id = UUID()
        let job: TransferJob
        fileprivate let continuation: CheckedContinuation<ConflictDecision, Never>
    }

    @Published private(set) var states: [String: MasterConnection.State] = [:] {
        didSet { logConnectionChanges(from: oldValue) }
    }
    @Published private(set) var jobs: [TransferJob] = []
    @Published var pendingConflict: PendingConflict?
    /// Trabajos que terminaron bien (para refrescar el panel de destino, en SFTP o en una pestaña).
    let finished = PassthroughSubject<TransferJob, Never>()
    /// Host de TermHub con contraseña: el maestro la toma del Keychain vía askpass.
    var passwordHost: (String) -> ManagedHost? = { _ in nil }
    /// Archivos de una cuenta S3 (los da `S3Service`).
    var s3FileSystem: (UUID) throws -> S3FileSystem = { _ in throw FileSystemError.unavailable }

    private var connections: [String: MasterConnection] = [:]
    /// Apertura en curso por host: las llamadas concurrentes esperan la misma.
    private var opening: [String: Task<MasterConnection.State, Never>] = [:]
    /// Hosts de los paneles de SFTP: no se cierran por inactividad mientras están a la vista.
    var activeHosts: Set<String> = []
    private var lastUse: [String: Date] = [:]
    /// Conexión de cada pestaña remota abierta (su ControlMaster), para el panel de archivos.
    private var tabs: [UUID: RemoteFileSystem] = [:]
    private var idleTimer: Timer?
    private(set) var queue: TransferQueue!
    static let idleLimit: TimeInterval = 10 * 60

    init() {
        queue = TransferQueue(operations: .init(
            exists: { [weak self] job, path in
                guard let self else { return false }
                return try await self.fileSystem(for: job.to).exists(path)
            },
            transfer: { [weak self] job, destination, replace, progress in
                guard let self else { throw CancellationError() }
                try await self.transfer(job, to: destination, replace: replace, progress: progress)
            }))
        queue.onChange = { [weak self] in self?.jobs = self?.queue.jobs ?? [] }
        queue.onFinished = { [weak self] job in self?.finished.send(job) }
        queue.onCompleted = { job, seconds in Self.logCompleted(job, seconds: seconds) }
        queue.resolver = { [weak self] job in
            await withCheckedContinuation { continuation in
                guard let self else { return continuation.resume(returning: ConflictDecision(choice: .skip, applyToAll: false)) }
                self.pendingConflict = PendingConflict(job: job, continuation: continuation)
            }
        }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeIdle() }
        }
        Self.killOrphans()
    }

    func state(of alias: String) -> MasterConnection.State { states[alias] ?? .closed }

    // MARK: Registro

    private func logConnectionChanges(from old: [String: MasterConnection.State]) {
        for alias in Set(old.keys).union(states.keys) {
            let before = old[alias] ?? .closed, after = states[alias] ?? .closed
            guard before != after else { continue }
            switch after {
            case .ready: LogService.record(.connection, .info, subject: alias, "Conexión SFTP lista")
            case .failed(let reason):
                LogService.record(.connection, .error, subject: alias, "No se pudo conectar por SFTP", detail: reason)
            case .closed where before == .ready: LogService.record(.connection, .info, subject: alias, "Conexión SFTP cerrada")
            case .closed, .connecting: break
            }
        }
    }

    private static func logCompleted(_ job: TransferJob, seconds: TimeInterval) {
        let route = "\(job.from.label) → \(job.to.label)"
        let detail = "\(job.source) → \(job.destination)"
        let size = job.total.map { " · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
        switch job.state {
        case .done:
            LogService.record(.transfer, .info, subject: route,
                              "Copiado «\(job.name)»\(size) en \(LogService.duration(seconds))", detail: detail)
        case .skipped:
            LogService.record(.transfer, .info, subject: route, "Se saltó «\(job.name)»: ya existía", detail: detail)
        case .cancelled:
            LogService.record(.transfer, .warning, subject: route, "Se canceló «\(job.name)»", detail: detail)
        case .failed(let reason):
            LogService.record(.transfer, .error, subject: route, "Falló «\(job.name)»", detail: detail + "\n" + reason)
        case .queued, .running: break
        }
    }

    // MARK: Conexiones

    /// Archivos del host por su conexión propia; la abre si hace falta.
    func remoteFileSystem(_ alias: String) async throws -> RemoteFileSystem {
        let connection = try connection(for: alias)
        lastUse[alias] = Date()
        if connection.state != .ready {
            let task: Task<MasterConnection.State, Never>
            if let pending = opening[alias] {
                task = pending
            } else {
                let passwordAuth = passwordHost(alias) != nil
                task = Task { await connection.open(passwordAuth: passwordAuth) }
                opening[alias] = task
                states[alias] = .connecting
            }
            let state = await task.value
            opening[alias] = nil
            states[alias] = state
            switch state {
            case .ready: break
            case .failed(let reason): throw FileSystemError.failed(reason)
            case .closed, .connecting: throw FileSystemError.unavailable
            }
        }
        return RemoteFileSystem(alias: alias, controlPath: connection.controlPath, cacheDirectory: Self.cache)
    }

    func disconnect(_ alias: String) {
        connections.removeValue(forKey: alias)?.close()
        opening[alias] = nil
        states[alias] = .closed
    }

    func closeAll() {
        // Una pregunta abierta dejaría la cola esperando para siempre.
        resolveConflict(ConflictDecision(choice: .skip, applyToAll: true))
        queue.cancelAll()
        for connection in connections.values { connection.close() }
        connections.removeAll()
        states.removeAll()
    }

    var hasActiveTransfers: Bool { queue.hasActiveTransfers }

    // MARK: Pestañas

    /// La pestaña remota `id` ya tiene conexión: su panel de archivos puede transferir por ella.
    func register(tab id: UUID, fileSystem: RemoteFileSystem) { tabs[id] = fileSystem }
    func unregister(tab id: UUID) { tabs[id] = nil }

    // MARK: Transferencias

    /// Copia `entries` (del extremo `from`) a la carpeta `directory` del extremo `to`.
    func transfer(_ entries: [FileEntry], from: TransferEndpoint, to: TransferEndpoint, directory: String) {
        guard from != to, !entries.isEmpty, !directory.isEmpty else { return }
        let jobs = entries.map {
            TransferJob(from: from, to: to, source: $0.path, destinationDirectory: directory, destinationName: $0.name,
                        isDirectory: $0.kind == .directory, total: $0.kind == .directory ? nil : $0.size)
        }
        queue.enqueue(jobs)
        // Carpetas: el total llega después (suma local o `du` remoto), para la barra de progreso.
        for job in jobs where job.isDirectory {
            Task {
                let size: Int64?
                if from.isLocal {
                    let source = URL(fileURLWithPath: job.source)
                    size = await Task.detached { FileTransfer.localSize(of: source) }.value
                } else if case .s3(let id, _) = from, let s3 = try? s3FileSystem(id) {
                    size = await S3Transfer.size(of: job.source, in: s3)
                } else if let remote = try? await remote(from) {
                    size = await FileTransfer.remoteSize(of: job.source, in: remote)
                } else {
                    size = nil
                }
                if let size { queue.setTotal(size, for: job.id) }
            }
        }
    }

    func cancel(_ id: UUID) { queue.cancel(id) }
    func clearFinished() { queue.clearFinished() }

    func resolveConflict(_ decision: ConflictDecision) {
        guard let pending = pendingConflict else { return }
        pendingConflict = nil
        pending.continuation.resume(returning: decision)
    }

    // MARK: Privado

    private func fileSystem(for endpoint: TransferEndpoint) async throws -> any FileSystem {
        switch endpoint {
        case .local: LocalFileSystem()
        case .s3(let id, _): try s3FileSystem(id)
        case .host, .tab: try await remote(endpoint)
        }
    }

    /// Extremo resuelto para `S3Transfer`.
    private func side(_ endpoint: TransferEndpoint) async throws -> S3Transfer.Side {
        switch endpoint {
        case .local: .local
        case .s3(let id, _): .s3(try s3FileSystem(id))
        case .host, .tab: .remote(try await remote(endpoint))
        }
    }

    private func remote(_ endpoint: TransferEndpoint) async throws -> RemoteFileSystem {
        switch endpoint {
        case .local, .s3: throw FileSystemError.unavailable
        case .host(let alias): return try await remoteFileSystem(alias)
        case .tab(let id, _):
            guard let fileSystem = tabs[id] else { throw FileSystemError.failed("Se cerró la pestaña de ese servidor.") }
            return fileSystem
        }
    }

    private func transfer(_ job: TransferJob, to destination: String, replace: Bool,
                          progress: @escaping FileTransfer.Progress) async throws {
        let hosts = [job.from, job.to].compactMap { if case .host(let alias) = $0 { alias } else { nil } }
        for alias in hosts { lastUse[alias] = Date() }
        defer { for alias in hosts { lastUse[alias] = Date() } }
        // Con S3 en algún lado, decide el par de extremos.
        if case .s3 = job.from {
            return try await transferS3(job, to: destination, replace: replace, progress: progress)
        }
        if case .s3 = job.to {
            return try await transferS3(job, to: destination, replace: replace, progress: progress)
        }
        switch job.direction {
        case .upload:
            try await FileTransfer.upload(URL(fileURLWithPath: job.source), to: remote(job.to), path: destination,
                                          replace: replace, progress: progress)
        case .download:
            try await FileTransfer.download(from: remote(job.from), path: job.source, isDirectory: job.isDirectory,
                                            to: URL(fileURLWithPath: destination), replace: replace, progress: progress)
        case .relay:
            try await FileTransfer.relay(from: remote(job.from), path: job.source, isDirectory: job.isDirectory,
                                         size: job.total, to: remote(job.to), path: destination, replace: replace,
                                         progress: progress)
        }
    }

    private func transferS3(_ job: TransferJob, to destination: String, replace: Bool,
                            progress: @escaping FileTransfer.Progress) async throws {
        try await S3Transfer.transfer(from: side(job.from), path: job.source, isDirectory: job.isDirectory,
                                      size: job.total, to: side(job.to), path: destination, replace: replace,
                                      progress: progress)
    }

    private func connection(for alias: String) throws -> MasterConnection {
        if let existing = connections[alias] { return existing }
        guard SSHHost(alias: alias).isSafeAlias, let path = Self.newControlPath() else {
            throw FileSystemError.failed("No se pudo preparar la conexión con \(alias).")
        }
        let connection = MasterConnection(alias: alias, controlPath: path, environment: environment(for: passwordHost(alias)))
        // Una caída del maestro llega a la UI (deja de decir "Conectado").
        connection.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self, self.connections[alias] === connection, self.opening[alias] == nil else { return }
                self.states[alias] = state
            }
        }
        connections[alias] = connection
        return connection
    }

    /// Conexiones sin uso por 10 minutos, sin transferencias en curso y fuera de los paneles.
    private func closeIdle() {
        var busy = Set<String>()
        for job in jobs where !job.state.isFinished {
            for case .host(let alias) in [job.from, job.to] { busy.insert(alias) }
        }
        for (alias, date) in lastUse where Date().timeIntervalSince(date) > Self.idleLimit && !busy.contains(alias)
            && !activeHosts.contains(alias) {
            disconnect(alias)
            lastUse[alias] = nil
        }
    }

    /// Hosts con contraseña: askpass de TermHub sin diálogos (no hay terminal).
    private func environment(for managed: ManagedHost?) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        guard let managed, let executable = Bundle.main.executableURL?.path else { return environment }
        environment["SSH_ASKPASS"] = executable
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment[Askpass.hostVariable] = managed.alias
        environment[Askpass.hostNameVariable] = managed.hostName
        if let user = managed.user { environment[Askpass.userVariable] = user }
        environment[ConnectionTest.noUIVariable] = "1"
        return environment
    }

    static let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TermHub/remote")

    /// Mismo directorio corto (0700) que las pestañas: un socket Unix admite ~104 bytes.
    private static func newControlPath() -> String? {
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TermHub/s")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return nil
        }
        return directory.appendingPathComponent("f" + UUID().uuidString.prefix(7).lowercased()).path
    }

    /// Maestros de una sesión anterior que se cerró de golpe (colgados de launchd).
    private static func killOrphans() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-P", "1", "-U", String(getuid()), "-f", "Tag=\(MasterConnection.tagPrefix)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
