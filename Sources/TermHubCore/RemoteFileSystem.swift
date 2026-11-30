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
    /// Códigos propios, lejos de los que usan `sh` y las utilidades (1, 2, 126, 127…).
    enum Exit {
        static let notFound: Int32 = 102
        static let notADirectory: Int32 = 103
        static let tooLarge: Int32 = 104
        static let isDirectory: Int32 = 105
        static let incomplete: Int32 = 106
        static let exists: Int32 = 107
        static let notEmpty: Int32 = 108
    }

    /// Lo que el rc del shell remoto imprima (motd, `echo` en `.bashrc`) va antes de esta
    /// marca y se descarta: no debe terminar dentro del archivo abierto.
    static let outputMarker = Data("\u{1E}TERMHUB\u{1E}".utf8)

    /// Tope de `localCopy`: una copia para abrir con otra app, no un volcado de GB a memoria.
    static let copyLimit: Int64 = 1 << 30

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
        let data = try await run(Self.readScript(path, limit: limit), path: path)
        // `head -c limit+1`: si llegó más que el límite, el archivo creció mientras se leía.
        if data.count > limit { throw FileSystemError.tooLarge(Int64(data.count)) }
        return data
    }

    public func write(_ data: Data, to path: String, replacing original: Data?) async throws {
        if let original {
            // Solo "ya no existe" cuenta como conflicto; una desconexión se reporta como tal.
            let current: Data
            do {
                current = try await read(path, limit: Int64(original.count))
            } catch FileSystemError.notFound, FileSystemError.tooLarge {
                // Ya no existe o creció: no es lo que se abrió.
                throw FileSystemError.modifiedSinceOpened
            }
            guard current == original else { throw FileSystemError.modifiedSinceOpened }
        }
        _ = try await run(Self.writeScript(path, size: data.count), path: path, input: data)
    }

    public func localCopy(of path: String) async throws -> URL {
        let target = cacheDirectory.appendingPathComponent(alias)
            .appendingPathComponent(FilePaths.components(path).joined(separator: "/"))
        let data = try await read(path, limit: Self.copyLimit)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        try Self.quarantine(target)
        return target
    }

    public func exists(_ path: String) async throws -> Bool {
        do {
            _ = try await run(Self.existsScript(path), path: path)
            return true
        } catch FileSystemError.notFound {
            return false
        }
    }

    public func makeDirectory(_ path: String) async throws {
        _ = try await run(Self.makeDirectoryScript(path), path: path)
    }

    public func rename(_ path: String, to destination: String) async throws {
        guard Self.isCommandSafe(destination) else {
            throw FileSystemError.failed("La ruta tiene caracteres de control; TermHub no la usa por seguridad.")
        }
        do {
            _ = try await run(Self.renameScript(path, to: destination), path: path)
        } catch FileSystemError.alreadyExists {
            throw FileSystemError.alreadyExists(destination)
        }
    }

    public func delete(_ path: String, recursive: Bool) async throws {
        guard !Self.isProtectedFromDeletion(path) else { throw FileSystemError.failed("TermHub no borra /.") }
        _ = try await run(Self.deleteScript(path, recursive: recursive), path: path)
    }

    public func createFile(_ path: String) async throws {
        _ = try await run(Self.createFileScript(path), path: path)
    }

    /// Hasta 10 minutos: copiar una carpeta grande en el servidor puede tardar.
    public func copy(_ path: String, to destination: String) async throws {
        try Self.checkCopy(path, to: destination)
        do {
            _ = try await run(Self.copyScript(path, to: destination), path: path, otherPaths: [destination],
                              timeout: 600)
        } catch FileSystemError.alreadyExists {
            throw FileSystemError.alreadyExists(destination)
        }
    }

    public func search(in directory: String, matching query: String, includeHidden: Bool,
                       limit: Int) async throws -> FileSearchResult {
        let output = try await run(Self.searchScript(directory, matching: query, includeHidden: includeHidden,
                                                     limit: limit),
                                   path: directory, otherPaths: [query])
        let entries = Self.parseSearch(String(decoding: output, as: UTF8.self), directory: directory)
        return FileSearchResult(entries: Array(entries.prefix(limit)), truncated: entries.count > limit)
    }

    /// Marca la copia como descargada (`com.apple.quarantine`): Gatekeeper y las apps
    /// tratan lo que mandó el servidor como cualquier archivo bajado de internet.
    static func quarantine(_ url: URL) throws {
        #if os(macOS)
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            "LSQuarantineAgentName": "TermHub",
            "LSQuarantineType": "LSQuarantineTypeOtherDownload",
        ]
        try url.setResourceValues(values)
        #endif
    }

    // MARK: - Scripts

    /// Formato de `stat` según la plataforma del servidor, en `$f`.
    private static let statFormat =
        "if stat -c %s . >/dev/null 2>&1; then f='-c %F|%s|%Y|%a|%n'; else f='-f %HT|%z|%m|%Lp|%N'; fi"

    /// Una línea `tipo|tamaño|mtime|permisos|nombre` por entrada; después de `--`, los
    /// enlaces que apuntan a una carpeta. `find … -exec … {} +` no choca con ARG_MAX en
    /// carpetas enormes como lo haría un glob.
    static func listScript(_ path: String) -> String {
        let p = quoted(path)
        return """
            [ -e \(p) ] || exit \(Exit.notFound)
            [ -d \(p) ] || exit \(Exit.notADirectory)
            cd -- \(p) || exit 1
            \(statFormat)
            find . -mindepth 1 -maxdepth 1 -exec stat $f {} +
            echo --
            find . -mindepth 1 -maxdepth 1 -type l -exec test -d {} \\; -print
            """
    }

    /// `head -c` corta aunque el archivo crezca entre `stat` y la lectura, o sea un FIFO.
    static func readScript(_ path: String, limit: Int64) -> String {
        let p = quoted(path)
        return """
            [ -e \(p) ] || exit \(Exit.notFound)
            [ -d \(p) ] && exit \(Exit.isDirectory)
            \(statFormat)
            s=$(stat -L $f -- \(p) | cut -d'|' -f2)
            [ "$s" -gt \(limit) ] 2>/dev/null && { printf %s "$s" >&2; exit \(Exit.tooLarge); }
            head -c \(limit + 1) -- \(p)
            """
    }

    /// El contenido llega por stdin. Temporal privado (`mktemp`, 600) junto al original y,
    /// solo si llegó completo (`size` bytes), su modo y `mv`: nadie ve el archivo a medias,
    /// un 600 no queda legible y una conexión cortada no trunca el original.
    ///
    /// Se escribe encima (no atómico, pero conserva inodo, dueño y ACL) si es un enlace,
    /// si el archivo es de otro usuario o si la carpeta no admite crear el temporal.
    static func writeScript(_ path: String, size: Int) -> String {
        let p = quoted(path)
        return """
            check() { [ "$(wc -c < "$1" | tr -d ' ')" -eq \(size) ] || { rm -f -- "$1"; exit \(Exit.incomplete); }; }
            inplace() {
              t=$(mktemp "${TMPDIR:-/tmp}/termhub.XXXXXX") || exit 1
              cat > "$t" || { rm -f -- "$t"; exit 1; }
              check "$t"
              cat -- "$t" > \(p) || { rm -f -- "$t"; exit 1; }
              rm -f -- "$t"
              exit 0
            }
            if [ -L \(p) ] || { [ -e \(p) ] && [ ! -O \(p) ]; }; then inplace; fi
            t=$(mktemp \(p).termhub.XXXXXX 2>/dev/null) || inplace
            \(statFormat)
            m=$(stat $f -- \(p) 2>/dev/null | cut -d'|' -f4)
            cat > "$t" || { rm -f -- "$t"; exit 1; }
            check "$t"
            [ -n "$m" ] && chmod "$m" "$t"
            mv -f -- "$t" \(p) || { rm -f -- "$t"; exit 1; }
            """
    }

    /// `-L` además de `-e`: un enlace roto también "existe" (no se puede crear encima).
    static func existsScript(_ path: String) -> String {
        let p = quoted(path)
        return "[ -e \(p) ] || [ -L \(p) ] || exit \(Exit.notFound)"
    }

    static func makeDirectoryScript(_ path: String) -> String {
        let p = quoted(path)
        return """
            { [ -e \(p) ] || [ -L \(p) ]; } && exit \(Exit.exists)
            mkdir -- \(p)
            """
    }

    /// Sin pisar: si el destino aparece, falla en vez de reemplazarlo.
    static func renameScript(_ path: String, to destination: String) -> String {
        let (p, d) = (quoted(path), quoted(destination))
        return """
            [ -e \(p) ] || [ -L \(p) ] || exit \(Exit.notFound)
            { [ -e \(d) ] || [ -L \(d) ]; } && exit \(Exit.exists)
            mv -- \(p) \(d)
            """
    }

    /// Un enlace se borra a sí mismo, nunca lo que apunta. Una carpeta sin `recursive`
    /// solo si está vacía.
    static func deleteScript(_ path: String, recursive: Bool) -> String {
        let p = quoted(path)
        let directory = recursive ? "rm -rf -- \(p)"
            : "{ [ -z \"$(ls -A -- \(p) 2>/dev/null)\" ] || exit \(Exit.notEmpty); }; rmdir -- \(p)"
        return """
            [ -e \(p) ] || [ -L \(p) ] || exit \(Exit.notFound)
            if [ -d \(p) ] && [ ! -L \(p) ]; then \(directory); else rm -f -- \(p); fi
            """
    }

    /// `set -C` (noclobber): la redirección falla si el archivo apareció entre el chequeo y la creación.
    static func createFileScript(_ path: String) -> String {
        let p = quoted(path)
        return """
            { [ -e \(p) ] || [ -L \(p) ]; } && exit \(Exit.exists)
            ( set -C; : > \(p) ) || { { [ -e \(p) ] || [ -L \(p) ]; } && exit \(Exit.exists); exit 1; }
            """
    }

    /// `cp -RP`: recursivo sin seguir enlaces (GNU y BSD); `-p` conserva modo y fechas. A un
    /// temporal junto al destino (que se borra al salir por cualquier motivo) y al final se
    /// publica sin pisar: un archivo con `ln` (falla si el destino existe); una carpeta con
    /// `mv`, y si el destino apareció como carpeta entre medio (mv la metería adentro), se
    /// deshace y se reporta que existe.
    static func copyScript(_ path: String, to destination: String) -> String {
        let (p, d) = (quoted(path), quoted(destination))
        let temporary = quoted(FilePaths.join(FilePaths.parent(destination), temporaryName(for: destination)))
        return """
            [ -e \(p) ] || [ -L \(p) ] || exit \(Exit.notFound)
            { [ -e \(d) ] || [ -L \(d) ]; } && exit \(Exit.exists)
            t=\(temporary).$$
            cleanup() { [ -e "$t" ] || [ -L "$t" ] || return 0; chmod -R u+w -- "$t" 2>/dev/null; rm -rf -- "$t"; }
            trap cleanup EXIT
            trap 'exit 1' HUP INT TERM
            cp -RPp -- \(p) "$t" || exit 1
            { [ -e \(d) ] || [ -L \(d) ]; } && exit \(Exit.exists)
            if [ -d "$t" ] && [ ! -L "$t" ]; then
              mv -- "$t" \(d) || exit 1
              n=${t##*/}
              if [ -e \(d)/"$n" ] || [ -L \(d)/"$n" ]; then mv -- \(d)/"$n" "$t"; exit \(Exit.exists); fi
            elif ln -- "$t" \(d) 2>/dev/null; then
              rm -f -- "$t"
            else
              { [ -e \(d) ] || [ -L \(d) ]; } && exit \(Exit.exists)
              # Sin enlaces duros (enlace simbólico, FAT, algunos FUSE): mv tras el chequeo.
              mv -- "$t" \(d) || exit 1
            fi
            """
    }

    /// Nombre del temporal de una copia: oculto y acotado (NAME_MAX = 255 con el sufijo).
    static func temporaryName(for destination: String) -> String {
        ".\((FilePaths.components(destination).last ?? "copia").prefix(100)).termhub-copy"
    }

    /// `find -iname` con la consulta como texto literal (comodines escapados). `find` corta
    /// con SIGPIPE cuando `head` ya tiene `limit + 1` líneas; el tipo de cada resultado se
    /// mira después, solo para esas (sin `-printf`, que BSD no tiene). Salida: `d/`, `f/` o
    /// `l/` + la ruta relativa (`./…`).
    static func searchScript(_ directory: String, matching query: String, includeHidden: Bool,
                             limit: Int) -> String {
        let p = quoted(directory)
        var literal = ""
        for character in query.trimmingCharacters(in: .whitespaces) {
            if "\\*?[".contains(character) { literal.append("\\") }
            literal.append(character)
        }
        let pattern = quoted("*" + literal + "*")
        let skipped = searchSkipped.sorted().map { "-name \(quoted($0))" }.joined(separator: " -o ")
        let hidden = includeHidden ? "" : " -o -name '.*'"
        return """
            [ -e \(p) ] || exit \(Exit.notFound)
            [ -d \(p) ] || exit \(Exit.notADirectory)
            cd -- \(p) || exit 1
            find . -mindepth 1 \\( \(skipped)\(hidden) \\) -prune -o -iname \(pattern) -print 2>/dev/null \\
              | head -n \(limit + 1) \\
              | while IFS= read -r f; do
                  if [ -L "$f" ]; then t=l; elif [ -d "$f" ]; then t=d; else t=f; fi
                  printf '%s/%s\\n' "$t" "$f"
                done
            """
    }

    static func parseSearch(_ output: String, directory: String) -> [FileEntry] {
        output.split(separator: "\n").compactMap { line -> FileEntry? in
            guard line.count > 4, line.dropFirst().hasPrefix("/./") else { return nil }
            let relative = String(line.dropFirst(4))
            // Un nombre con salto de línea en el servidor podría fabricar una línea: nunca
            // se acepta una ruta que salga de la carpeta.
            guard !relative.split(separator: "/").contains("..") else { return nil }
            let name = FilePaths.components(relative).last ?? relative
            let kind: FileEntry.Kind = switch line.first {
            case "d": .directory
            case "f": .file
            default: .other
            }
            return FileEntry(name: name, path: FilePaths.join(directory, relative), kind: kind,
                             isSymlink: line.first == "l")
        }
    }

    /// Un salto de línea (o NUL, ESC…) en una ruta no debe llegar a un comando: los
    /// nombres vienen del servidor y del OSC 7 remoto, así que no son de fiar.
    static func isCommandSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Lo que recibe el shell de login remoto. El script viaja en base64: el comando
    /// (sh, zsh, fish, csh…) solo lleva letras, dígitos y `+/=` entre comillas simples, sin
    /// `\` ni comillas que un shell distinto de POSIX interprete a su manera.
    static func remoteCommand(_ script: String) -> String {
        let encoded = Data(("printf '\\036TERMHUB\\036'; " + script).utf8).base64EncodedString()
        return "/bin/sh -c 'eval \"$(printf %s \(encoded) | base64 -d)\"'"
    }

    /// Un argumento para `sh` entre comillas simples.
    static func quoted(_ path: String) -> String {
        SSHHost.singleQuoted(path)
    }

    /// Ejecuta `script` con `/bin/sh` en el servidor (cualquiera sea el shell de login)
    /// y devuelve stdout. Se corta a los 60 s.
    /// `path` va en los mensajes de error; `otherPaths` (y `path`) deben ser seguras para el comando.
    private func run(_ script: String, path: String? = nil, otherPaths: [String] = [], input: Data = Data(),
                     timeout: TimeInterval = 60) async throws -> Data {
        let arguments = try sshArguments(script, paths: (path.map { [$0] } ?? []) + otherPaths)
        let result = try await Self.execute("/usr/bin/ssh", arguments: arguments, input: input, timeout: timeout)
        let stderr = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else { throw Self.error(status: result.status, stderr: stderr, path: path) }
        guard let marker = result.stdout.range(of: Self.outputMarker) else {
            throw FileSystemError.failed("El servidor no devolvió una respuesta válida.")
        }
        return result.stdout[marker.upperBound...]
    }

    /// argv de `ssh` para correr `script` por el ControlMaster. Falla si no hay conexión o
    /// si alguna ruta trae caracteres de control.
    func sshArguments(_ script: String, paths: [String]) throws -> [String] {
        guard FileManager.default.fileExists(atPath: controlPath) else { throw FileSystemError.unavailable }
        // Los scripts son de varias líneas a propósito; lo que no puede traer controles es la ruta.
        guard paths.allSatisfy(Self.isCommandSafe), Self.isCommandSafe(alias), Self.isCommandSafe(controlPath) else {
            throw FileSystemError.failed("La ruta tiene caracteres de control; TermHub no la abre por seguridad.")
        }
        return ["-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)", "-o", "BatchMode=yes",
                "-T", "--", alias, Self.remoteCommand(script)]
    }

    /// Error de un script según su código de salida.
    static func error(status: Int32, stderr: String, path: String?) -> FileSystemError {
        switch status {
        case Exit.notFound: return .notFound(path ?? "")
        case Exit.notADirectory: return .notADirectory(path ?? "")
        case Exit.isDirectory: return .failed("\(path ?? "") es una carpeta.")
        case Exit.tooLarge: return .tooLarge(Int64(stderr) ?? 0)
        case Exit.incomplete: return .failed("El archivo no llegó completo al servidor; el original quedó intacto.")
        case Exit.exists: return .alreadyExists(path ?? "")
        case Exit.notEmpty: return .failed("\(path ?? "") no está vacía.")
        // 255: ssh no pudo usar el socket (la sesión se cerró).
        case 255: return .unavailable
        default: return .failed(stderr.isEmpty ? "El servidor respondió con código \(status)." : stderr)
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
        // `find .` imprime `./nombre`.
        func bare(_ name: String) -> String { name.hasPrefix("./") ? String(name.dropFirst(2)) : name }
        let directoryLinks = Set(lines[min(separator + 1, lines.endIndex)...].map(bare))
        return lines[..<separator].compactMap { line -> FileEntry? in
            let fields = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, let size = Int64(fields[1]) else { return nil }
            let name = bare(fields[4])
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
