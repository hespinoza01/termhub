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

    let store = AgentKeyStore()
    /// Passphrase del respaldo: en el Keychain de este Mac, para respaldar sin preguntar.
    private let vaultPassphrase = KeychainStore(service: "TermHub Vault")
    nonisolated private static let vaultAccount = "backup"
    private static let folderDefaultsKey = "agentBackupFolder"
    private var server: SSHAgentServer?
    private var backupTask: Task<Void, Never>?

    init() {
        backupFolder = UserDefaults.standard.string(forKey: Self.folderDefaultsKey).map { URL(fileURLWithPath: $0) }
        reload()
    }

    // MARK: Ciclo de vida

    func start() {
        guard server == nil else { return }
        let server = SSHAgentServer(socketPath: ManagedHost.termHubAgent, store: store) { request in
            await AgentService.confirm(request)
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
    private static func confirm(_ request: SSHAgentServer.SignRequest) async -> Bool {
        await MainActor.run {
            let alert = NSAlert()
            alert.messageText = "¿Usar la llave «\(request.key.name)»?"
            alert.informativeText = "\(processDescription(request.peerPID)) pide firmar con ella para autenticarse.\n\n"
                + request.key.fingerprint
            alert.addButton(withTitle: "Rechazar")
            alert.addButton(withTitle: "Permitir")
            NSApp.activate()
            return alert.runModal() == .alertSecondButtonReturn
        }
    }

    private static func processDescription(_ pid: pid_t) -> String {
        guard pid > 0 else { return "Un proceso" }
        var name = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &name, UInt32(name.count))
        let process = length > 0 ? String(cString: name) : "proceso"
        return "«\(process)» (pid \(pid))"
    }

    // MARK: Llaves

    /// Nombre de archivo simple para `~/.ssh/termhub-<nombre>.pub`.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// Comentario de la llave: texto imprimible, sin controles ni saltos de línea.
    static func isValidComment(_ comment: String) -> Bool {
        comment.count <= 128 && comment.unicodeScalars.allSatisfy {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    func add(_ key: SSHKey, name: String) throws {
        guard Self.isValidName(name) else { throw AgentKeyStore.Failure.corrupted }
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
        UserDefaults.standard.removeObject(forKey: Self.folderDefaultsKey)
    }

    /// Reescribe la bóveda completa fuera del hilo principal (derivar tarda ~1 s).
    func scheduleBackup() {
        guard let folder = backupFolder else { return }
        let store = store, keychain = vaultPassphrase
        backupTask?.cancel()
        backupTask = Task {
            let result = await Task.detached(priority: .utility) { () -> Result<Void, Error> in
                Result {
                    guard let passphrase = try keychain.password(for: Self.vaultAccount) else {
                        throw KeyVault.Failure.wrongPassphrase
                    }
                    let entries = try store.list().map {
                        KeyVault.Entry(metadata: $0, privateSection: try store.privateKey($0.id).privateSection)
                    }
                    var (vault, key) = try KeyVault.create(passphrase: passphrase, rounds: KeyVault.calibratedRounds())
                    try vault.seal(entries, key: key)
                    try vault.write(to: folder.appendingPathComponent(KeyVault.fileName))
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success:
                lastBackup = Date().formatted(date: .abbreviated, time: .shortened)
            case .failure(KeyVault.Failure.wrongPassphrase):
                lastError = "Falta la passphrase del respaldo: configúrala de nuevo."
            case .failure(let error):
                lastError = "No se pudo respaldar: \(error)"
            }
        }
    }

    /// Agrega las llaves del respaldo que no estén ya; devuelve cuántas.
    func restore(from file: URL, passphrase: String) async throws -> Int {
        let store = store
        let added = try await Task.detached(priority: .userInitiated) { () -> Int in
            let vault = try KeyVault.read(from: file)
            let entries = try vault.open(key: vault.unlock(passphrase: passphrase))
            let missing = KeyVault.merge(existing: try store.list(), restored: entries)
            for entry in missing {
                let key = try SSHKey(privateSection: entry.privateSection)
                guard key.publicBlob == entry.metadata.publicBlob else { throw KeyVault.Failure.corrupted }
                try store.add(key, name: entry.metadata.name, confirm: entry.metadata.confirm,
                              id: entry.metadata.id, createdAt: entry.metadata.createdAt)
            }
            return missing.count
        }.value
        reload()
        if added > 0 { scheduleBackup() }
        return added
    }
}
