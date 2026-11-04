import Foundation

/// Una llave pública que ofrece un agente SSH (`ssh-add -L`).
public struct AgentKey: Identifiable, Hashable, Sendable {
    public var id: String { fingerprint }
    public let type: String
    /// Blob base64, tal cual va en `authorized_keys` o en un `.pub`.
    public let publicKey: String
    public let fingerprint: String
    public let comment: String

    /// La línea `tipo blob comentario` de un `.pub`.
    public var publicKeyLine: String { [type, publicKey, comment].filter { !$0.isEmpty }.joined(separator: " ") }
}

public enum AgentKeys {
    public enum State: Equatable, Sendable {
        case keys([AgentKey])
        /// El agente respondió sin llaves (en Bitwarden: bóveda bloqueada o sin llaves SSH).
        case empty
        /// No hay socket o nadie escucha (Bitwarden cerrado o agente SSH desactivado).
        case unavailable
        case failed(String)
    }

    /// `socket` admite `~/`. Solo lee llaves públicas: no pide firmar nada, así que
    /// Bitwarden no muestra su aviso de aprobación.
    public static func list(socket: String) async -> State {
        let path = (socket as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return .unavailable }
        do {
            let result = try await RemoteFileSystem.execute(
                "/usr/bin/env", arguments: ["SSH_AUTH_SOCK=\(path)", "/usr/bin/ssh-add", "-L"], input: Data(), timeout: 10)
            return parse(status: result.status, output: String(decoding: result.stdout, as: UTF8.self),
                         error: String(decoding: result.stderr, as: UTF8.self))
        } catch {
            return .failed((error as? FileSystemError)?.message ?? error.localizedDescription)
        }
    }

    /// `ssh-add`: 0 con llaves, 1 sin llaves, 2 sin conexión al agente.
    static func parse(status: Int32, output: String, error: String) -> State {
        switch status {
        case 0:
            let keys = output.split(whereSeparator: \.isNewline).compactMap { line -> AgentKey? in
                let fields = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard fields.count >= 2, let blob = Data(base64Encoded: fields[1]) else { return nil }
                return AgentKey(type: fields[0], publicKey: fields[1],
                                fingerprint: KnownHostsFile.fingerprint(of: blob),
                                comment: fields.count > 2 ? fields[2] : "")
            }
            return keys.isEmpty ? .empty : .keys(keys)
        case 1: return .empty
        case 2: return .unavailable
        default:
            let message = error.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(message.isEmpty ? "ssh-add terminó con código \(status)." : message)
        }
    }
}
