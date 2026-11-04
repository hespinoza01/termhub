import Foundation

/// Llaves ed25519 nuevas en `~/.ssh`. Lo recomendado sigue siendo crearlas en
/// Bitwarden: una llave en disco es un secreto local.
public enum KeyGenerator {
    public enum Failure: Error, Equatable {
        case invalidName
        case invalidComment
        case exists(String)
        case failed(String)
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    }

    /// Nombre de archivo simple: sin `/`, sin empezar con `.` ni `-`.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// Comentario de la llave (suele ser `usuario@equipo`): texto imprimible, sin controles.
    public static func isValidComment(_ comment: String) -> Bool {
        comment.count <= 128 && comment.unicodeScalars.allSatisfy {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    /// Ruta de la privada; falla si ya existe ella o su `.pub` (nunca se sobrescribe).
    public static func target(name: String, comment: String, directory: URL = defaultDirectory) throws -> URL {
        guard isValidName(name) else { throw Failure.invalidName }
        guard isValidComment(comment) else { throw Failure.invalidComment }
        let key = directory.appendingPathComponent(name)
        for path in [key.path, key.path + ".pub"] where FileManager.default.fileExists(atPath: path) {
            throw Failure.exists(path)
        }
        return key
    }

    /// Sin passphrase. Con passphrase usar `interactiveCommand` en una pestaña: así
    /// la passphrase la teclea el usuario y nunca pasa por argv ni por la app.
    /// Devuelve la ruta de la `.pub`.
    @discardableResult
    public static func generate(name: String, comment: String, directory: URL = defaultDirectory) async throws -> URL {
        let key = try target(name: name, comment: comment, directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let result = try await RemoteFileSystem.execute(
            "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", key.path],
            input: Data(), timeout: 30)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.failed(message.isEmpty ? "ssh-keygen terminó con código \(result.status)." : message)
        }
        return URL(fileURLWithPath: key.path + ".pub")
    }

    /// Comando de PTY que pide la passphrase de forma interactiva.
    public static func interactiveCommand(name: String, comment: String, directory: URL = defaultDirectory) throws -> String {
        let key = try target(name: name, comment: comment, directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return ["/usr/bin/ssh-keygen", "-t", "ed25519", "-C", SSHHost.singleQuoted(comment),
                "-f", SSHHost.singleQuoted(key.path)].joined(separator: " ")
    }
}
