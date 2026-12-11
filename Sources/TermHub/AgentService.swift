import AppKit
import Foundation
import TermHubCore

/// Agente SSH de TermHub dentro de la app: arranca con ella y se detiene al salir.
/// Las llaves viven en el Keychain (`AgentKeyStore`); el respaldo, si hay carpeta
/// configurada, se reescribe tras cada cambio (`KeyVault`).
@MainActor
final class AgentService: ObservableObject {
    enum Status: Equatable {
        case stopped
        case running
        case failed(String)
    }

    @Published private(set) var keys: [StoredKey] = []
    @Published private(set) var status = Status.stopped
    @Published private(set) var backupFolder: URL?
    @Published private(set) var lastBackup: String?
    @Published var lastError: String?
    /// Aprobaciones recordadas vigentes (para el Llavero).
    @Published private(set) var approvalsCount = 0

    let store = AgentKeyStore()
    /// Passphrase del respaldo: en el Keychain de este Mac, para respaldar sin preguntar.
    private let vaultPassphrase = KeychainStore(service: "TermHub Vault")
    nonisolated private static let vaultAccount = "backup"
    private static let folderDefaultsKey = "agentBackupFolder"
    private var server: SSHAgentServer?
    /// Un solo respaldo a la vez: si llega otro cambio mientras corre, se repite al
    /// terminar. Dos en paralelo podrían dejar en disco el que leyó el Keychain antes.
    private var backupRunning = false
    private var backupDirty = false
    /// "Permitir" con plazo, por llave y programa. Solo en memoria.
    private let approvals = AgentApprovals()
    /// Una pregunta a la vez: las firmas que llegan mientras el diálogo está abierto esperan
    /// y luego ven la aprobación recordada, en vez de apilar diálogos.
    private var confirmationTail: Task<Bool, Never>?
    private var observers: [NSObjectProtocol] = []
    private static let durationDefaultsKey = "agentApprovalDuration"

    init() {
        backupFolder = UserDefaults.standard.string(forKey: Self.folderDefaultsKey).map { URL(fileURLWithPath: $0) }
        reload()
        // Suspender o bloquear la pantalla vence las aprobaciones "hasta suspender".
        let clear: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.approvals.clearOnSleep()
                self?.refreshApprovalsCount()
            }
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: clear))
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main, using: clear))
    }

    // MARK: Ciclo de vida

    func start() {
        guard server == nil else { return }
        let server = SSHAgentServer(socketPath: ManagedHost.termHubAgent, store: store) { [weak self] request in
            await self?.confirm(request) ?? false
        }
        do {
            try server.start()
            self.server = server
            status = .running
        } catch SSHAgentServer.Failure.alreadyRunning {
            status = .failed("Otra instancia de TermHub ya está sirviendo el agente.")
        } catch {
            status = .failed("No se pudo abrir el agente: \(error)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
        status = .stopped
    }

    func reload() {
        do {
            keys = try store.list()
        } catch {
            lastError = "No se pudo leer el Keychain: \(error)"
        }
    }

    // MARK: Confirmación

    /// Pregunta antes de firmar con una llave marcada «confirmar cada uso».
    private func confirm(_ request: SSHAgentServer.SignRequest) async -> Bool {
        // Conexiones abiertas por la propia app: el usuario ya eligió conectarse.
        // Solo si ssh se ligó a su propia sesión (no un reenvío `ssh -A`).
        if request.boundForAuthentication, PeerTrust.isAppSSH(auditToken: request.peerAuditToken) { return true }
        let previous = confirmationTail
        // El servidor deja de esperar a los 120 s: una pregunta que llega tarde (detrás de
        // otra abierta) ya no corresponde a ninguna firma y no se muestra ni se recuerda.
        let deadline = Date().addingTimeInterval(115)
        let task = Task { @MainActor [weak self] () -> Bool in
            _ = await previous?.value
            guard Date() < deadline else { return false }
            return self?.ask(request, deadline: deadline) ?? false
        }
        confirmationTail = task
        return await task.value
    }

    /// Diálogo Permitir/Rechazar con "Recordar". Un reenvío del agente (`ssh -A` desde un
    /// servidor) siempre pregunta y nunca se recuerda: el servidor no hereda el permiso.
    private func ask(_ request: SSHAgentServer.SignRequest, deadline: Date) -> Bool {
        let fingerprint = request.key.fingerprint
        // Se vuelve a leer el ejecutable al firmar: un proceso que conectó y luego hizo
        // exec de otro binario no hereda la aprobación de ese otro.
        let remember = AgentApprovals.canRemember(
            bound: request.boundForAuthentication, forwarded: request.forwarded,
            executableAtConnect: request.peerExecutable, executableNow: SSHAgentServer.executablePath(request.peerPID))
        let client = remember ? request.peerExecutable : nil
        let process = Self.processDescription(request.peerPID)
        let detail = "\(process)\n\(fingerprint)" + (request.forwarded ? "\nReenviada desde un servidor (ssh -A)." : "")
        if let client, approvals.isApproved(fingerprint: fingerprint, client: client) {
            LogService.record(.agent, .info, subject: request.key.name, "Firma aprobada (aprobación recordada)", detail: detail)
            return true
        }

        let alert = NSAlert()
        alert.messageText = "¿Usar la llave «\(request.key.name)»?"
        var info = "\(Self.processDescription(request.peerPID)) pide firmar con ella para autenticarse.\n\n\(fingerprint)"
        if request.forwarded {
            info += "\n\nLlega reenviada desde un servidor (ssh -A): esta aprobación no se puede recordar."
        } else if client == nil {
            info += "\n\nSolo se puede recordar para ssh conectado directo desde este Mac."
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Rechazar")
        alert.addButton(withTitle: "Permitir")

        let durations = AgentApprovals.Duration.allCases
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: durations.map(\.title))
        let saved = UserDefaults.standard.string(forKey: Self.durationDefaultsKey)
            .flatMap(AgentApprovals.Duration.init(rawValue:)) ?? .once
        popup.selectItem(at: durations.firstIndex(of: client == nil ? .once : saved) ?? 0)
        popup.isEnabled = client != nil
        let label = NSTextField(labelWithString: "Recordar:")
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        row.frame = NSRect(x: 0, y: 0, width: 300, height: 26)
        alert.accessoryView = row

        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn else {
            LogService.record(.agent, .warning, subject: request.key.name, "Firma rechazada", detail: detail)
            return false
        }
        guard Date() < deadline else {
            LogService.record(.agent, .warning, subject: request.key.name, "Firma vencida: se aprobó tarde", detail: detail)
            return false
        }
        var message = "Firma aprobada"
        if let client {
            let duration = durations[max(popup.indexOfSelectedItem, 0)]
            UserDefaults.standard.set(duration.rawValue, forKey: Self.durationDefaultsKey)
            approvals.approve(fingerprint: fingerprint, client: client, for: duration)
            refreshApprovalsCount()
            if duration != .once { message += " y recordada (\(duration.title.lowercased()))" }
        }
        LogService.record(.agent, .info, subject: request.key.name, message, detail: detail)
        return true
    }

    /// Olvida todas las aprobaciones recordadas: la próxima firma vuelve a preguntar.
    func forgetApprovals() {
        approvals.clearAll()
        refreshApprovalsCount()
    }

    private func refreshApprovalsCount() { approvalsCount = approvals.count }

    private static func processDescription(_ pid: pid_t) -> String {
        guard pid > 0 else { return "Un proceso" }
        var name = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &name, UInt32(name.count))
        let process = length > 0 ? String(cString: name) : "proceso"
        return "«\(process)» (pid \(pid))"
    }

    // MARK: Llaves

    /// Nombre de archivo simple para `~/.ssh/termhub-<nombre>.pub`.
    nonisolated static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// Comentario de la llave: texto imprimible, sin controles ni saltos de línea.
    nonisolated static func isValidComment(_ comment: String) -> Bool {
        comment.count <= 128 && comment.unicodeScalars.allSatisfy {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    enum NameError: Error { case invalid, taken }

    /// El nombre da `~/.ssh/termhub-<nombre>.pub`: dos llaves con el mismo pisarían su `.pub`.
    func add(_ key: SSHKey, name: String) throws {
        guard Self.isValidName(name) else { throw NameError.invalid }
        // APFS no distingue mayúsculas: «Prod» y «prod» serían el mismo `.pub`.
        guard !keys.contains(where: { $0.name.lowercased() == name.lowercased() }) else { throw NameError.taken }
        try store.add(key, name: name)
        reload()
        scheduleBackup()
    }

    func delete(_ stored: StoredKey) {
        do {
            try store.delete(stored.id)
        } catch {
            lastError = "No se pudo borrar la llave: \(error)"
        }
        reload()
        scheduleBackup()
    }

    func setConfirm(_ stored: StoredKey, _ confirm: Bool) {
        do {
            try store.setConfirm(stored.id, confirm)
        } catch {
            lastError = "No se pudo cambiar la llave: \(error)"
        }
        reload()
        scheduleBackup()
    }

    /// La pública en `~/.ssh/termhub-<nombre>.pub` (para fijarla a un host o `ssh-copy-id`).
    func writePublicKey(_ stored: StoredKey) throws -> URL {
        guard Self.isValidName(stored.name) else { throw NameError.invalid }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/termhub-\(stored.name).pub")
        try Data((stored.publicKeyLine + "\n").utf8).write(to: url, options: .atomic)
        return url
    }

    // MARK: Respaldo

    var hasBackupPassphrase: Bool { vaultPassphrase.hasPassword(for: Self.vaultAccount) }

    func configureBackup(folder: URL, passphrase: String?) throws {
        if let passphrase { try vaultPassphrase.save(passphrase, for: Self.vaultAccount) }
        backupFolder = folder
        UserDefaults.standard.set(folder.path, forKey: Self.folderDefaultsKey)
        scheduleBackup()
    }

    func disableBackup() {
        backupFolder = nil
        backupDirty = false
        UserDefaults.standard.removeObject(forKey: Self.folderDefaultsKey)
    }

    /// Primer nombre libre a partir de `base` (`base`, `base-2`, …).
    func uniqueName(_ base: String) -> String {
        var name = base, counter = 2
        while keys.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            name = "\(base)-\(counter)"
            counter += 1
        }
        return name
    }

    /// Reescribe la bóveda fuera del hilo principal (derivar tarda ~1 s), conservando
    /// las llaves que ya tenía (`KeyVault.backup`).
    func scheduleBackup() {
        guard backupFolder != nil else { return }
        backupDirty = true
        guard !backupRunning else { return }
        backupRunning = true
        let store = store, keychain = vaultPassphrase
        Task {
            defer { backupRunning = false }
            while backupDirty, let folder = backupFolder {
                backupDirty = false
                let result = await Task.detached(priority: .utility) { () -> Result<Int, Error> in
                    Result {
                        guard let passphrase = try keychain.password(for: Self.vaultAccount) else {
                            throw KeyVault.Failure.wrongPassphrase
                        }
                        let entries = try store.list().map {
                            KeyVault.Entry(metadata: $0, privateSection: try store.privateKey($0.id).privateSection)
                        }
                        return try KeyVault.backup(entries, to: folder.appendingPathComponent(KeyVault.fileName),
                                                   passphrase: passphrase, rounds: KeyVault.calibratedRounds())
                    }
                }.value
                switch result {
                case .success(let count):
                    lastBackup = Date().formatted(date: .abbreviated, time: .shortened) + " (\(count) llave(s))"
                case .failure(KeyVault.Failure.wrongPassphrase):
                    lastError = "Falta la passphrase del respaldo: configúrala de nuevo."
                case .failure(KeyVault.Failure.foreignVault):
                    lastError = "En esa carpeta ya hay un respaldo con otra passphrase: restáuralo con su passphrase "
                        + "o elige otra carpeta. No se sobrescribió."
                case .failure(let error):
                    lastError = "No se pudo respaldar: \(error)"
                }
            }
        }
    }

    /// Agrega las llaves del respaldo que no estén ya; devuelve cuántas.
    func restore(from file: URL, passphrase: String) async throws -> Int {
        let store = store
        let added = try await Task.detached(priority: .userInitiated) { () -> Int in
            let vault = try KeyVault.read(from: file)
            let entries = try vault.open(key: vault.unlock(passphrase: passphrase))
            let existing = try store.list()
            var names = Set(existing.map { $0.name.lowercased() })
            for entry in KeyVault.merge(existing: existing, restored: entries) {
                let key = try SSHKey(privateSection: entry.privateSection)
                guard key.publicBlob == entry.metadata.publicBlob else { throw KeyVault.Failure.corrupted }
                // El nombre del respaldo va a una ruta en ~/.ssh: se valida igual que uno nuevo.
                var name = Self.isValidName(entry.metadata.name) ? entry.metadata.name : "restaurada"
                let base = name
                var counter = 2
                while names.contains(name.lowercased()) {
                    name = "\(base)-\(counter)"
                    counter += 1
                }
                names.insert(name.lowercased())
                try store.add(key, name: name, confirm: entry.metadata.confirm,
                              id: entry.metadata.id, createdAt: entry.metadata.createdAt)
            }
            return names.count - existing.count
        }.result
        // Aunque falle a la mitad, lo ya agregado se muestra y se respalda.
        let before = keys.count
        reload()
        if keys.count > before { scheduleBackup() }
        return try added.get()
    }
}
