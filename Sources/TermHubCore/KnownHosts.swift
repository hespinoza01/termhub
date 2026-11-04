import CryptoKit
import Foundation

/// Una línea de `known_hosts`: `[@marcador] hosts tipo llave [comentario]`.
public struct KnownHostEntry: Identifiable, Hashable, Sendable {
    public enum Marker: String, Sendable { case certAuthority = "@cert-authority", revoked = "@revoked" }

    /// Número de línea (desde 1): identifica la entrada aunque haya hosts repetidos.
    public let line: Int
    public var id: Int { line }
    public let marker: Marker?
    /// Patrones de host (`a.com`, `[a.com]:2222`, `*.lan`, `!b.lan`). Vacío si está hasheada.
    public let hosts: [String]
    /// `|1|salt|hash` de `HashKnownHosts`: el nombre no se puede leer, solo comprobar.
    public let hashed: (salt: Data, hash: Data)?
    public let keyType: String
    /// `SHA256:…` como lo imprime `ssh-keygen -l`.
    public let fingerprint: String
    public let comment: String?

    public var isHashed: Bool { hashed != nil }

    /// `hostName` en el puerto `port` está cubierto por esta entrada, con las reglas de
    /// OpenSSH: `[host]:port` fuera del 22, comodines `*`/`?` y negación `!`.
    public func matches(hostName: String, port: Int? = nil) -> Bool {
        let target = Self.target(hostName.lowercased(), port: port)
        if let hashed {
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(target.utf8), using: SymmetricKey(data: hashed.salt))
            return Data(mac) == hashed.hash
        }
        var matched = false
        for pattern in hosts.map({ $0.lowercased() }) {
            if pattern.hasPrefix("!") {
                if Self.glob(String(pattern.dropFirst()), target) { return false }
            } else if Self.glob(pattern, target) {
                matched = true
            }
        }
        return matched
    }

    /// OpenSSH solo tiene `*` y `?`: los corchetes de `[host]:port` son literales.
    static func glob(_ pattern: String, _ text: String) -> Bool {
        let escaped = pattern.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return fnmatch(escaped, text, 0) == 0
    }

    static func target(_ host: String, port: Int?) -> String {
        guard let port, port != 22 else { return host }
        return "[\(host)]:\(port)"
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.line == rhs.line && lhs.fingerprint == rhs.fingerprint }
    public func hash(into hasher: inout Hasher) { hasher.combine(line); hasher.combine(fingerprint) }
}

public enum KnownHostsFile {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts")
    }

    /// Entradas válidas. Comentarios, líneas vacías y líneas mal formadas se saltan (el
    /// archivo no se reescribe desde aquí, así que no se pierden).
    public static func parse(_ text: String) -> [KnownHostEntry] {
        var entries: [KnownHostEntry] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            // CRLF: el `\r` quedaría pegado al blob o al comentario.
            var fields = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).map(String.init)
            guard let first = fields.first, !first.hasPrefix("#") else { continue }
            var marker: KnownHostEntry.Marker?
            if first.hasPrefix("@") {
                guard let known = KnownHostEntry.Marker(rawValue: first) else { continue }
                marker = known
                fields.removeFirst()
            }
            guard fields.count >= 3, let blob = Data(base64Encoded: fields[2]) else { continue }
            let hostField = fields[0]
            let hashed = parseHashed(hostField)
            if hostField.hasPrefix("|") && hashed == nil { continue }
            entries.append(KnownHostEntry(
                line: index + 1,
                marker: marker,
                hosts: hashed == nil ? hostField.split(separator: ",").map(String.init) : [],
                hashed: hashed,
                keyType: fields[1],
                fingerprint: fingerprint(of: blob),
                comment: fields.count > 3 ? fields[3...].joined(separator: " ") : nil))
        }
        return entries
    }

    /// `SHA256:` + base64 sin `=` del hash de la llave, igual que `ssh-keygen -l`.
    public static func fingerprint(of blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private static func parseHashed(_ field: String) -> (salt: Data, hash: Data)? {
        let parts = field.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
              let salt = Data(base64Encoded: String(parts[2])), let hash = Data(base64Encoded: String(parts[3]))
        else { return nil }
        return (salt, hash)
    }

    public enum RemoveError: Error, Equatable {
        case invalidHost
        case failed(String)
    }

    /// Host aceptable para `ssh-keygen -R`: lo mismo que `ManagedHost` admite en
    /// `HostName` más los comodines de `known_hosts`. Va por argv, sin shell.
    public static func isRemovableHost(_ host: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:_*?")
        return !host.isEmpty && !host.hasPrefix("-") && host.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// Quita todas las llaves de `host` (en `port`) con `ssh-keygen -R`, que deja la
    /// versión anterior en `<archivo>.old` y entiende las líneas hasheadas.
    public static func remove(host: String, port: Int? = nil, file: URL = defaultURL) async throws {
        guard isRemovableHost(host), port.map({ (1...65535).contains($0) }) ?? true else { throw RemoveError.invalidHost }
        let target = KnownHostEntry.target(host, port: port)
        let result = try await RemoteFileSystem.execute(
            "/usr/bin/ssh-keygen", arguments: ["-R", target, "-f", file.path], input: Data(), timeout: 10)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RemoveError.failed(message.isEmpty ? "ssh-keygen terminó con código \(result.status)." : message)
        }
    }
}
