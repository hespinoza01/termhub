import Foundation

/// Parser mínimo de `ssh_config` para listar hosts. No reemplaza a OpenSSH:
/// la conexión real la resuelve `ssh` con el archivo original.
public enum SSHConfigParser {
    public static func parse(_ text: String) -> [SSHHost] {
        var hosts: [SSHHost] = []
        var current: [Int] = []  // índices en `hosts` del bloque Host activo

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }

            let (key, value) = splitDirective(line)
            switch key {
            case "host":
                current = []
                let patterns = tokens(value)
                // `Host a !a`: una negación que coincide anula el bloque para ese alias.
                let negated = Set(patterns.filter { $0.hasPrefix("!") }.map { String($0.dropFirst()) })
                for pattern in patterns where isConcreteAlias(pattern) && !negated.contains(pattern) {
                    if let existing = hosts.firstIndex(where: { $0.alias == pattern }) {
                        current.append(existing)
                    } else {
                        hosts.append(SSHHost(alias: pattern))
                        current.append(hosts.count - 1)
                    }
                }
            case "match":
                current = []
            case "hostname":
                for i in current where hosts[i].hostName == nil { hosts[i].hostName = value }
            case "user":
                for i in current where hosts[i].user == nil { hosts[i].user = value }
            case "port":
                for i in current where hosts[i].port == nil { hosts[i].port = Int(value) }
            default:
                break
            }
        }
        return hosts
    }

    /// Lee el archivo y sigue las directivas `Include` de nivel superior.
    /// Las rutas relativas se resuelven contra `sshDirectory`, como hace OpenSSH
    /// con el config de usuario. Los archivos de `skipping` no se leen.
    public static func load(from url: URL, sshDirectory: URL? = nil, skipping: [URL] = []) -> [SSHHost] {
        var visited = Set(skipping.map { $0.resolvingSymlinksInPath().path })
        return load(from: url, sshDirectory: sshDirectory ?? url.deletingLastPathComponent(), visited: &visited)
    }

    private static let maxFileSize = 1_000_000

    private static func load(from url: URL, sshDirectory: URL, visited: inout Set<String>) -> [SSHHost] {
        let path = url.resolvingSymlinksInPath().path
        guard visited.count < 64, visited.insert(path).inserted,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? Int ?? 0) <= maxFileSize,
              let text = try? String(contentsOfFile: path, encoding: .utf8)
        else { return [] }

        var hosts = parse(text)
        for include in includes(in: text) {
            for resolved in expand(include, relativeTo: sshDirectory) {
                for host in load(from: resolved, sshDirectory: sshDirectory, visited: &visited)
                where !hosts.contains(where: { $0.alias == host.alias }) {
                    hosts.append(host)
                }
            }
        }
        return hosts
    }

    /// Rutas de las directivas `Include` (una línea puede llevar varias).
    static func includes(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).flatMap { raw -> [String] in
            let (key, value) = splitDirective(raw.trimmingCharacters(in: .whitespaces))
            return key == "include" ? tokens(value) : []
        }
    }

    static func expand(_ pattern: String, relativeTo directory: URL) -> [URL] {
        var path = (pattern as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = directory.appendingPathComponent(path).path }
        guard path.contains(where: { "*?[".contains($0) }) else { return [URL(fileURLWithPath: path)] }

        var result = glob_t()
        defer { globfree(&result) }
        guard glob(path, 0, nil, &result) == 0 else { return [] }
        return (0..<Int(result.gl_pathc)).compactMap { i in
            result.gl_pathv[i].map { URL(fileURLWithPath: String(cString: $0)) }
        }
    }

    static func splitDirective(_ line: String) -> (String, String) {
        let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
        let key = parts.first.map { $0.lowercased() } ?? ""
        let value = parts.count > 1 ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=")) : ""
        return (key, value)
    }

    /// Separa por espacios en blanco respetando comillas dobles, como `argv_split` de OpenSSH.
    static func tokens(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quoted = false
        for char in value {
            if char == "\"" {
                quoted.toggle()
            } else if !quoted && (char == " " || char == "\t") {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func isConcreteAlias(_ pattern: String) -> Bool {
        !pattern.contains(where: { "*?!".contains($0) })
    }
}
