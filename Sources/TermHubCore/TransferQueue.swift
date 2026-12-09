import Foundation

/// Un lado de una transferencia: este Mac, la conexión propia de un host (sección SFTP),
/// la conexión de una pestaña abierta (panel de archivos) o una cuenta S3 / R2 / Spaces.
public enum TransferEndpoint: Hashable, Sendable {
    case local
    case host(String)
    case tab(UUID, label: String)
    case s3(UUID, label: String)

    public var isLocal: Bool { self == .local }

    /// Nombre para la UI.
    public var label: String {
        switch self {
        case .local: "este Mac"
        case .host(let alias): alias
        case .tab(_, let label), .s3(_, let label): label
        }
    }
}

/// Un archivo o carpeta a copiar de un extremo a otro.
public struct TransferJob: Identifiable, Equatable, Sendable {
    /// Derivada de los extremos: con este Mac en un lado es subida o bajada; entre dos
    /// servidores, los bytes pasan por este Mac (relay).
    public enum Direction: Sendable { case upload, download, relay }

    public enum State: Equatable, Sendable {
        case queued
        case running(bytes: Int64, total: Int64?, bytesPerSecond: Double)
        case done
        case skipped
        case failed(String)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .queued, .running: false
            case .done, .skipped, .failed, .cancelled: true
            }
        }
    }

    public let id: UUID
    public let from: TransferEndpoint
    public let to: TransferEndpoint
    /// Ruta de origen, en el extremo `from`.
    public let source: String
    /// Carpeta de destino (del otro lado) y nombre final, que puede cambiar con "mantener ambos".
    public let destinationDirectory: String
    public internal(set) var destinationName: String
    public let isDirectory: Bool
    /// Bytes totales si se conocen (para la barra de progreso).
    public var total: Int64?
    public internal(set) var state = State.queued

    public init(id: UUID = UUID(), from: TransferEndpoint, to: TransferEndpoint, source: String,
                destinationDirectory: String, destinationName: String, isDirectory: Bool, total: Int64? = nil) {
        (self.id, self.from, self.to, self.source) = (id, from, to, source)
        (self.destinationDirectory, self.destinationName, self.isDirectory, self.total) =
            (destinationDirectory, destinationName, isDirectory, total)
    }

    public var direction: Direction {
        if from.isLocal { return .upload }
        if to.isLocal { return .download }
        return .relay
    }

    public var destination: String { FilePaths.join(destinationDirectory, destinationName) }
    public var name: String { FilePaths.components(source).last ?? source }
}

/// Qué hacer si el destino ya existe.
public enum ConflictChoice: Sendable { case replace, skip, keepBoth }

public struct ConflictDecision: Sendable {
    public var choice: ConflictChoice
    /// Usar la misma respuesta para los demás conflictos de la cola.
    public var applyToAll: Bool

    public init(choice: ConflictChoice, applyToAll: Bool) {
        self.choice = choice
        self.applyToAll = applyToAll
    }
}

/// Cola de transferencias: hasta `maxConcurrent` a la vez, en orden, con resolución de
/// conflictos (una pregunta a la vez) y progreso con velocidad.
@MainActor
public final class TransferQueue {
    /// Operaciones reales, inyectables para los tests.
    public struct Operations: Sendable {
        /// ¿Hay algo en esta ruta del lado de destino del trabajo?
        public var exists: @Sendable (TransferJob, String) async throws -> Bool
        /// Transfiere a `destination`; `replace` permite pisar lo que haya.
        public var transfer: @Sendable (TransferJob, String, Bool, @escaping FileTransfer.Progress) async throws -> Void

        public init(exists: @escaping @Sendable (TransferJob, String) async throws -> Bool,
                    transfer: @escaping @Sendable (TransferJob, String, Bool, @escaping FileTransfer.Progress) async throws -> Void) {
            self.exists = exists
            self.transfer = transfer
        }
    }

    public private(set) var jobs: [TransferJob] = []
    /// Cada cambio de un trabajo (estado o progreso).
    public var onChange: (() -> Void)?
    /// Un trabajo terminó bien (para refrescar el panel de destino).
    public var onFinished: ((TransferJob) -> Void)?
    /// Un trabajo llegó a un estado final (hecho, saltado, fallido o cancelado), con lo que tardó.
    public var onCompleted: ((TransferJob, TimeInterval) -> Void)?
    /// Pregunta al usuario qué hacer con un destino que ya existe.
    public var resolver: ((TransferJob) async -> ConflictDecision)?

    private let operations: Operations
    private let maxConcurrent: Int
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var rememberedChoice: ConflictChoice?
    private var resolverTail: Task<ConflictDecision, Never>?
    nonisolated static let progressInterval: TimeInterval = 0.2

    public init(operations: Operations, maxConcurrent: Int = 2) {
        self.operations = operations
        self.maxConcurrent = maxConcurrent
    }

    public var hasActiveTransfers: Bool { jobs.contains { !$0.state.isFinished } }

    public func enqueue(_ new: [TransferJob]) {
        jobs += new
        changed()
        pump()
    }

    public func cancel(_ id: UUID) {
        if let task = tasks[id] {
            task.cancel()
        } else if let index = jobs.firstIndex(where: { $0.id == id }), !jobs[index].state.isFinished {
            jobs[index].state = .cancelled
            changed()
            onCompleted?(jobs[index], 0)
        }
    }

    public func cancelAll() {
        for job in jobs where !job.state.isFinished { cancel(job.id) }
    }

    /// Total que se supo después de encolar (p. ej. el `du` de una carpeta remota).
    public func setTotal(_ total: Int64, for id: UUID) {
        update(id) {
            $0.total = total
            if case .running(let bytes, _, let speed) = $0.state { $0.state = .running(bytes: bytes, total: total, bytesPerSecond: speed) }
        }
    }

    /// Quita de la lista lo terminado.
    public func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
        changed()
    }

    // MARK: Privado

    private func pump() {
        while tasks.count < maxConcurrent,
              let next = jobs.first(where: { $0.state == .queued && tasks[$0.id] == nil }) {
            let id = next.id
            tasks[id] = Task { [weak self] in
                await self?.run(id)
                self?.tasks[id] = nil
                self?.pump()
            }
        }
        // Cola vacía: la próxima tanda vuelve a preguntar.
        if tasks.isEmpty, !hasActiveTransfers { rememberedChoice = nil }
    }

    private func run(_ id: UUID) async {
        guard var job = job(id) else { return }
        let started = Date()
        defer {
            if let finished = self.job(id), finished.state.isFinished {
                onCompleted?(finished, Date().timeIntervalSince(started))
            }
        }
        update(id) { $0.state = .running(bytes: 0, total: $0.total, bytesPerSecond: 0) }
        do {
            var replace = false
            if try await operations.exists(job, job.destination) {
                try Task.checkCancellation()
                let choice = await decide(job)
                try Task.checkCancellation()
                switch choice {
                case .skip:
                    update(id) { $0.state = .skipped }
                    return
                case .replace:
                    replace = true
                case .keepBoth:
                    let name = try await freeName(for: job)
                    update(id) { $0.destinationName = name }
                    job.destinationName = name
                }
            }
            try Task.checkCancellation()
            let meter = ProgressMeter()
            try await operations.transfer(job, job.destination, replace) { [weak self] bytes in
                guard let speed = meter.sample(bytes, interval: Self.progressInterval) else { return }
                Task { @MainActor in
                    self?.update(id) {
                        if case .running = $0.state { $0.state = .running(bytes: bytes, total: $0.total, bytesPerSecond: speed) }
                    }
                }
            }
            update(id) { $0.state = .done }
            if let finished = self.job(id) { onFinished?(finished) }
        } catch is CancellationError {
            update(id) { $0.state = .cancelled }
        } catch let error as FileSystemError {
            update(id) { $0.state = Task.isCancelled ? .cancelled : .failed(error.message) }
        } catch {
            update(id) { $0.state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription) }
        }
    }

    /// Una pregunta a la vez; "aplicar a todos" responde las siguientes sin preguntar.
    private func decide(_ job: TransferJob) async -> ConflictChoice {
        if let rememberedChoice { return rememberedChoice }
        let previous = resolverTail
        let resolver = resolver
        let task = Task { @MainActor [weak self] () -> ConflictDecision in
            _ = await previous?.value
            if let remembered = self?.rememberedChoice { return ConflictDecision(choice: remembered, applyToAll: true) }
            let decision = await resolver?(job) ?? ConflictDecision(choice: .skip, applyToAll: false)
            // Dentro de la cadena: la siguiente pregunta ya ve la respuesta recordada.
            if decision.applyToAll { self?.rememberedChoice = decision.choice }
            return decision
        }
        resolverTail = task
        return await task.value.choice
    }

    /// `nombre (2).ext`, `nombre (3).ext`… el primero que no exista.
    private func freeName(for job: TransferJob) async throws -> String {
        for number in 2...999 {
            let candidate = Self.numberedName(job.destinationName, number, isDirectory: job.isDirectory)
            if try await !operations.exists(job, FilePaths.join(job.destinationDirectory, candidate)) { return candidate }
        }
        throw FileSystemError.failed("No hay un nombre libre para \(job.destinationName).")
    }

    /// `foto.jpg` → `foto (2).jpg`; carpetas y archivos sin extensión (o `.bashrc`) → `nombre (2)`.
    public static func numberedName(_ name: String, _ number: Int, isDirectory: Bool) -> String {
        let dot = name.lastIndex(of: ".")
        guard !isDirectory, let dot, dot != name.startIndex else { return "\(name) (\(number))" }
        return "\(name[..<dot]) (\(number))\(name[dot...])"
    }

    private func job(_ id: UUID) -> TransferJob? { jobs.first { $0.id == id } }

    private func update(_ id: UUID, _ change: (inout TransferJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        changed()
    }

    private func changed() { onChange?() }
}

/// Limita los avisos de progreso y calcula la velocidad (bytes/s).
final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime = Date()
    private var lastBytes: Int64 = 0
    private var speed: Double = 0

    /// `nil` si no pasó `interval` desde el último aviso.
    func sample(_ bytes: Int64, interval: TimeInterval) -> Double? {
        lock.withLock {
            let now = Date()
            let elapsed = now.timeIntervalSince(lastTime)
            guard elapsed >= interval else { return nil }
            let instant = Double(bytes - lastBytes) / elapsed
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            (lastTime, lastBytes) = (now, bytes)
            return speed
        }
    }
}
