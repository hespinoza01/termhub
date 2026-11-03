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
        if let entry = Self.statEntry(lines, path: path), entry.path == path { throw FileSystemError.notADirectory(path) }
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
            guard let current = try? await download(path), current == original else {
                throw FileSystemError.modifiedSinceOpened
            }
        }
        let existing = try? await entry(named: path)
        let local = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: local) }
        try data.write(to: local)
        if existing?.isSymlink == true {
            // Escribir encima sigue el enlace (no atómico); renombrar lo reemplazaría.
            _ = try await run(["put \(Self.quoted(local.path)) \(Self.quoted(path))"], path: path)
            return
        }
        // Temporal junto al original y `rename` (posix-rename): nadie ve el archivo a medias.
        let temporary = path + ".termhub-tmp"
        var commands = ["put \(Self.quoted(local.path)) \(Self.quoted(temporary))"]
        if let permissions = existing?.permissions {
            commands.append("chmod \(String(permissions, radix: 8)) \(Self.quoted(temporary))")
        }
        commands.append("rename \(Self.quoted(temporary)) \(Self.quoted(path))")
        do {
            _ = try await run(commands, path: path)
        } catch {
            _ = try? await run(["-rm \(Self.quoted(temporary))"])
            throw error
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
        return entries.first { $0.path == path } ?? entries.first { $0.path == FilePaths.join(path, ".") }
    }

    /// La entrada tal como aparece en su carpeta: ahí `ls` sí marca los enlaces.
    private func entry(named path: String) async throws -> FileEntry? {
        let directory = FilePaths.parent(path)
        let lines = try await run(["ls -la \(Self.quoted(directory))"], path: directory)
        return Self.parseListing(lines, directory: directory).first { $0.path == FilePaths.normalized(path) }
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
        let arguments = ["-q", "-b", "-", "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                         "-o", "BatchMode=yes", "--", alias]
        let batch = commands.joined(separator: "\n") + "\n"
        let result = try await Self.execute("/usr/bin/sftp", arguments: arguments, input: Data(batch.utf8))
        let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if message.contains("not found") || message.contains("No such file"), let path {
                throw FileSystemError.notFound(path)
            }
            throw FileSystemError.failed(message.isEmpty ? "sftp terminó con código \(result.status)." : message)
        }
        return lines
    }

    private static func execute(_ executable: String, arguments: [String], input: Data) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                if process.isRunning { process.terminate() }
            }
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
            // stderr en paralelo: si se llena su pipe mientras se lee stdout, sftp se bloquea.
            let errors = Task.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            let errorOutput = await errors.value
            process.waitUntilExit()
            return (process.terminationStatus, output, errorOutput)
        }.value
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
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if timeOrYear.contains(":") {
            formatter.dateFormat = "MMM d yyyy HH:mm"
            let year = Calendar.current.component(.year, from: now)
            guard let date = formatter.date(from: "\(month) \(day) \(year) \(timeOrYear)") else { return nil }
            // Sin año, una fecha "en el futuro" es del año pasado.
            if date > now.addingTimeInterval(86_400) {
                return formatter.date(from: "\(month) \(day) \(year - 1) \(timeOrYear)")
            }
            return date
        }
        formatter.dateFormat = "MMM d yyyy"
        return formatter.date(from: "\(month) \(day) \(timeOrYear)")
    }
}
