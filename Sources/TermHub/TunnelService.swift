import Foundation
import TermHubCore

/// Túneles de la sección Port Forwarding: los guarda en la BD (vía `HostCatalog`) y
/// tiene un `TunnelSupervisor` por túnel activo. Todos se cierran al salir de la app.
@MainActor
final class TunnelService: ObservableObject {
    @Published private(set) var forwards: [PortForward] = []
    @Published private(set) var states: [UUID: TunnelSupervisor.State] = [:] {
        didSet { logChanges(from: oldValue) }
    }

    private let catalog: HostCatalog
    private var supervisors: [UUID: TunnelSupervisor] = [:]
    /// Alias que existen hoy (TermHub + ~/.ssh/config).
    var knownAliases: () -> Set<String> = { [] }
    /// Host de TermHub con contraseña guardada: el túnel la toma del Keychain vía askpass.
    var passwordHost: (String) -> ManagedHost? = { _ in nil }

    init(catalog: HostCatalog) {
        self.catalog = catalog
        forwards = catalog.portForwards()
    }

    func state(of id: UUID) -> TunnelSupervisor.State { states[id] ?? .stopped }

    /// Solo los cambios de tipo de estado (no cada reintento ni la hora de `running`).
    private func logChanges(from old: [UUID: TunnelSupervisor.State]) {
        for id in Set(old.keys).union(states.keys) {
            let before = old[id] ?? .stopped, after = states[id] ?? .stopped
            guard Self.kind(before) != Self.kind(after) || (after != before && Self.kind(after) == "failed") else { continue }
            let forward = forwards.first { $0.id == id }
            let subject = forward.map { "\($0.name.isEmpty ? $0.hostAlias : $0.name) (\($0.hostAlias))" }
            switch after {
            case .running: LogService.record(.tunnel, .info, subject: subject, "Túnel activo")
            case .reconnecting(let attempt, _, let lastError):
                LogService.record(.tunnel, .warning, subject: subject, "Túnel caído, reconectando (intento \(attempt))",
                                  detail: lastError)
            case .failed(let reason): LogService.record(.tunnel, .error, subject: subject, "Túnel detenido por un error", detail: reason)
            case .stopped where before.isActive: LogService.record(.tunnel, .info, subject: subject, "Túnel detenido")
            case .stopped, .starting: break
            }
        }
    }

    private static func kind(_ state: TunnelSupervisor.State) -> String {
        switch state {
        case .stopped: "stopped"
        case .starting: "starting"
        case .running: "running"
        case .reconnecting: "reconnecting"
        case .failed: "failed"
        }
    }

    var activeCount: Int { states.values.filter(\.isActive).count }

    func isHostKnown(_ forward: PortForward) -> Bool { knownAliases().contains(forward.hostAlias) }

    // MARK: Ciclo de vida

    /// Al abrir la app: los marcados "Iniciar al abrir TermHub" cuyo host existe.
    func startAutomatic() {
        Self.killOrphans()
        for forward in forwards where forward.autoStart && isHostKnown(forward) { start(forward.id) }
    }

    func start(_ id: UUID) {
        guard let forward = forwards.first(where: { $0.id == id }), !state(of: id).isActive else { return }
        guard isHostKnown(forward) else {
            states[id] = .failed("El host \(forward.hostAlias) no existe en TermHub ni en ~/.ssh/config.")
            return
        }
        let managed = passwordHost(forward.hostAlias)
        let arguments: [String]
        do {
            arguments = try forward.sshArguments(passwordAuth: managed != nil)
        } catch {
            states[id] = .failed("Configuración inválida del túnel: \(error).")
            return
        }
        let supervisor = TunnelSupervisor(forward: forward, arguments: arguments, environment: environment(for: managed))
        // `weak supervisor`: el closure vive dentro del supervisor (sin ciclo).
        supervisor.onChange = { [weak self, weak supervisor] _ in
            DispatchQueue.main.async {
                guard let supervisor else { return }
                // Un supervisor reemplazado (túnel editado) no pisa al nuevo.
                guard let self, self.supervisors[id] === supervisor else { return }
                // El estado actual, no el del aviso: dos avisos de hilos distintos pueden
                // llegar en desorden.
                self.states[id] = supervisor.currentState
            }
        }
        supervisors[id]?.stop()
        supervisors[id] = supervisor
        states[id] = .starting
        supervisor.start()
    }

    func stop(_ id: UUID) {
        supervisors.removeValue(forKey: id)?.stop()
        states[id] = .stopped
    }

    func stopAll() {
        for supervisor in supervisors.values { supervisor.stop() }
        supervisors.removeAll()
        states.removeAll()
    }

    // MARK: Edición

    /// Guarda; si el túnel estaba activo, lo reinicia con los datos nuevos.
    func save(_ forward: PortForward) -> String? {
        let wasActive = state(of: forward.id).isActive
        if let message = catalog.savePortForward(forward) { return message }
        forwards = catalog.portForwards()
        if wasActive {
            stop(forward.id)
            start(forward.id)
        } else {
            // Un error de la configuración anterior ya no aplica.
            states.removeValue(forKey: forward.id)
        }
        return nil
    }

    func delete(_ id: UUID) -> String? {
        stop(id)
        if let message = catalog.deletePortForward(id) { return message }
        forwards = catalog.portForwards()
        states.removeValue(forKey: id)
        return nil
    }

    // MARK: Privado

    /// Hosts con contraseña: askpass de TermHub sin diálogos (el túnel no tiene terminal),
    /// que solo responde con la contraseña guardada.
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

    /// Túneles de una sesión anterior de la app que se cerró sin detenerlos: quedan
    /// colgados de launchd (ppid 1) y llevan la marca `Tag=termhub-tunnel-…` en su argv.
    private static func killOrphans() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-P", "1", "-U", String(getuid()), "-f", "Tag=\(PortForward.tagPrefix)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}
