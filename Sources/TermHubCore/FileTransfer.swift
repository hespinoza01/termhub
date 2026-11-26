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
            let script = sendDirectoryScript(path)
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
            let script = sendFileScript(path)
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
        let path = try validDestination(rawPath)
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        if isDirectory {
            try await uploadDirectory(named: source.lastPathComponent, to: remote, path: path, replace: replace) { extract, paths in
                let tar = Process()
                tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                tar.arguments = ["-cf", "-", "-C", source.deletingLastPathComponent().path, "--", source.lastPathComponent]
                // Sin archivos `._*` de metadatos de macOS en el servidor.
                tar.environment = ["COPYFILE_DISABLE": "1"]
                try await stream(remote, script: extract, paths: paths, localProcess: tar, direction: .upload,
                                 progress: progress)
            }
        } else {
            let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
            guard let handle = FileHandle(forReadingAtPath: source.path) else { throw FileSystemError.notFound(source.path) }
            defer { try? handle.close() }
            try await stream(remote, script: receiveFileScript(path, size: Int64(size), replace: replace), paths: [path],
                             source: handle, direction: .upload, progress: progress)
        }
    }

    // MARK: Entre servidores

    /// Copia `path` de `source` a `destinationPath` de `destination`, pasando por este Mac en
    /// streaming (sin disco local): lo que manda un ssh entra por el stdin del otro. Mismas
    /// garantías que una subida: temporal junto al destino, `wc -c` en archivos y, en
    /// carpetas, el reemplazo solo si las dos mitades terminaron bien.
    /// `size`: bytes del archivo de origen (en carpetas no se usa).
    public static func relay(from source: RemoteFileSystem, path: String, isDirectory: Bool, size: Int64?,
                             to destination: RemoteFileSystem, path rawDestination: String, replace: Bool,
                             progress: @escaping Progress) async throws {
        let target = try validDestination(rawDestination)
        if isDirectory {
            let name = FilePaths.components(path).last ?? ""
            try await uploadDirectory(named: name, to: destination, path: target, replace: replace) { extract, paths in
                try await pipe(from: source, script: sendDirectoryScript(path), paths: [path],
                               to: destination, script: extract, paths: paths, progress: progress)
            }
        } else {
            guard let size else { throw FileSystemError.failed("No se conoce el tamaño de \(path).") }
            try await relayFile(from: source, path: path, size: size, to: destination, path: target, replace: replace,
                                progress: progress)
        }
    }

    /// Archivo entre servidores, en dos llamadas como las carpetas: primero se recibe en un
    /// temporal nombrado por el cliente; el `mv` al destino corre solo si las dos mitades
    /// terminaron bien. Así un origen que falla (o un archivo de 0 bytes cuyo origen no se
    /// pudo leer) nunca reemplaza el destino.
    static func relayFile(from source: RemoteFileSystem, path: String, size: Int64, to destination: RemoteFileSystem,
                          path target: String, replace: Bool, progress: @escaping Progress) async throws {
        let quotedTarget = RemoteFileSystem.quoted(target)
        let staging = FilePaths.join(FilePaths.parent(target), ".termhub-up-\(UUID().uuidString.lowercased())")
        let t = RemoteFileSystem.quoted(staging)
        let guardExisting = guardExisting(target, replace: replace)
        let receive = """
            \(guardExisting)
            [ -d \(quotedTarget) ] && [ ! -L \(quotedTarget) ] && exit \(RemoteFileSystem.Exit.isDirectory)
            ( umask 077; cat > \(t) ) || { rm -f -- \(t); exit 1; }
            [ "$(wc -c < \(t) | tr -d ' ')" -eq \(size) ] || { rm -f -- \(t); exit \(RemoteFileSystem.Exit.incomplete); }
            """
        do {
            try await pipe(from: source, script: sendFileScript(path), paths: [path],
                           to: destination, script: receive, paths: [target, staging], progress: progress)
            try Task.checkCancellation()
            let commit = """
                [ -f \(t) ] || exit \(RemoteFileSystem.Exit.incomplete)
                \(replace ? "[ -L \(quotedTarget) ] && rm -f -- \(quotedTarget)" : guardExisting)
                m=$(umask); chmod "$(printf %o $(( 0666 & ~m )))" \(t)
                mv -f -- \(t) \(quotedTarget) || exit 1
                """
            let arguments = try destination.sshArguments(commit, paths: [target, staging])
            let result = try await RemoteFileSystem.execute("/usr/bin/ssh", arguments: arguments, input: Data(), timeout: 120)
            guard result.status == 0 else {
                throw RemoteFileSystem.error(status: result.status,
                                             stderr: String(decoding: result.stderr, as: UTF8.self), path: target)
            }
        } catch {
            await removeRemote(staging, in: destination)
            throw error
        }
    }

    /// Corre los dos ssh a la vez, unidos por una tubería. Si uno falla o se cancela, el otro
    /// también se corta; el error que se informa es el primero que ocurrió (la causa).
    static func pipe(from source: RemoteFileSystem, script sourceScript: String, paths sourcePaths: [String],
                     to destination: RemoteFileSystem, script destinationScript: String, paths destinationPaths: [String],
                     progress: @escaping Progress) async throws {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let first = FirstError()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await stream(source, script: sourceScript, paths: sourcePaths, sink: pipe.fileHandleForWriting,
                                     direction: .download, progress: { _ in })
                } catch {
                    // Sin cerrar la escritura: un EOF "limpio" haría creer al destino que
                    // llegó todo. Se cierra después de cancelar al destino (abajo).
                    first.record(error)
                    throw error
                }
                // Fin del origen: el destino ve EOF y termina.
                try? pipe.fileHandleForWriting.close()
            }
            group.addTask {
                do {
                    try await stream(destination, script: destinationScript, paths: destinationPaths,
                                     source: pipe.fileHandleForReading, direction: .upload, progress: progress)
                } catch {
                    first.record(error)
                    // El origen deja de poder escribir (EPIPE) y termina.
                    try? pipe.fileHandleForReading.close()
                    throw error
                }
                // El destino terminó bien (p. ej. `tar -x` paró en la marca de fin): lo que el
                // origen aún mande (relleno del tar) se descarta para que no falle escribiendo.
                await drain(pipe.fileHandleForReading)
                try? pipe.fileHandleForReading.close()
            }
            do {
                // `next()` y no `waitForAll()`: este último espera a que terminen todas antes de
                // relanzar, y el destino seguiría esperando datos de un origen que ya falló.
                while try await group.next() != nil {}
            } catch {
                group.cancelAll()
                // El destino ya está cancelado: ahora sí se libera su lectura.
                try? pipe.fileHandleForWriting.close()
                while (try? await group.next()) != nil {}
                throw first.error ?? error
            }
        }
    }

    /// Lee hasta EOF y descarta, en un hilo propio (la lectura bloquea).
    static func drain(_ handle: FileHandle) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                while let data = try? handle.read(upToCount: chunkSize), !data.isEmpty {}
                continuation.resume()
            }
        }
    }

    // MARK: Scripts

    static func validDestination(_ rawPath: String) throws -> String {
        let path = FilePaths.normalized(rawPath)
        guard path != "/", !path.isEmpty, path.hasPrefix("/") else { throw FileSystemError.failed("Destino inválido: \(rawPath).") }
        return path
    }

    /// Manda un archivo por stdout.
    static func sendFileScript(_ path: String) -> String {
        """
        [ -e \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notFound)
        [ -d \(RemoteFileSystem.quoted(path)) ] && exit \(RemoteFileSystem.Exit.isDirectory)
        cat -- \(RemoteFileSystem.quoted(path))
        """
    }

    /// Manda una carpeta como tar por stdout (con su nombre como única entrada de primer nivel).
    static func sendDirectoryScript(_ path: String) -> String {
        let name = FilePaths.components(path).last ?? ""
        return """
            [ -e \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notFound)
            [ -d \(RemoteFileSystem.quoted(path)) ] || exit \(RemoteFileSystem.Exit.notADirectory)
            cd -- \(RemoteFileSystem.quoted(FilePaths.parent(path))) && tar -cf - -- \(RemoteFileSystem.quoted(name))
            """
    }

    /// Si no se reemplaza, algo que aparezca en el destino mientras tanto tampoco se pisa.
    static func guardExisting(_ path: String, replace: Bool) -> String {
        let destination = RemoteFileSystem.quoted(path)
        return replace ? "" : "{ [ -e \(destination) ] || [ -L \(destination) ]; } && exit \(RemoteFileSystem.Exit.exists)"
    }

    /// Recibe un archivo por stdin en un temporal junto a `path` y lo mueve al final.
    /// `wc -c`: si el flujo se corta, el temporal no llega al tamaño y se descarta.
    static func receiveFileScript(_ path: String, size: Int64, replace: Bool) -> String {
        let destination = RemoteFileSystem.quoted(path)
        let parent = RemoteFileSystem.quoted(FilePaths.parent(path))
        let guardExisting = guardExisting(path, replace: replace)
        return """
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
    }

    /// En dos llamadas: la primera (`send`) solo extrae en un temporal del servidor (sin
    /// dueños del tar, `-o`, ni bits setuid/setgid: el tar puede venir de otro servidor); la
    /// segunda, solo si `send` terminó bien, reemplaza el destino. Un tar cortado justo entre
    /// dos entradas parece completo: nunca debe llegar al destino.
    /// `send(extract, paths)` corre el script `extract` alimentándolo con el tar de `name`.
    static func uploadDirectory(named name: String, to remote: RemoteFileSystem, path: String, replace: Bool,
                                send: (_ extract: String, _ paths: [String]) async throws -> Void) async throws {
        let destination = RemoteFileSystem.quoted(path)
        let quotedName = RemoteFileSystem.quoted(name)
        let guardExisting = guardExisting(path, replace: replace)
        // El temporal lo nombra el cliente: así se puede borrar ante cualquier fallo, aunque
        // el servidor no haya llegado a responder.
        let staging = FilePaths.join(FilePaths.parent(path), ".termhub-up-\(UUID().uuidString.lowercased())")
        let t = RemoteFileSystem.quoted(staging)
        let extract = """
            \(guardExisting)
            mkdir -m 700 -- \(t) || exit 1
            trap 'rm -rf -- \(t); exit 1' HUP INT TERM
            tar -xof - -C \(t) || { rm -rf -- \(t); exit \(RemoteFileSystem.Exit.incomplete); }
            chmod -R ug-s \(t) 2>/dev/null
            [ -d \(t)/\(quotedName) ] || { rm -rf -- \(t); exit \(RemoteFileSystem.Exit.incomplete); }
            """
        do {
            try await send(extract, [path, staging, name])
            try Task.checkCancellation()
            // Reemplazo sin perder el original si `mv` falla: el viejo se aparta y se
            // restaura, o se borra al final.
            let old = RemoteFileSystem.quoted(staging + ".old")
            let commit = """
                [ -d \(t)/\(quotedName) ] || exit \(RemoteFileSystem.Exit.incomplete)
                \(replace ? "{ [ -e \(destination) ] || [ -L \(destination) ]; } && { mv -- \(destination) \(old) || exit 1; }"
                          : guardExisting)
                if mv -- \(t)/\(quotedName) \(destination); then rm -rf -- \(old) \(t); else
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

/// El primer error de varias tareas concurrentes (la causa; los demás son consecuencia).
final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Error?

    func record(_ error: Error) { lock.withLock { if value == nil { value = error } } }
    var error: Error? { lock.withLock { value } }
}
