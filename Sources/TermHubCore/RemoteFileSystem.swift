import Foundation

/// Archivos del servidor de una sesión SSH, por `sftp` sobre el ControlMaster de la
/// sesión: reutiliza la conexión ya autenticada (Bitwarden agent, `~/.ssh/config`)
/// y funciona con cualquier OpenSSH, BusyBox incluido.
public struct RemoteFileSystem: FileSystem {
    public let alias: String
    public let controlPath: String
    /// Copias para "abrir con app por defecto" y archivos temporales.
    let cacheDirectory: URL

    public init(alias: String, controlPath: String, cacheDirectory: URL) {
        self.alias = alias
        self.controlPath = controlPath
        self.cacheDirectory = cacheDirectory
    }

    public var isRemote: Bool { true }

    public func home() async throws -> String {
        let output = try await run(["pwd"])
        let prefix = "Remote working directory: "
        guard let line = output.first(where: { $0.hasPrefix(prefix) }) else {
            throw FileSystemError.failed("sftp no devolvió el directorio inicial.")
        }
        return String(line.dropFirst(prefix.count))
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        let lines = try await run(["ls -la \(Self.quoted(path))"], path: path)
        // Un archivo (o un enlace a uno) sale como una sola línea con su propia ruta.
        if let entry = Self.statEntry(lines, path: path), entry.path == FilePaths.normalized(path) {
            throw FileSystemError.notADirectory(path)
        }
        // `ls -la` marca los enlaces pero no dice a qué apuntan: quedan como `other` y el
        // explorador los resuelve al abrirlos (si listar falla, es un archivo).
        return FileEntry.sorted(Self.parseListing(lines, directory: path))
    }

    public func read(_ path: String, limit: Int64) async throws -> Data {
        let entry = try await stat(path)
        if entry.kind == .directory { throw FileSystemError.failed("\(path) es una carpeta.") }
        if let size = entry.size, size > limit { throw FileSystemError.tooLarge(size) }
        return try await download(path)
    }

    public func write(_ data: Data, to path: String, replacing original: Data?) async throws {
        if let original {
            // Solo "ya no existe" cuenta como conflicto; una desconexión se reporta como tal.
            let current: Data
            do { current = try await download(path) } catch FileSystemError.notFound {
                throw FileSystemError.modifiedSinceOpened
            }
            guard current == original else { throw FileSystemError.modifiedSinceOpened }
        }
        let existing = try await entry(named: path)
        let local = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: local) }
        try data.write(to: local)
        if existing?.isSymlink == true {
            // Escribir encima sigue el enlace (no atómico); renombrar lo reemplazaría.
            _ = try await run(["put \(Self.quoted(local.path)) \(Self.quoted(path))"], path: path)
            return
        }
        // `put -p` sube el temporal ya con el modo del original: un 600 nunca queda legible.
        if let permissions = existing?.permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: local.path)
        }
        // Temporal único junto al original y `rename` (posix-rename): nadie ve el archivo a medias.
        let temporary = path + ".termhub-\(UUID().uuidString.prefix(8)).tmp"
        let put = (existing?.permissions != nil ? "put -p " : "put ") + "\(Self.quoted(local.path)) \(Self.quoted(temporary))"
        do {
            _ = try await run([put], path: path)
        } catch {
            throw error
        }
        do {
            _ = try await run(["rename \(Self.quoted(temporary)) \(Self.quoted(path))"], path: path)
        } catch {
            // El temporal es de esta llamada: se puede borrar sin riesgo.
            let cleaned = (try? await run(["rm \(Self.quoted(temporary))"])) != nil
            let detail = (error as? FileSystemError)?.message ?? error.localizedDescription
            throw FileSystemError.failed("No se pudo reemplazar el archivo (¿el servidor no soporta posix-rename?): \(detail)"
                + (cleaned ? "" : " Quedó el temporal \(temporary)."))
        }
    }

    public func localCopy(of path: String) async throws -> URL {
        let target = cacheDirectory.appendingPathComponent(alias)
            .appendingPathComponent(FilePaths.components(path).joined(separator: "/"))
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        _ = try await run(["get \(Self.quoted(path)) \(Self.quoted(target.path))"], path: path)
        return target
    }

    // MARK: - sftp

    private func download(_ path: String) async throws -> Data {
        let local = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: local) }
        _ = try await run(["get \(Self.quoted(path)) \(Self.quoted(local.path))"], path: path)
        return try Data(contentsOf: local)
    }

    /// Atributos de `path`, siguiendo enlaces como hace `ls` de sftp.
    private func stat(_ path: String) async throws -> FileEntry {
        let lines = try await run(["ls -la \(Self.quoted(path))"], path: path)
        guard let entry = Self.statEntry(lines, path: path) else { throw FileSystemError.notFound(path) }
        return entry
    }

    /// De `ls -la <path>`: un archivo sale como una línea con su ruta; una carpeta
    /// lista su contenido, con `<path>/.` como la propia carpeta.
    static func statEntry(_ lines: [String], path: String) -> FileEntry? {
        let entries = lines.filter { !$0.hasPrefix("sftp> ") }.compactMap { parseLongname($0) }
        let path = FilePaths.normalized(path)
        return entries.first { $0.path == path } ?? entries.first { $0.path == FilePaths.join(path, ".") }
    }

    /// La entrada tal como aparece en su carpeta: ahí `ls` sí marca los enlaces.
    private func entry(named path: String) async throws -> FileEntry? {
        let directory = FilePaths.parent(path)
        let lines = try await run(["ls -la \(Self.quoted(directory))"], path: directory)
        return Self.parseListing(lines, directory: directory).first { $0.path == FilePaths.normalized(path) }
    }

    /// Un salto de línea (o NUL, ESC…) en una ruta partiría el lote y podría colar otro
    /// comando de sftp, incluido `!cmd`, que corre en esta Mac. Los nombres vienen del
    /// servidor y del OSC 7 remoto, así que no son de fiar.
    static func isBatchSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private func temporaryFile() throws -> URL {
        let directory = cacheDirectory.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(UUID().uuidString)
    }

    /// Ejecuta un lote de sftp y devuelve stdout por líneas. Un comando con `-` delante
    /// puede fallar sin abortar el lote. Se corta a los 60 s.
    private func run(_ commands: [String], path: String? = nil) async throws -> [String] {
        guard FileManager.default.fileExists(atPath: controlPath) else { throw FileSystemError.unavailable }
        guard commands.allSatisfy(Self.isBatchSafe), Self.isBatchSafe(alias), Self.isBatchSafe(controlPath) else {
            throw FileSystemError.failed("La ruta tiene caracteres de control; TermHub no la abre por seguridad.")
        }
        let arguments = ["-q", "-b", "-", "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                         "-o", "BatchMode=yes", "--", alias]
        let batch = commands.joined(separator: "\n") + "\n"
        let result = try await Self.execute("/usr/bin/sftp", arguments: arguments, input: Data(batch.utf8))
        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if message.hasSuffix("not found") || message.contains("No such file or directory"), let path {
                throw FileSystemError.notFound(path)
            }
            throw FileSystemError.failed(message.isEmpty ? "sftp terminó con código \(result.status)." : message)
        }
        return lines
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
                    // Si sftp ya murió, escribir da EPIPE: se ignora y se reporta su salida.
                    try? stdin.fileHandleForWriting.write(contentsOf: input)
                    try? stdin.fileHandleForWriting.close()
                    // stderr en paralelo: si se llena su pipe mientras se lee stdout, sftp se bloquea.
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

    /// Argumento de sftp entre comillas dobles: dentro de ellas los comodines son
    /// literales; solo `"` y `\` necesitan escape.
    static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Entradas de `ls -la <directory>`: sin `.` ni `..`; las líneas que no se
    /// entienden se omiten en vez de romper la lista.
    static func parseListing(_ lines: [String], directory: String) -> [FileEntry] {
        let prefix = FilePaths.join(directory, "")
        return lines.compactMap { line -> FileEntry? in
            guard !line.hasPrefix("sftp> "), let entry = parseLongname(line) else { return nil }
            // sftp imprime la ruta completa; el nombre es lo que sigue al directorio.
            let name = entry.path.hasPrefix(prefix) ? String(entry.path.dropFirst(prefix.count)) : entry.name
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
            return FileEntry(name: name, path: FilePaths.join(directory, name), kind: entry.kind,
                             isSymlink: entry.isSymlink, size: entry.size, modified: entry.modified,
                             permissions: entry.permissions)
        }
    }

    /// Una línea estilo `ls -l` de sftp-server:
    /// `-rw-r--r--    ? root     root   5 Nov  3 13:49 /tmp/a b.txt`.
    /// `name` y `path` quedan con la ruta tal como la imprimió sftp.
    static func parseLongname(_ line: String, now: Date = Date()) -> FileEntry? {
        guard let (fields, name) = splitLongname(line), fields.count == 8 else { return nil }
        let mode = fields[0]
        guard mode.count >= 10, let type = mode.first, let size = Int64(fields[4]) else { return nil }
        let kind: FileEntry.Kind = switch type {
        case "d": .directory
        case "-": .file
        default: .other
        }
        return FileEntry(name: name, path: name, kind: kind, isSymlink: type == "l", size: size,
                         modified: parseDate(month: fields[5], day: fields[6], timeOrYear: fields[7], now: now),
                         permissions: parsePermissions(mode))
    }

    /// Los 8 campos fijos y el resto de la línea (el nombre, que puede tener espacios).
    static func splitLongname(_ line: String) -> (fields: [String], name: String)? {
        var fields: [String] = []
        var index = line.startIndex
        while fields.count < 8 {
            while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
            guard index < line.endIndex else { return nil }
            let start = index
            while index < line.endIndex, line[index] != " " { index = line.index(after: index) }
            fields.append(String(line[start..<index]))
        }
        // Un solo espacio separa la hora del nombre: el resto se conserva tal cual.
        guard index < line.endIndex else { return nil }
        let name = String(line[line.index(after: index)...])
        return name.isEmpty ? nil : (fields, name)
    }

    /// `rwxr-x---` (con s/S/t/T) → bits POSIX.
    static func parsePermissions(_ mode: String) -> Int? {
        let chars = Array(mode.dropFirst().prefix(9))
        guard chars.count == 9 else { return nil }
        var value = 0
        for (i, char) in chars.enumerated() {
            let bit = 1 << (8 - i)
            switch (i % 3, char) {
            case (_, "-"): break
            case (0, "r"), (1, "w"), (2, "x"): value |= bit
            case (2, "s"), (2, "t"): value |= bit | special(i)
            case (2, "S"), (2, "T"): value |= special(i)
            default: return nil
            }
        }
        return value
    }

    private static func special(_ index: Int) -> Int {
        switch index / 3 {
        case 0: 0o4000
        case 1: 0o2000
        default: 0o1000
        }
    }

    /// `Nov  3 13:49` (últimos 6 meses, sin año) o `Jan  1  2024`. Hora del servidor,
    /// solo para mostrar.
    static func parseDate(month: String, day: String, timeOrYear: String, now: Date) -> Date? {
        if timeOrYear.contains(":") {
            let formatter = withTimeFormatter
            let year = Calendar.current.component(.year, from: now)
            guard let date = formatter.date(from: "\(month) \(day) \(year) \(timeOrYear)") else { return nil }
            // Sin año, una fecha "en el futuro" es del año pasado.
            if date > now.addingTimeInterval(86_400) {
                return formatter.date(from: "\(month) \(day) \(year - 1) \(timeOrYear)")
            }
            return date
        }
        return yearFormatter.date(from: "\(month) \(day) \(timeOrYear)")
    }

    // DateFormatter es seguro entre hilos para `date(from:)` desde macOS 10.9; se crea
    // una sola vez porque un directorio grande parsea miles de líneas.
    nonisolated(unsafe) private static let withTimeFormatter = posixFormatter("MMM d yyyy HH:mm")
    nonisolated(unsafe) private static let yearFormatter = posixFormatter("MMM d yyyy")

    private static func posixFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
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
