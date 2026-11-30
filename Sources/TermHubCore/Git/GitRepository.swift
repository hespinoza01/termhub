import Foundation

/// Un repo git (local o del servidor) y las operaciones del panel Git. Las rutas de
/// archivos son relativas a `root`, como las devuelve `git status`.
public struct GitRepository: Sendable {
    public enum Revision: Sendable { case head, index }

    public let runner: any GitRunner
    public let root: String
    /// Las operaciones de red pueden tardar (pull de un repo grande, push lento).
    static let networkTimeout: TimeInterval = 180
    /// Rutas literales: un archivo llamado `*` o `:(top)` no debe abarcar otros al preparar,
    /// descartar o borrar (los nombres vienen del repo, que puede ser hostil). Como opción y
    /// no como variable de entorno: así no llega a los hooks, que sí usan globs.
    static let literal = ["--literal-pathspecs"]

    init(runner: any GitRunner, root: String) {
        self.runner = runner
        self.root = root
    }

    /// Repo que contiene `directory`, o `nil` si no está dentro de uno.
    public static func open(at directory: String, runner: any GitRunner) async throws -> GitRepository? {
        do {
            let output = try await runner.run(["rev-parse", "--show-toplevel"], in: directory)
            let root = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard !root.isEmpty else { return nil }
            return GitRepository(runner: runner, root: root)
        } catch let error as GitError where error.status == 128 && error.message.contains("not a git repository") {
            return nil
        }
    }

    // MARK: Lectura

    public func status() async throws -> GitStatus {
        GitStatus.parse(try await git(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"]))
    }

    /// Últimos commits de HEAD (y de su upstream, para ver lo que llegó con fetch).
    public func log(status: GitStatus, limit: Int = 200) async throws -> [GitCommit] {
        guard status.head != nil else { return [] }
        var arguments = ["log", "--topo-order", "-z", "-n", String(limit), GitLog.format, "HEAD"]
        if let upstream = status.upstream { arguments.append(upstream) }
        arguments.append("--")
        return GitLog.parse(try await git(arguments))
    }

    /// Contenido de `path` en HEAD o en el índice; `nil` si no existe ahí (archivo nuevo).
    /// Lanza `FileSystemError.tooLarge` antes de traer un blob enorme.
    public func contents(of path: String, at revision: Revision) async throws -> Data? {
        let spec = (revision == .head ? "HEAD:" : ":") + path
        let size: Int64
        do {
            let output = try await git(["cat-file", "-s", spec])
            size = Int64(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        } catch let error as GitError where Self.isMissingObject(error) {
            return nil
        }
        guard size <= LineDiff.sizeLimit else { throw FileSystemError.tooLarge(size) }
        return try await git(["cat-file", "blob", spec])
    }

    /// El archivo no está en esa revisión (archivo nuevo, o repo sin commits). Cualquier otro
    /// error (repo dañado, sin permiso) se propaga: mostrarlo como archivo nuevo engañaría.
    static func isMissingObject(_ error: GitError) -> Bool {
        guard error.status == 128 else { return false }
        let text = error.message.lowercased()
        return ["does not exist", "exists on disk, but not in", "not a valid object name", "invalid object name"]
            .contains { text.contains($0) }
    }

    // MARK: Cambios

    public func stage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        _ = try await git(Self.literal + ["add", "-A", "--"] + paths)
    }

    public func stageAll() async throws {
        _ = try await git(["add", "-A"])
    }

    /// Quita del índice. `reset HEAD` (y no `restore --staged`) funciona también con git
    /// viejo; sin commits todavía, `rm --cached`.
    public func unstage(_ paths: [String], hasHead: Bool) async throws {
        guard !paths.isEmpty else { return }
        if hasHead {
            _ = try await git(Self.literal + ["reset", "-q", "HEAD", "--"] + paths)
        } else {
            _ = try await git(Self.literal + ["rm", "--cached", "-r", "-q", "--"] + paths)
        }
    }

    /// Descarta cambios del árbol de trabajo: los rastreados vuelven a lo del índice y los
    /// no rastreados se borran.
    public func discard(tracked: [String], untracked: [String]) async throws {
        if !tracked.isEmpty { _ = try await git(Self.literal + ["checkout", "-q", "--"] + tracked) }
        if !untracked.isEmpty { _ = try await git(Self.literal + ["clean", "-f", "-q", "--"] + untracked) }
    }

    /// El mensaje va por stdin: nunca en la línea de comandos.
    public func commit(message: String) async throws {
        // Con el timeout largo: los hooks (lint, tests) pueden tardar.
        _ = try await git(["commit", "-q", "-F", "-"], input: Data(message.utf8), timeout: Self.networkTimeout)
    }

    // MARK: Red

    public func fetch() async throws {
        _ = try await git(["fetch", "--prune", "-q"], timeout: Self.networkTimeout)
    }

    /// Solo avance rápido: un merge o rebase sin terminal abriría un editor o dejaría
    /// conflictos a medias.
    public func pull() async throws {
        _ = try await git(["pull", "--ff-only", "-q"], timeout: Self.networkTimeout)
    }

    /// Sin upstream, lo crea en `origin` con el mismo nombre de rama.
    public func push(setUpstream: Bool) async throws {
        let arguments = setUpstream ? ["push", "-q", "-u", "origin", "HEAD"] : ["push", "-q"]
        _ = try await git(arguments, timeout: Self.networkTimeout)
    }

    // MARK: Privado

    private func git(_ arguments: [String], input: Data? = nil, timeout: TimeInterval? = nil) async throws -> Data {
        if let timeout {
            return try await runner.run(arguments, in: root, input: input, timeout: timeout)
        }
        return try await runner.run(arguments, in: root, input: input)
    }
}
