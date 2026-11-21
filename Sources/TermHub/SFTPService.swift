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

    @Published private(set) var states: [String: MasterConnection.State] = [:]
    @Published private(set) var jobs: [TransferJob] = []
    @Published var pendingConflict: PendingConflict?
    /// Avisa cuando un trabajo terminó bien, con la carpeta de destino (para refrescar el panel).
    var onFinished: ((TransferJob) -> Void)?
    /// Host de TermHub con contraseña: el maestro la toma del Keychain vía askpass.
    var passwordHost: (String) -> ManagedHost? = { _ in nil }

    private var connections: [String: MasterConnection] = [:]
    /// Apertura en curso por host: las llamadas concurrentes esperan la misma.
    private var opening: [String: Task<MasterConnection.State, Never>] = [:]
    /// Host del panel remoto: no se cierra por inactividad mientras está a la vista.
    var activeHost: String?
    private var lastUse: [String: Date] = [:]
    /// Host remoto de cada trabajo.
    private var jobHosts: [UUID: String] = [:]
    private var idleTimer: Timer?
    private(set) var queue: TransferQueue!
    static let idleLimit: TimeInterval = 10 * 60

    init() {
        queue = TransferQueue(operations: .init(
            exists: { [weak self] job, path in
                guard let self else { return false }
                return try await self.fileSystem(for: job).exists(path)
            },
            transfer: { [weak self] job, destination, replace, progress in
                guard let self else { throw CancellationError() }
                try await self.transfer(job, to: destination, replace: replace, progress: progress)
            }))
        queue.onChange = { [weak self] in self?.jobs = self?.queue.jobs ?? [] }
        queue.onFinished = { [weak self] job in self?.onFinished?(job) }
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

    // MARK: Transferencias

    func upload(_ entries: [FileEntry], to directory: String, on alias: String) {
        let jobs = entries.map {
            TransferJob(direction: .upload, source: $0.path, destinationDirectory: directory, destinationName: $0.name,
                        isDirectory: $0.kind == .directory, total: $0.kind == .directory ? nil : $0.size)
        }
        enqueue(jobs, alias: alias)
        // Tamaño de carpetas locales fuera del hilo principal (puede recorrer miles de archivos).
        for job in jobs where job.isDirectory {
            let source = URL(fileURLWithPath: job.source)
            Task {
                let size = await Task.detached { FileTransfer.localSize(of: source) }.value
                queue.setTotal(size, for: job.id)
            }
        }
    }

    func download(_ entries: [FileEntry], from alias: String, to directory: String) {
        enqueue(entries.map {
            TransferJob(direction: .download, source: $0.path, destinationDirectory: directory, destinationName: $0.name,
                        isDirectory: $0.kind == .directory, total: $0.kind == .directory ? nil : $0.size)
        }, alias: alias)
    }

    func cancel(_ id: UUID) { queue.cancel(id) }
    func clearFinished() { queue.clearFinished() }

    func resolveConflict(_ decision: ConflictDecision) {
        guard let pending = pendingConflict else { return }
        pendingConflict = nil
        pending.continuation.resume(returning: decision)
    }

    // MARK: Privado

    private func enqueue(_ new: [TransferJob], alias: String) {
        for job in new { jobHosts[job.id] = alias }
        queue.enqueue(new)
        // Carpetas remotas: el total llega después (du), para la barra de progreso.
        for job in new where job.direction == .download && job.isDirectory {
            Task {
                guard let fs = try? await remoteFileSystem(alias),
                      let size = await FileTransfer.remoteSize(of: job.source, in: fs) else { return }
                queue.setTotal(size, for: job.id)
            }
        }
    }

    /// Para `exists`: el lado de destino del trabajo.
    private func fileSystem(for job: TransferJob) async throws -> any FileSystem {
        switch job.direction {
        case .download: LocalFileSystem()
        case .upload: try await remoteFileSystem(host(of: job))
        }
    }

    private func transfer(_ job: TransferJob, to destination: String, replace: Bool,
                          progress: @escaping FileTransfer.Progress) async throws {
        let alias = try host(of: job)
        let remote = try await remoteFileSystem(alias)
        lastUse[alias] = Date()
        defer { lastUse[alias] = Date() }
        switch job.direction {
        case .upload:
            try await FileTransfer.upload(URL(fileURLWithPath: job.source), to: remote, path: destination, replace: replace,
                                          progress: progress)
        case .download:
            try await FileTransfer.download(from: remote, path: job.source, isDirectory: job.isDirectory,
                                            to: URL(fileURLWithPath: destination), replace: replace, progress: progress)
        }
    }

    private func host(of job: TransferJob) throws -> String {
        guard let alias = jobHosts[job.id] else { throw FileSystemError.unavailable }
        return alias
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

    /// Conexiones sin uso por 10 minutos y sin transferencias en curso.
    private func closeIdle() {
        let busy = Set(jobs.filter { !$0.state.isFinished }.compactMap { jobHosts[$0.id] })
        for (alias, date) in lastUse where Date().timeIntervalSince(date) > Self.idleLimit && !busy.contains(alias)
            && alias != activeHost {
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
