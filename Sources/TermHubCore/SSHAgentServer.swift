import Foundation

/// Agente SSH propio (draft-miller-ssh-agent), solo lo necesario para autenticar:
/// listar llaves (11 → 12) y firmar (13 → 14). Cualquier otro mensaje, incluido
/// agregar o quitar llaves, responde `FAILURE`: las llaves solo entran por la app.
///
/// Un hilo acepta conexiones y cada conexión tiene el suyo (lecturas bloqueantes;
/// la confirmación de la UI puede tardar lo que el usuario tarde en responder).
public final class SSHAgentServer: @unchecked Sendable {
    public struct SignRequest: Sendable {
        public let key: StoredKey
        public let peerPID: pid_t
        /// `LOCAL_PEERTOKEN` del proceso que abrió la conexión (32 bytes). Identifica
        /// ese proceso aunque luego haga `exec` (el pidversion cambia).
        public var peerAuditToken: Data? = nil
        /// ssh ligó la conexión a su sesión (`session-bind@openssh.com`) para autenticarse
        /// él mismo, sin reenvío. `false` si no lo hizo o si llegó por `ForwardAgent`.
        public var boundForAuthentication = false
        /// Ejecutable del proceso conectado, leído al aceptar la conexión (para recordar la
        /// aprobación por llave y programa). `nil` si no se pudo leer.
        public var peerExecutable: String? = nil
        /// La conexión llegó por un reenvío del agente (`ssh -A`) o con un bind sospechoso.
        public var forwarded = false
    }

    /// Estado de una conexión al agente.
    struct Connection {
        var peerPID: pid_t = 0
        var peerAuditToken: Data?
        var peerExecutable: String?
        var bound = false
        /// Alguna vez llegó un `session-bind` con `is_forwarding`, o uno que no fue el primer
        /// mensaje: nunca vuelve a `false`.
        var forwarded = false
        var messages = 0
    }

    public enum Failure: Error, Equatable {
        case pathTooLong
        case unsafeDirectory(String)
        case alreadyRunning
        case notASocket
        case system(String, Int32)
    }

    static let maxMessage = 256 * 1024
    static let maxConnections = 32

    enum Message {
        static let failure: UInt8 = 5
        static let requestIdentities: UInt8 = 11
        static let identitiesAnswer: UInt8 = 12
        static let signRequest: UInt8 = 13
        static let signResponse: UInt8 = 14
        static let success: UInt8 = 6
        static let extensionRequest: UInt8 = 27
    }

    public let socketPath: String
    private let identities: @Sendable () throws -> [StoredKey]
    private let privateKey: @Sendable (StoredKey) throws -> SSHKey
    private let confirm: @Sendable (SignRequest) async -> Bool

    private let lock = NSLock()
    private var listener: Int32 = -1
    private var clients: Set<Int32> = []
    private var socketInode: ino_t = 0

    /// `confirm` solo se llama para llaves con `confirm = true`; `false` rechaza la firma.
    public init(socketPath: String,
                identities: @escaping @Sendable () throws -> [StoredKey],
                privateKey: @escaping @Sendable (StoredKey) throws -> SSHKey,
                confirm: @escaping @Sendable (SignRequest) async -> Bool) {
        self.socketPath = (socketPath as NSString).expandingTildeInPath
        self.identities = identities
        self.privateKey = privateKey
        self.confirm = confirm
    }

    public convenience init(socketPath: String, store: AgentKeyStore,
                            confirm: @escaping @Sendable (SignRequest) async -> Bool) {
        self.init(socketPath: socketPath, identities: { try store.list() },
                  privateKey: { try store.privateKey($0.id) }, confirm: confirm)
    }

    // MARK: Ciclo de vida

    /// El hilo de `accept` retiene al servidor mientras corre: hay que llamar `stop`.
    public func start() throws {
        guard !isRunning else { return }
        try prepareDirectory()
        try removeStaleSocket()

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.system("socket", errno) }
        // Las shells y ssh que lanza la app no heredan el socket del agente.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // El directorio es 0700: nadie más llega al socket mientras se ajusta su modo.
        guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            if bound == 0 { unlink(socketPath) }
            throw Failure.system("bind", code)
        }
        var info = stat()
        lstat(socketPath, &info)
        lock.withLock {
            listener = fd
            socketInode = info.st_ino
        }
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "TermHub ssh-agent"
        thread.start()
    }

    /// Cierra el socket y las conexiones abiertas, y borra el archivo si sigue siendo el nuestro.
    public func stop() {
        // `shutdown` bajo el lock: el hilo de cada conexión cierra su fd con el mismo lock,
        // así nunca se apaga un descriptor ya cerrado y reasignado.
        let (fd, inode) = lock.withLock { () -> (Int32, ino_t) in
            defer { listener = -1; clients = []; socketInode = 0 }
            for client in clients { shutdown(client, SHUT_RDWR) }
            return (listener, socketInode)
        }
        guard fd >= 0 else { return }
        // El hilo de `accept` lo cierra al salir, en su siguiente `poll` (≤ 250 ms):
        // cerrarlo aquí dejaría ese hilo usando un descriptor que el sistema podría reasignar.
        var info = stat()
        if lstat(socketPath, &info) == 0, info.st_ino == inode { unlink(socketPath) }
    }

    public var isRunning: Bool { lock.withLock { listener >= 0 } }

    /// Directorio del socket: propio, 0700. Si existe con otro dueño o es un enlace, no se usa.
    private func prepareDirectory() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        var info = stat()
        if lstat(directory, &info) != 0 {
            guard mkdir(directory, 0o700) == 0 else { throw Failure.system("mkdir", errno) }
            guard lstat(directory, &info) == 0 else { throw Failure.system("lstat", errno) }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Failure.unsafeDirectory(directory) }
        if info.st_mode & 0o077 != 0, chmod(directory, 0o700) != 0 { throw Failure.unsafeDirectory(directory) }
    }

    /// Un socket que quedó de una ejecución que terminó mal se borra; si alguien
    /// responde en él, hay otra instancia corriendo.
    private func removeStaleSocket() throws {
        var info = stat()
        guard lstat(socketPath, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw Failure.notASocket }
        if Self.canConnect(socketPath) { throw Failure.alreadyRunning }
        unlink(socketPath)
    }

    static func canConnect(_ path: String) -> Bool {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    // MARK: Conexiones

    private func acceptLoop(_ fd: Int32) {
        // `accept` bloqueado no despierta en macOS al cerrar el socket desde otro hilo:
        // se espera con `poll` y un tope corto, revisando si `stop` ya corrió.
        while lock.withLock({ listener == fd }) {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 250) > 0 else { continue }
            let client = accept(fd, nil, nil)
            if client < 0 {
                usleep(50_000) // p. ej. EMFILE: sin pausa el loop giraría al 100 %
                continue
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var uid: uid_t = 0, gid: gid_t = 0
            let admitted = lock.withLock { () -> Bool in
                guard listener == fd, clients.count < Self.maxConnections else { return false }
                clients.insert(client)
                return true
            }
            // Solo procesos de este mismo usuario.
            guard admitted, getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                if admitted { lock.withLock { _ = clients.remove(client) } }
                close(client)
                continue
            }
            let thread = Thread { [weak self] in
                self?.serve(client)
                if let self {
                    self.lock.withLock {
                        self.clients.remove(client)
                        close(client)
                    }
                } else {
                    close(client)
                }
            }
            thread.name = "TermHub ssh-agent conexión"
            thread.start()
        }
        close(fd)
    }

    private func serve(_ client: Int32) {
        let pid = Self.peerPID(client)
        var connection = Connection(peerPID: pid, peerAuditToken: Self.peerAuditToken(client),
                                    peerExecutable: Self.executablePath(pid))
        while let message = Self.readMessage(client) {
            let reply = handle(message, connection: &connection)
            guard Self.writeMessage(client, reply) else { return }
        }
    }

    func handle(_ message: Data, peerPID: pid_t) -> Data {
        var connection = Connection(peerPID: peerPID)
        return handle(message, connection: &connection)
    }

    func handle(_ message: Data, connection: inout Connection) -> Data {
        connection.messages += 1
        var reader = SSHWireReader(message)
        guard let type = try? reader.uint8() else { return Data([Message.failure]) }
        switch type {
        case Message.requestIdentities:
            guard reader.isAtEnd, let keys = try? identities() else { return Data([Message.failure]) }
            var answer = SSHWireWriter()
            answer.uint8(Message.identitiesAnswer)
            answer.uint32(UInt32(keys.count))
            for key in keys {
                answer.string(key.publicBlob)
                answer.string(key.comment)
            }
            return answer.data
        case Message.signRequest:
            guard let blob = try? reader.string(), let data = try? reader.string(), let flags = try? reader.uint32(),
                  reader.isAtEnd,
                  let matches = (try? identities())?.filter({ $0.publicBlob == blob }), let stored = matches.first
            else { return Data([Message.failure]) }
            // Con la misma llave guardada dos veces, basta que una pida confirmación.
            if matches.contains(where: \.confirm) {
                let request = SignRequest(key: stored, peerPID: connection.peerPID, peerAuditToken: connection.peerAuditToken,
                                          boundForAuthentication: connection.bound && !connection.forwarded,
                                          peerExecutable: connection.peerExecutable, forwarded: connection.forwarded)
                guard waitForConfirmation(request), isRunning else {
                    return Data([Message.failure])
                }
            }
            guard let key = try? privateKey(stored), key.publicBlob == blob,
                  let signature = try? key.sign(data, flags: flags)
            else { return Data([Message.failure]) }
            var answer = SSHWireWriter()
            answer.uint8(Message.signResponse)
            answer.string(signature)
            return answer.data
        case Message.extensionRequest:
            // session-bind@openssh.com (OpenSSH ≥ 8.9): ssh avisa a qué sesión liga la
            // conexión y si es un reenvío (`ssh -A`). Solo se registra; firmar sigue igual.
            guard (try? reader.text()) == "session-bind@openssh.com",
                  (try? reader.string()) != nil, (try? reader.string()) != nil, (try? reader.string()) != nil,
                  let forwarding = try? reader.uint8(), reader.isAtEnd
            else { return Data([Message.failure]) }
            // El ssh que se autentica él mismo manda un solo bind y como primer mensaje.
            // Cualquier otro (reenvío, bind tardío o repetido) deja la conexión sin confianza.
            if forwarding == 0, connection.messages == 1, !connection.bound {
                connection.bound = true
            } else {
                connection.forwarded = true
            }
            return Data([Message.success])
        default:
            return Data([Message.failure])
        }
    }

    /// Este hilo es propio (no del pool de Swift Concurrency): bloquearlo esperando la UI es
    /// seguro. Sin respuesta en 2 minutos se niega, para no dejar la conexión colgada.
    private func waitForConfirmation(_ request: SignRequest) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        let result = ConfirmationResult()
        let confirm = confirm
        Task {
            result.set(await confirm(request))
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 120) == .success else { return false }
        return result.value
    }

    private final class ConfirmationResult: @unchecked Sendable {
        private let lock = NSLock()
        private var approved = false
        var value: Bool { lock.withLock { approved } }
        func set(_ value: Bool) { lock.withLock { approved = value } }
    }

    // MARK: Lectura y escritura

    static func readMessage(_ fd: Int32) -> Data? {
        guard let header = readExactly(fd, 4) else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        // Largo 0 o enorme: se corta la conexión sin reservar memoria.
        guard length > 0, length <= maxMessage else { return nil }
        return readExactly(fd, length)
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let read = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { return nil }
            offset += read
        }
        return Data(buffer)
    }

    static func writeMessage(_ fd: Int32, _ payload: Data) -> Bool {
        var framed = SSHWireWriter()
        framed.string(payload)
        let data = framed.data
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, data.count - offset) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    /// `LOCAL_PEERTOKEN`: audit token del proceso al conectarse.
    static func peerAuditToken(_ fd: Int32) -> Data? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return withUnsafeBytes(of: token) { Data($0) }
    }

    /// Ruta del ejecutable de `pid` (`proc_pidpath`).
    public static func executablePath(_ pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// `LOCAL_PEERPID`: el pid del proceso conectado, para mostrarlo al confirmar.
    static func peerPID(_ fd: Int32) -> pid_t {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 ? pid : 0
    }
}
