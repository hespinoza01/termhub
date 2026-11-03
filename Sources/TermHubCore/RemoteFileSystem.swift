import Foundation

/// Archivos del servidor de una sesión SSH, por `ssh` sobre el ControlMaster de la
/// sesión: reutiliza la conexión ya autenticada (Bitwarden agent, `~/.ssh/config`).
///
/// Cada operación es un script POSIX corto (`/bin/sh -c`), un solo viaje de ida y
/// vuelta: `sftp` tarda varios segundos en arrancar y en listar carpetas grandes.
/// `stat -c` (GNU/BusyBox) con fallback a `stat -f` (BSD/macOS).
public struct RemoteFileSystem: FileSystem {
    public let alias: String
    public let controlPath: String
    /// Copias para "abrir con app por defecto".
    let cacheDirectory: URL

    public init(alias: String, controlPath: String, cacheDirectory: URL) {
        self.alias = alias
        self.controlPath = controlPath
        self.cacheDirectory = cacheDirectory
    }

    public var isRemote: Bool { true }

    /// Códigos de salida de los scripts.
    enum Exit {
        static let notFound: Int32 = 2
        static let notADirectory: Int32 = 3
        static let tooLarge: Int32 = 4
        static let isDirectory: Int32 = 5
    }

    public func home() async throws -> String {
        let result = try await run("printf %s \"$HOME\"")
        let home = String(decoding: result, as: UTF8.self)
        guard home.hasPrefix("/") else { throw FileSystemError.failed("El servidor no devolvió su directorio home.") }
        return home
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        let output = try await run(Self.listScript(path), path: path)
        return FileEntry.sorted(Self.parseListing(String(decoding: output, as: UTF8.self), directory: path))
    }

    public func read(_ path: String, limit: Int64) async throws -> Data {
        try await run(Self.readScript(path, limit: limit), path: path)
    }

    public func write(_ data: Data, to path: String, replacing original: Data?) async throws {
        if let original {
            // Solo "ya no existe" cuenta como conflicto; una desconexión se reporta como tal.
            let current: Data
            do { current = try await run(Self.readScript(path, limit: .max), path: path) } catch FileSystemError.notFound {
                throw FileSystemError.modifiedSinceOpened
            }
            guard current == original else { throw FileSystemError.modifiedSinceOpened }
        }
        _ = try await run(Self.writeScript(path), path: path, input: data)
    }

    public func localCopy(of path: String) async throws -> URL {
        let target = cacheDirectory.appendingPathComponent(alias)
            .appendingPathComponent(FilePaths.components(path).joined(separator: "/"))
        let data = try await run(Self.readScript(path, limit: .max), path: path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        return target
    }

    // MARK: - Scripts

    /// Formato de `stat` según la plataforma del servidor, en `$f`.
    private static let statFormat =
        "if stat -c %s . >/dev/null 2>&1; then f='-c %F|%s|%Y|%a|%n'; else f='-f %HT|%z|%m|%Lp|%N'; fi"

    /// Una línea `tipo|tamaño|mtime|permisos|nombre` por entrada; después de `--`, los
    /// enlaces que apuntan a una carpeta.
    static func listScript(_ path: String) -> String {
        let p = quoted(path)
        return """
            cd -- \(p) 2>/dev/null || { [ -e \(p) ] && exit \(Exit.notADirectory); exit \(Exit.notFound); }
            \(statFormat)
            stat $f -- * .[!.]* ..?* 2>/dev/null
            echo --
            for e in * .[!.]* ..?*; do [ -L "$e" ] && [ -d "$e" ] && printf '%s\\n' "$e"; done
            exit 0
            """
    }

    static func readScript(_ path: String, limit: Int64) -> String {
        let p = quoted(path)
        return """
            [ -e \(p) ] || exit \(Exit.notFound)
            [ -d \(p) ] && exit \(Exit.isDirectory)
            \(statFormat)
            s=$(stat -L $f -- \(p) | cut -d'|' -f2)
            [ "$s" -gt \(limit) ] 2>/dev/null && { printf %s "$s" >&2; exit \(Exit.tooLarge); }
            exec cat -- \(p)
            """
    }

    /// El contenido llega por stdin. Temporal privado (umask 077) junto al original, con
    /// su modo, y `mv`: nadie ve el archivo a medias ni un 600 queda legible. A través de
    /// un enlace se escribe encima (no atómico): renombrar reemplazaría el enlace.
    static func writeScript(_ path: String) -> String {
        let p = quoted(path)
        return """
            if [ -L \(p) ]; then exec cat > \(p); fi
            \(statFormat)
            m=$(stat $f -- \(p) 2>/dev/null | cut -d'|' -f4)
            t=\(p).termhub-$$.tmp
            umask 077
            cat > "$t" || { rm -f -- "$t"; exit 1; }
            [ -n "$m" ] && chmod "$m" "$t"
            mv -f -- "$t" \(p) || { rm -f -- "$t"; exit 1; }
            """
    }

    /// Un salto de línea (o NUL, ESC…) en una ruta no debe llegar a un comando: los
    /// nombres vienen del servidor y del OSC 7 remoto, así que no son de fiar.
    static func isCommandSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Un argumento para `sh` entre comillas simples.
    static func quoted(_ path: String) -> String {
        SSHHost.singleQuoted(path)
    }

    /// Ejecuta `script` con `/bin/sh` en el servidor (cualquiera sea el shell de login)
    /// y devuelve stdout. Se corta a los 60 s.
    private func run(_ script: String, path: String? = nil, input: Data = Data()) async throws -> Data {
        guard FileManager.default.fileExists(atPath: controlPath) else { throw FileSystemError.unavailable }
        // Los scripts son de varias líneas a propósito; lo que no puede traer controles es la ruta.
        guard path.map(Self.isCommandSafe) ?? true, Self.isCommandSafe(alias), Self.isCommandSafe(controlPath) else {
            throw FileSystemError.failed("La ruta tiene caracteres de control; TermHub no la abre por seguridad.")
        }
        let arguments = ["-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)", "-o", "BatchMode=yes",
                         "-T", "--", alias, "/bin/sh -c " + Self.quoted(script)]
        let result = try await Self.execute("/usr/bin/ssh", arguments: arguments, input: input)
        let stderr = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch result.status {
        case 0: return result.stdout
        case Exit.notFound: throw FileSystemError.notFound(path ?? "")
        case Exit.notADirectory: throw FileSystemError.notADirectory(path ?? "")
        case Exit.isDirectory: throw FileSystemError.failed("\(path ?? "") es una carpeta.")
        case Exit.tooLarge: throw FileSystemError.tooLarge(Int64(stderr) ?? 0)
        // 255: ssh no pudo usar el socket (la sesión se cerró).
        case 255: throw FileSystemError.unavailable
        default: throw FileSystemError.failed(stderr.isEmpty ? "El servidor respondió con código \(result.status)." : stderr)
        }
    }

    /// Corre en un hilo de GCD (las lecturas bloquean; el pool de Swift Concurrency no).
    /// Cancelar la tarea o pasar el timeout termina el proceso.
    static func execute(_ executable: String, arguments: [String], input: Data, timeout: TimeInterval = 60) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let timedOut = TimeoutFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    do { try process.run() } catch {
                        continuation.resume(throwing: FileSystemError.failed(error.localizedDescription))
                        return
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning { timedOut.set(); process.terminate() }
                    }
                    // Si ssh ya murió, escribir da EPIPE: se ignora y se reporta su salida.
                    try? stdin.fileHandleForWriting.write(contentsOf: input)
                    try? stdin.fileHandleForWriting.close()
                    // stderr en paralelo: si se llena su pipe mientras se lee stdout, ssh se bloquea.
                    let errorOutput = DataBox()
                    let group = DispatchGroup()
                    DispatchQueue.global().async(group: group) { errorOutput.data = stderr.fileHandleForReading.readDataToEndOfFile() }
                    let output = stdout.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    process.waitUntilExit()
                    if timedOut.isSet {
                        continuation.resume(throwing: FileSystemError.failed("El servidor no respondió a tiempo."))
                    } else {
                        continuation.resume(returning: (process.terminationStatus, output, errorOutput.data))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    // MARK: - Formato

    /// Salida de `listScript`: `tipo|tamaño|mtime|permisos|nombre`; tras `--`, los enlaces a
    /// carpetas. Las líneas que no se entienden se omiten en vez de romper la lista.
    static func parseListing(_ output: String, directory: String) -> [FileEntry] {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let separator = lines.firstIndex(of: "--") ?? lines.endIndex
        let directoryLinks = Set(lines[min(separator + 1, lines.endIndex)...])
        return lines[..<separator].compactMap { line -> FileEntry? in
            let fields = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, let size = Int64(fields[1]) else { return nil }
            let name = fields[4]
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
            let type = fields[0].lowercased()
            let isSymlink = type.contains("symbolic link")
            let kind: FileEntry.Kind = type.contains("directory") ? .directory
                : type.contains("regular") ? .file
                : isSymlink ? (directoryLinks.contains(name) ? .directory : .file)
                : .other
            return FileEntry(name: name, path: FilePaths.join(directory, name), kind: kind, isSymlink: isSymlink,
                             size: size, modified: TimeInterval(fields[2]).map(Date.init(timeIntervalSince1970:)),
                             permissions: Int(fields[3], radix: 8))
        }
    }
}

/// Marca de timeout compartida entre el temporizador y el hilo que espera a sftp.
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// stderr leído en otro hilo; `DispatchGroup.wait` ordena la escritura antes de la lectura.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
