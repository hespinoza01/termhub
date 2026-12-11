import Foundation
import TermHubCore

/// Registro de actividad de la app (sección Logs). Las fuentes llaman `LogService.record`;
/// la escritura va fuera del hilo principal y `revision` avisa a la vista que hay algo nuevo.
///
/// Nunca registrar secretos (contraseñas, llaves, tokens, URL firmadas) ni contenido de
/// archivos: solo qué pasó, dónde (host, cuenta, ruta) y el error.
@MainActor
final class LogService: ObservableObject {
    /// La instancia de la app, para los modelos que no tienen acceso al `SessionStore`.
    private(set) static var shared: LogService?

    /// Cambia con cada entrada guardada o al borrar: la vista recarga.
    @Published private(set) var revision = 0
    /// Último fallo al escribir o leer el registro (la BD no está disponible, etc.).
    @Published private(set) var lastError: String?

    private let log: ActivityLog?
    private var pruneTask: Task<Void, Never>?
    private var bumpPending = false

    init(log: ActivityLog?) {
        self.log = log
        if log == nil { lastError = "La base de datos no está disponible: no se guarda el registro." }
        Self.shared = self
        // Retención: al abrir y cada hora.
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.prune()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    deinit { pruneTask?.cancel() }

    var isAvailable: Bool { log != nil }

    static func record(_ category: ActivityEntry.Category, _ level: ActivityEntry.Level, subject: String? = nil,
                       _ message: String, detail: String? = nil) {
        shared?.record(category, level, subject: subject, message, detail: detail)
    }

    func record(_ category: ActivityEntry.Category, _ level: ActivityEntry.Level, subject: String? = nil,
                _ message: String, detail: String? = nil) {
        guard let log else { return }
        // La hora es la del evento, no la de la escritura (el orden se mantiene aunque
        // dos escrituras terminen en desorden).
        let date = Date()
        Task {
            do {
                try await log.append(category, level, subject: subject, message: message, detail: detail, at: date)
                lastError = nil
                bump()
            } catch {
                lastError = "No se pudo guardar el registro: \(error.localizedDescription)"
            }
        }
    }

    func entries(_ filter: ActivityFilter, limit: Int) async -> [ActivityEntry] {
        guard let log else { return [] }
        do {
            let entries = try await log.entries(filter, limit: limit)
            lastError = nil
            return entries
        } catch {
            lastError = "No se pudo leer el registro: \(error.localizedDescription)"
            return []
        }
    }

    func clear() async {
        guard let log else { return }
        do {
            try await log.clear()
            lastError = nil
            revision += 1
        } catch {
            lastError = "No se pudo borrar el registro: \(error.localizedDescription)"
        }
    }

    private func prune() async {
        guard let log else { return }
        do {
            if try await log.prune() > 0 { bump() }
        } catch {
            lastError = "No se pudo limpiar el registro viejo: \(error.localizedDescription)"
        }
    }

    /// Junta los avisos de una ráfaga (una transferencia de muchos archivos, un borrado
    /// masivo) en una sola recarga de la vista.
    private func bump() {
        guard !bumpPending else { return }
        bumpPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            bumpPending = false
            revision += 1
        }
    }

    // MARK: - Ayudas para las fuentes

    /// Dónde ocurre una operación de archivos: host, bucket o este Mac.
    static func subject(of fileSystem: (any FileSystem)?) -> String? {
        switch fileSystem {
        case let remote as RemoteFileSystem: remote.alias
        case let s3 as S3FileSystem: s3.bucket.map { "S3 \($0)" } ?? "S3"
        case is LocalFileSystem: "este Mac"
        default: nil
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        seconds < 1 ? "menos de 1 s" : Duration.seconds(Int(seconds.rounded()))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }
}
