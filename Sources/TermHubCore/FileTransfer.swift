import Foundation

/// Subidas y bajadas por el ControlMaster de un `RemoteFileSystem`, en streaming: sin
/// límite de tamaño, con progreso por bytes y sin dejar archivos a medias. Un archivo va
/// con `cat`; una carpeta, como un `tar` que se arma de un lado y se extrae del otro.
///
/// Todo se escribe primero en un temporal junto al destino y se mueve al final: si se
/// cancela o se corta la conexión, el destino queda como estaba.
public enum FileTransfer {
    /// Bytes transferidos hasta ahora (llamado desde un hilo de fondo).
    public typealias Progress = @Sendable (Int64) -> Void

    /// Sin bytes durante este tiempo, la transferencia se da por colgada.
    static let inactivityTimeout: TimeInterval = 60
    static let chunkSize = 256 * 1024

    // MARK: Bajar

    /// Baja `path` (archivo o carpeta) a `destination`. Con `replace`, reemplaza lo que
    /// haya; si no, lanza `alreadyExists`. El resultado queda en cuarentena, como una descarga.
    public static func download(from remote: RemoteFileSystem, path: String, isDirectory: Bool, to destination: URL,
                                replace: Bool, progress: @escaping Progress) async throws {
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".\(destination.lastPathComponent).termhub-part-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: staging) }
        if isDirectory {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            let name = FilePaths.components(path).last ?? ""
            let script = """
                [ -e \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notFound)
                [ -d \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notADirectory)
                cd -- \(RemoteFileSystem.quoted(FilePaths.parent(path))) && tar -cf - -- \(RemoteFileSystem.quoted(name))
                """
            // bsdtar rechaza por defecto rutas absolutas y `..` en el archivo: lo que mande
            // el servidor no sale del temporal.
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xf", "-", "--no-same-owner", "--no-same-permissions", "-C", staging.path]
            try await stream(remote, script: script, paths: [path], localProcess: tar, direction: .download,
                             progress: progress)
            let extracted = staging.appendingPathComponent(name)
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: staging.path), contents == [name],
                  (try? extracted.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw FileSystemError.failed("El servidor no mandó la carpeta esperada.")
            }
            try quarantineTree(extracted)
            try place(extracted, at: destination, replace: replace)
        } else {
            let script = """
                [ -e \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notFound)
                [ -d \(RemoteFileSystem.quoted(path)) ] && exit \(RemoteFileSystem.Exit.isDirectory)
                cat -- \(RemoteFileSystem.quoted(path))
                """
            guard FileManager.default.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let handle = FileHandle(forWritingAtPath: staging.path) else {
                throw FileSystemError.failed("No se pudo crear el archivo en \(parent.path).")
            }
            defer { try? handle.close() }
            try await stream(remote, script: script, paths: [path], sink: handle, direction: .download, progress: progress)
            try handle.synchronize()
            // El modo final lo pone la umask de este Mac, no el 600 del temporal.
            let mode = 0o666 & ~currentUmask()
            chmod(staging.path, mode_t(mode))
            try RemoteFileSystem.quarantine(staging)
            try place(staging, at: destination, replace: replace)
        }
    }

    // MARK: Subir

    /// Sube `source` (archivo o carpeta) a `path`. Con `replace`, reemplaza lo que haya en
    /// el servidor; si no, lanza `alreadyExists`.
    public static func upload(_ source: URL, to remote: RemoteFileSystem, path rawPath: String, replace: Bool,
                              progress: @escaping Progress) async throws {
        let path = FilePaths.normalized(rawPath)
        guard path != "/", !path.isEmpty, path.hasPrefix("/") else { throw FileSystemError.failed("Destino inválido: \(rawPath).") }
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let destination = RemoteFileSystem.quoted(path)
        let parent = RemoteFileSystem.quoted(FilePaths.parent(path))
        let exists = RemoteFileSystem.Exit.exists
        // Si no se reemplaza, algo que aparezca en el destino mientras tanto tampoco se pisa.
        let guardExisting = replace ? "" : "{ [ -e \(destination) ] || [ -L \(destination) ]; } && exit \(exists)"
        if isDirectory {
            try await uploadDirectory(source, to: remote, path: path, replace: replace, guardExisting: guardExisting,
                                      progress: progress)
        } else {
            let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
            // `wc -c`: si el flujo se corta, el temporal no llega al tamaño y se descarta.
            let script = """
                \(guardExisting)
                [ -d \(destination) ] && [ ! -L \(destination) ] && exit \(RemoteFileSystem.Exit.isDirectory)
                t=$(mktemp \(parent)/.termhub-up.XXXXXX) || exit 1
                trap 'rm -f -- "$t"' EXIT HUP INT TERM
                cat > "$t" || exit 1
                [ "$(wc -c < "$t" | tr -d ' ')" -eq \(size) ] || exit \(RemoteFileSystem.Exit.incomplete)
                m=$(umask); chmod "$(printf %o $(( 0666 & ~m )))" "$t"
                \(replace ? "[ -L \(destination) ] && rm -f -- \(destination)" : guardExisting)
                mv -f -- "$t" \(destination) || exit 1
                """
            guard let handle = FileHandle(forReadingAtPath: source.path) else { throw FileSystemError.notFound(source.path) }
            defer { try? handle.close() }
            try await stream(remote, script: script, paths: [path], source: handle, direction: .upload, progress: progress)
        }
    }

    /// En dos llamadas: la primera solo extrae en un temporal del servidor y devuelve su
    /// ruta; la segunda, solo si todo terminó bien de los dos lados, reemplaza el destino.
    /// Un tar cortado justo entre dos entradas parece completo: nunca debe llegar al destino.
    static func uploadDirectory(_ source: URL, to remote: RemoteFileSystem, path: String, replace: Bool,
                                guardExisting: String, progress: @escaping Progress) async throws {
        let destination = RemoteFileSystem.quoted(path)
        let name = RemoteFileSystem.quoted(source.lastPathComponent)
        // El temporal lo nombra el cliente: así se puede borrar ante cualquier fallo, aunque
        // el servidor no haya llegado a responder.
        let staging = FilePaths.join(FilePaths.parent(path), ".termhub-up-\(UUID().uuidString.lowercased())")
        let t = RemoteFileSystem.quoted(staging)
        let extract = """
            \(guardExisting)
            mkdir -m 700 -- \(t) || exit 1
            trap 'rm -rf -- \(t); exit 1' HUP INT TERM
            tar -xf - -C \(t) || { rm -rf -- \(t); exit \(RemoteFileSystem.Exit.incomplete); }
            [ -d \(t)/\(name) ] || { rm -rf -- \(t); exit \(RemoteFileSystem.Exit.incomplete); }
            """
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", "-", "-C", source.deletingLastPathComponent().path, "--", source.lastPathComponent]
        // Sin archivos `._*` de metadatos de macOS en el servidor.
        tar.environment = ["COPYFILE_DISABLE": "1"]
        do {
            try await stream(remote, script: extract, paths: [path, staging, source.lastPathComponent], localProcess: tar,
                             direction: .upload, progress: progress)
            try Task.checkCancellation()
            // Reemplazo sin perder el original si `mv` falla: el viejo se aparta y se
            // restaura, o se borra al final.
            let old = RemoteFileSystem.quoted(staging + ".old")
            let commit = """
                [ -d \(t)/\(name) ] || exit \(RemoteFileSystem.Exit.incomplete)
                \(replace ? "{ [ -e \(destination) ] || [ -L \(destination) ]; } && { mv -- \(destination) \(old) || exit 1; }"
                          : guardExisting)
                if mv -- \(t)/\(name) \(destination); then rm -rf -- \(old) \(t); else
                  { [ -e \(old) ] || [ -L \(old) ]; } && mv -- \(old) \(destination); rm -rf -- \(t); exit 1; fi
                """
            let arguments = try remote.sshArguments(commit, paths: [path, staging])
            let result = try await RemoteFileSystem.execute("/usr/bin/ssh", arguments: arguments, input: Data(), timeout: 120)
            guard result.status == 0 else {
                throw RemoteFileSystem.error(status: result.status,
                                             stderr: String(decoding: result.stderr, as: UTF8.self), path: path)
            }
        } catch {
            await removeRemote(staging, in: remote)
            throw error
        }
    }

    /// Borra un temporal remoto propio, sin esperar mucho ni fallar.
    static func removeRemote(_ staging: String, in remote: RemoteFileSystem) async {
        guard let arguments = try? remote.sshArguments("rm -rf -- \(RemoteFileSystem.quoted(staging))", paths: [staging])
        else { return }
        _ = try? await RemoteFileSystem.execute("/usr/bin/ssh", arguments: arguments, input: Data(), timeout: 30)
    }

    // MARK: Tamaños

    /// Bytes de una carpeta del servidor (`du -sk`, aproximado), para el progreso.
    public static func remoteSize(of path: String, in remote: RemoteFileSystem) async -> Int64? {
        let script = "du -sk -- \(RemoteFileSystem.quoted(path)) 2>/dev/null | cut -f1"
        guard let arguments = try? remote.sshArguments(script, paths: [path]),
              let result = try? await RemoteFileSystem.execute("/usr/bin/ssh", arguments: arguments, input: Data(), timeout: 30),
              result.status == 0, let marker = result.stdout.range(of: RemoteFileSystem.outputMarker),
              let kilobytes = Int64(String(decoding: result.stdout[marker.upperBound...], as: UTF8.self)
                  .trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return kilobytes * 1024
    }

    /// Bytes de un archivo o carpeta local (sin seguir enlaces).
    public static func localSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true {
            return Int64(values.fileSize ?? 0)
        }
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let item = enumerator?.nextObject() as? URL {
            if let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: Privado

    enum Direction { case upload, download }

    /// Corre `script` por ssh y mueve los bytes entre ssh y un archivo (`sink`/`source`) o
    /// un proceso local (`tar`). Cancelar la tarea o pasar `inactivityTimeout` sin bytes
    /// termina ambos procesos.
    /// En subidas devuelve lo que el script imprimió después del marcador.
    @discardableResult
    static func stream(_ remote: RemoteFileSystem, script: String, paths: [String], sink: FileHandle? = nil,
                       source: FileHandle? = nil, localProcess: Process? = nil, direction: Direction,
                       progress: @escaping Progress) async throws -> Data {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = try remote.sshArguments(script, paths: paths)
        let sshIn = Pipe(), sshOut = Pipe(), sshErr = Pipe()
        (ssh.standardInput, ssh.standardOutput, ssh.standardError) = (sshIn, sshOut, sshErr)
        let localPipe = Pipe()
        if let localProcess {
            switch direction {
            case .download: localProcess.standardInput = localPipe
            case .upload: localProcess.standardOutput = localPipe
            }
            localProcess.standardError = FileHandle.nullDevice
        }
        // Escribir en una tubería cuyo lector murió no debe matar la app con SIGPIPE.
        _ = fcntl(sshIn.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(localPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let watch = TransferWatch()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                // Hilos propios y no de GCD: las lecturas bloquean mientras dura la transferencia y
                // varias a la vez agotarían el pool compartido (y con él al resto de la app).
                Thread.detachNewThread {
                    do {
                        try ssh.run()
                        watch.track(ssh)
                        if let localProcess {
                            try localProcess.run()
                            watch.track(localProcess)
                        }
                    } catch {
                        watch.terminateAll()
                        if ssh.isRunning { ssh.waitUntilExit() }
                        continuation.resume(throwing: FileSystemError.failed(error.localizedDescription))
                        return
                    }
                    watch.startWatchdog(timeout: inactivityTimeout)
                    let errors = StreamBox()
                    let printed = StreamBox()
                    let group = DispatchGroup()
                    group.enter()
                    Thread.detachNewThread {
                        errors.data = sshErr.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    var failure: Error?
                    switch direction {
                    case .download:
                        failure = pumpDownload(from: sshOut.fileHandleForReading,
                                               to: sink ?? localPipe.fileHandleForWriting, watch: watch, progress: progress)
                        try? sshIn.fileHandleForWriting.close()
                        if localProcess != nil { try? localPipe.fileHandleForWriting.close() }
                    case .upload:
                        // stdout de ssh (marcador y poco más) se lee aparte para que no se llene.
                        group.enter()
                        Thread.detachNewThread {
                            printed.data = sshOut.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }
                        failure = pumpUpload(from: source ?? localPipe.fileHandleForReading,
                                             to: sshIn.fileHandleForWriting, watch: watch, progress: progress)
                        try? sshIn.fileHandleForWriting.close()
                        // ssh terminó antes (destino existente, sin espacio…): el tar local quedaría
                        // bloqueado escribiendo en una tubería que nadie lee.
                        if let localProcess, localProcess.isRunning {
                            localProcess.terminate()
                            try? localPipe.fileHandleForReading.close()
                        }
                    }
                    if failure != nil { watch.terminateAll() }
                    ssh.waitUntilExit()
                    localProcess?.waitUntilExit()
                    group.wait()
                    watch.stopWatchdog()

                    if watch.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if watch.timedOut {
                        continuation.resume(throwing: FileSystemError.failed("La transferencia se detuvo: el servidor dejó de responder."))
                    } else if let failure {
                        // Antes que el código de ssh: ssh salió por la señal que le mandamos.
                        continuation.resume(throwing: failure)
                    } else if ssh.terminationStatus != 0 {
                        let stderr = String(decoding: errors.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: RemoteFileSystem.error(status: ssh.terminationStatus, stderr: stderr,
                                                                            path: paths.first))
                    } else if let localProcess, localProcess.terminationStatus != 0 {
                        continuation.resume(throwing: FileSystemError.failed("tar terminó con código \(localProcess.terminationStatus)."))
                    } else {
                        let output = printed.data
                        let payload = output.range(of: RemoteFileSystem.outputMarker).map { output[$0.upperBound...] } ?? Data()
                        continuation.resume(returning: Data(payload))
                    }
                }
            }
        } onCancel: {
            watch.cancel()
        }
    }

    /// stdout de ssh → destino, saltando lo que el shell remoto imprima antes del marcador.
    static func pumpDownload(from input: FileHandle, to output: FileHandle, watch: TransferWatch,
                             progress: Progress) -> Error? {
        var pending = Data()
        var started = false
        var total: Int64 = 0
        while true {
            let chunk: Data
            do {
                guard let data = try input.read(upToCount: chunkSize), !data.isEmpty else { break }
                chunk = data
            } catch {
                return error
            }
            watch.touch()
            var payload = chunk
            if !started {
                pending.append(chunk)
                guard let marker = pending.range(of: RemoteFileSystem.outputMarker) else {
                    // El ruido previo no debería ser enorme; si lo es, no es una respuesta válida.
                    if pending.count > 1 << 20 { return FileSystemError.failed("El servidor no devolvió una respuesta válida.") }
                    continue
                }
                started = true
                payload = pending[marker.upperBound...]
                pending = Data()
            }
            guard !payload.isEmpty else { continue }
            do { try output.write(contentsOf: payload) } catch { return error }
            total += Int64(payload.count)
            progress(total)
        }
        return nil
    }

    /// Archivo o `tar` local → stdin de ssh.
    static func pumpUpload(from input: FileHandle, to output: FileHandle, watch: TransferWatch,
                           progress: Progress) -> Error? {
        var total: Int64 = 0
        while true {
            let chunk: Data
            do {
                guard let data = try input.read(upToCount: chunkSize), !data.isEmpty else { return nil }
                chunk = data
            } catch {
                return error
            }
            // EPIPE: ssh ya terminó; su código de salida explica por qué.
            do { try output.write(contentsOf: chunk) } catch { return nil }
            watch.touch()
            total += Int64(chunk.count)
            progress(total)
        }
    }

    /// Mueve `item` al destino. Con `replace` borra lo anterior; si no, falla si existe.
    static func place(_ item: URL, at destination: URL, replace: Bool) throws {
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            guard replace else { throw FileSystemError.alreadyExists(destination.path) }
            // Intercambio atómico y después se borra lo viejo: si algo falla, el original sigue.
            guard renamex_np(item.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw LocalFileSystem.posix(errno, path: destination.path)
            }
            try? FileManager.default.removeItem(at: item)
            return
        }
        guard renamex_np(item.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw LocalFileSystem.posix(errno, path: destination.path)
        }
    }

    static func quarantineTree(_ root: URL) throws {
        try RemoteFileSystem.quarantine(root)
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
        while let item = enumerator?.nextObject() as? URL {
            // Un enlace del servidor puede apuntar fuera: no se marca lo que apunta.
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
            try? RemoteFileSystem.quarantine(item)
        }
    }

    static func currentUmask() -> Int {
        let mask = umask(0o022)
        umask(mask)
        return Int(mask)
    }
}

/// Procesos de una transferencia, actividad para el timeout por inactividad y cancelación.
final class TransferWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var lastActivity = Date()
    private var cancelled = false
    private var timedOutFlag = false
    private var timer: DispatchSourceTimer?

    var isCancelled: Bool { lock.withLock { cancelled } }
    var timedOut: Bool { lock.withLock { timedOutFlag } }

    func track(_ process: Process) {
        let alreadyCancelled: Bool = lock.withLock {
            processes.append(process)
            return cancelled
        }
        if alreadyCancelled, process.isRunning { process.terminate() }
    }

    func touch() { lock.withLock { lastActivity = Date() } }

    func cancel() {
        lock.withLock { cancelled = true }
        terminateAll()
    }

    func terminateAll() {
        let running = lock.withLock { processes }
        for process in running where process.isRunning { process.terminate() }
    }

    func startWatchdog(timeout: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let stale = self.lock.withLock { Date().timeIntervalSince(self.lastActivity) > timeout }
            if stale {
                self.lock.withLock { self.timedOutFlag = true }
                self.terminateAll()
            }
        }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    func stopWatchdog() {
        lock.withLock { timer }?.cancel()
    }
}

private final class StreamBox: @unchecked Sendable {
    var data = Data()
}
