import Foundation

/// Aprobaciones recordadas del agente: tras "Permitir" con un plazo, la misma llave pedida
/// por el mismo programa firma sin volver a preguntar hasta que el plazo vence. Solo en
/// memoria: al cerrar TermHub se pierden todas.
public final class AgentApprovals: @unchecked Sendable {
    /// Cuánto se recuerda un "Permitir".
    public enum Duration: String, CaseIterable, Sendable {
        case once
        case minutes15
        case hour1
        case untilSleep
        case untilQuit

        public var title: String {
            switch self {
            case .once: "Solo esta vez"
            case .minutes15: "15 minutos"
            case .hour1: "1 hora"
            case .untilSleep: "Hasta suspender o bloquear el Mac"
            case .untilQuit: "Hasta cerrar TermHub"
            }
        }

        var interval: TimeInterval? {
            switch self {
            case .minutes15: 15 * 60
            case .hour1: 60 * 60
            case .once, .untilSleep, .untilQuit: nil
            }
        }
    }

    struct Key: Hashable {
        let fingerprint: String
        let client: String
    }

    struct Grant {
        let expires: Date?
        let clearsOnSleep: Bool
    }

    private let lock = NSLock()
    private var grants: [Key: Grant] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Intérpretes y shells: aprobarlos cubriría cualquier script que corran.
    static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "env", "osascript", "perl", "ruby", "node",
        "deno", "bun", "php", "lua", "tclsh", "expect",
    ]

    /// ¿Se puede recordar (o usar lo recordado) para esta conexión? Solo si ssh ligó la
    /// conexión a su propia sesión (`session-bind`, sin reenvío): un `ssh -A` cuyo cliente
    /// remoto omite el bind llega por el mismo `/usr/bin/ssh` local y no debe heredar el
    /// permiso. Tampoco para intérpretes, ni si el ejecutable cambió desde que conectó.
    public static func canRemember(bound: Bool, forwarded: Bool, executableAtConnect: String?,
                                   executableNow: String?) -> Bool {
        guard bound, !forwarded, let executable = executableAtConnect, executable == executableNow else { return false }
        let name = (executable as NSString).lastPathComponent.lowercased()
        return !interpreters.contains(name) && !name.hasPrefix("python")
    }

    /// ¿Hay una aprobación vigente para esta llave y este programa?
    public func isApproved(fingerprint: String, client: String) -> Bool {
        lock.withLock {
            let key = Key(fingerprint: fingerprint, client: client)
            guard let grant = grants[key] else { return false }
            if let expires = grant.expires, now() >= expires {
                grants[key] = nil
                return false
            }
            return true
        }
    }

    /// Guarda un "Permitir". `.once` no guarda nada.
    public func approve(fingerprint: String, client: String, for duration: Duration) {
        guard duration != .once else { return }
        let grant = Grant(expires: duration.interval.map { now().addingTimeInterval($0) },
                          clearsOnSleep: duration == .untilSleep)
        lock.withLock { grants[Key(fingerprint: fingerprint, client: client)] = grant }
    }

    /// Suspensión o bloqueo de pantalla: vencen las de "hasta suspender".
    public func clearOnSleep() {
        lock.withLock { grants = grants.filter { !$0.value.clearsOnSleep } }
    }

    public func clearAll() {
        lock.withLock { grants.removeAll() }
    }

    /// Aprobaciones vigentes (las vencidas no cuentan).
    public var count: Int {
        lock.withLock {
            let date = now()
            return grants.values.filter { $0.expires.map { date < $0 } ?? true }.count
        }
    }
}
