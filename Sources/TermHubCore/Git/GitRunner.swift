import Foundation

/// Error de un comando git: código de salida y stderr (recortado).
public struct GitError: Error, Equatable, Sendable {
    public let status: Int32
    public let message: String

    public init(status: Int32, message: String) {
        self.status = status
        self.message = message
    }

    /// git no pudo pedir usuario/contraseña o passphrase (no hay TTY).
    public var needsCredentials: Bool {
        let text = message.lowercased()
        return ["terminal prompts disabled", "could not read username", "could not read password",
                "permission denied (publickey", "authentication failed", "host key verification failed"]
            .contains { text.contains($0) }
    }
}

/// Corre git en una carpeta: en este Mac o en el servidor de una pestaña ssh. Los
/// argumentos van siempre como lista; nunca se arma un comando con texto del usuario.
public protocol GitRunner: Sendable {
    var isRemote: Bool { get }
    /// stdout del comando. Lanza `GitError` si git termina con error.
    func run(_ arguments: [String], in directory: String, input: Data?, timeout: TimeInterval) async throws -> Data
}

extension GitRunner {
    public func run(_ arguments: [String], in directory: String, input: Data? = nil) async throws -> Data {
        try await run(arguments, in: directory, input: input, timeout: isRemote ? 60 : 30)
    }
}

/// Variables para que git nunca espere una respuesta interactiva (sin TTY se colgaría)
/// ni tome locks opcionales que choquen con la terminal del usuario.
enum GitEnvironment {
    static let variables = [
        "GIT_TERMINAL_PROMPT=0",
        "GIT_OPTIONAL_LOCKS=0",
        "GIT_ASKPASS=/usr/bin/false",
        // ssh pide passphrase, contraseña o confirmar huella siempre por askpass, que falla
        // al instante. Sin `GIT_SSH_COMMAND`: respeta el `core.sshCommand` del usuario.
        "SSH_ASKPASS=/usr/bin/false",
        "SSH_ASKPASS_REQUIRE=force",
        "GIT_PAGER=cat",
        "GIT_EDITOR=true",
        "LC_ALL=C",
    ]

    static func error(status: Int32, stderr: Data) -> GitError {
        let text = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return GitError(status: status, message: String(text.prefix(2000)))
    }
}

/// git de este Mac (`/usr/bin/git`, el de las Command Line Tools).
public struct LocalGitRunner: GitRunner {
    public init() {}

    public var isRemote: Bool { false }

    public func run(_ arguments: [String], in directory: String, input: Data?, timeout: TimeInterval) async throws -> Data {
        let argv = GitEnvironment.variables + ["/usr/bin/git", "-C", directory] + arguments
        // Sin terminal de control: un ssh viejo (< 8.4, ignora SSH_ASKPASS_REQUIRE) no puede
        // pedir la passphrase en /dev/tty aunque TermHub se haya abierto desde una terminal.
        let result = try await DetachedProcess.run("/usr/bin/env", arguments: argv, input: input ?? Data(),
                                                   timeout: timeout)
        guard result.status == 0 else {
            let error = GitEnvironment.error(status: result.status, stderr: result.stderr)
            if error.message.contains("xcrun: error") || error.message.contains("no developer tools") {
                throw GitError(status: result.status,
                               message: "Instala las herramientas de línea de comandos (xcode-select --install) para usar git.")
            }
            throw error
        }
        return result.stdout
    }
}

/// git del servidor, por el ControlMaster de la pestaña.
public struct RemoteGitRunner: GitRunner {
    static let missingGit: Int32 = 127
    let fileSystem: RemoteFileSystem

    public init(fileSystem: RemoteFileSystem) {
        self.fileSystem = fileSystem
    }

    /// Host del repo (para la UI y el registro de actividad).
    public var alias: String { fileSystem.alias }

    public var isRemote: Bool { true }

    /// `cd` + `git` con cada argumento entre comillas simples. Argumentos con caracteres de
    /// control se rechazan en `sshArguments` (van en `paths`).
    static func script(_ arguments: [String], in directory: String) -> String {
        let quoted = arguments.map(RemoteFileSystem.quoted).joined(separator: " ")
        let environment = GitEnvironment.variables.map { variable -> String in
            let parts = variable.split(separator: "=", maxSplits: 1).map(String.init)
            return parts[0] + "=" + RemoteFileSystem.quoted(parts[1])
        }.joined(separator: " ")
        return """
            command -v git >/dev/null 2>&1 || exit \(missingGit)
            cd -- \(RemoteFileSystem.quoted(directory)) || exit 1
            \(environment) git \(quoted)
            """
    }

    public func run(_ arguments: [String], in directory: String, input: Data?, timeout: TimeInterval) async throws -> Data {
        let ssh = try fileSystem.sshArguments(Self.script(arguments, in: directory), paths: [directory] + arguments)
        let result = try await RemoteFileSystem.execute("/usr/bin/ssh", arguments: ssh, input: input ?? Data(),
                                                        timeout: timeout)
        switch result.status {
        case 0: break
        case 255: throw FileSystemError.unavailable
        case Self.missingGit: throw GitError(status: result.status, message: "git no está instalado en el servidor.")
        default: throw GitEnvironment.error(status: result.status, stderr: result.stderr)
        }
        guard let marker = result.stdout.range(of: RemoteFileSystem.outputMarker) else {
            throw FileSystemError.failed("El servidor no devolvió una respuesta válida.")
        }
        return Data(result.stdout[marker.upperBound...])
    }
}
