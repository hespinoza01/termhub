import Foundation

/// Host creado desde TermHub. Vive en la BD (`TermHubDatabase`) y se exporta a
/// `~/.ssh/termhub.conf`, el único archivo de ssh que TermHub reescribe;
/// `~/.ssh/config` solo recibe una línea `Include`.
public struct ManagedHost: Equatable, Sendable {
    public var alias: String
    public var hostName: String
    public var user: String?
    public var port: Int?
    /// Firma con el agente SSH de Bitwarden en vez de `SSH_AUTH_SOCK`.
    public var useBitwardenAgent: Bool
    /// `IdentityFile`: llave privada en disco, o la pública de una llave del agente
    /// (ssh firma con la que coincida). Ruta absoluta o `~/…`.
    public var identityFile: String?
    /// `IdentitiesOnly yes`: ssh ofrece solo `identityFile`, no todas las llaves del agente
    /// (evita "Too many authentication failures" con agentes de muchas llaves).
    public var identitiesOnly: Bool
    /// Contraseña guardada en el Keychain y entregada por el askpass de TermHub.
    public var passwordAuth: Bool
    /// Firma con el agente SSH propio de TermHub (llaves en el Keychain). Excluye a Bitwarden.
    public var useTermHubAgent: Bool

    public static let bitwardenAgent = "~/Library/Containers/com.bitwarden.desktop/Data/.bitwarden-ssh-agent.sock"
    /// Sin espacios: va sin comillas en `IdentityAgent`.
    public static let termHubAgent = "~/.termhub/agent.sock"

    public init(alias: String, hostName: String, user: String? = nil, port: Int? = nil, useBitwardenAgent: Bool = true,
                identityFile: String? = nil, identitiesOnly: Bool = false, passwordAuth: Bool = false,
                useTermHubAgent: Bool = false) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.useBitwardenAgent = useBitwardenAgent
        self.identityFile = identityFile
        self.identitiesOnly = identitiesOnly
        self.passwordAuth = passwordAuth
        self.useTermHubAgent = useTermHubAgent
    }

    public enum Invalid: Error, Equatable {
        case alias, hostName, user, port, identityFile
        /// `IdentityAgent` admite uno solo.
        case twoAgents
    }

    /// Cada valor termina dentro de un archivo de ssh_config: sin espacios,
    /// comillas ni saltos de línea, y sin empezar con `-`.
    public func validate() throws {
        guard SSHHost(alias: alias).isSafeAlias else { throw Invalid.alias }
        guard Self.isSafe(hostName, extra: ".-:") else { throw Invalid.hostName }
        if let user { guard Self.isSafe(user, extra: "._-") else { throw Invalid.user } }
        if let port { guard (1...65535).contains(port) else { throw Invalid.port } }
        if let identityFile { guard Self.isSafeIdentityFile(identityFile) else { throw Invalid.identityFile } }
        guard !(useBitwardenAgent && useTermHubAgent) else { throw Invalid.twoAgents }
    }

    /// Ruta absoluta o bajo `~/`, sin espacios ni comillas (va sin comillas en ssh_config)
    /// ni `%`, que ssh expandiría como token.
    static func isSafeIdentityFile(_ path: String) -> Bool {
        (path.hasPrefix("/") || path.hasPrefix("~/")) && path.count > 2
            && path.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-~@+".contains($0)) }
    }

    private static func isSafe(_ value: String, extra: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-")
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }

    var block: String {
        var lines = ["Host \(alias)", "  HostName \(hostName)"]
        if let user { lines.append("  User \(user)") }
        if let port { lines.append("  Port \(port)") }
        if useBitwardenAgent { lines.append("  IdentityAgent \(Self.bitwardenAgent)") }
        if useTermHubAgent { lines.append("  IdentityAgent \(Self.termHubAgent)") }
        if let identityFile { lines.append("  IdentityFile \(identityFile)") }
        if identitiesOnly {
            lines.append("  IdentitiesOnly yes")
        } else if useBitwardenAgent {
            lines.append("  IdentitiesOnly no")
        }
        if passwordAuth { lines.append("  PreferredAuthentications password,keyboard-interactive") }
        lines.append("  ServerAliveInterval 30")
        lines.append("  ServerAliveCountMax 4")
        return lines.joined(separator: "\n")
    }
}

/// Exportación de `~/.ssh/termhub.conf` y su `Include` en `~/.ssh/config`.
/// `load` solo lo usa la migración única (`LegacyImport`).
public struct ManagedHostsFile: Sendable {
    public static let fileName = "termhub.conf"
    static let header = "# Generado por TermHub desde su base de datos; no editar: los cambios se pierden al guardar desde la app."

    public let sshDirectory: URL

    public init(sshDirectory: URL) {
        self.sshDirectory = sshDirectory
    }

    public var fileURL: URL { sshDirectory.appendingPathComponent(Self.fileName) }
    var configURL: URL { sshDirectory.appendingPathComponent("config") }
    var backupURL: URL { sshDirectory.appendingPathComponent("\(Self.fileName).bak") }
    /// Copia única del archivo tal como estaba antes de migrar a la BD.
    var premigrationURL: URL { sshDirectory.appendingPathComponent("\(Self.fileName).premigration") }

    public func load() throws -> [ManagedHost] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return Self.parse(try String(contentsOf: fileURL, encoding: .utf8))
    }

    /// Reescribe `termhub.conf` y, si falta, agrega el `Include` al inicio de
    /// `~/.ssh/config` dejando antes una copia `config.bak-<fecha>`.
    public func save(_ hosts: [ManagedHost], now: Date = Date()) throws {
        for host in hosts { try host.validate() }
        let fm = FileManager.default
        try fm.createDirectory(at: sshDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let rendered = Data(Self.render(hosts).utf8)
        let previous = try? Data(contentsOf: fileURL)
        // Sin cambios no se reescribe: así `.bak` no se pisa con una copia idéntica.
        if previous != rendered {
            // Una sola copia rotativa: si algo sale mal, la versión anterior sigue a mano.
            if let previous { try write(previous, to: backupURL) }
            try write(rendered, to: fileURL)
        }

        // ~/.ssh/config puede ser un symlink (dotfiles): se escribe en su destino.
        let config = configURL.resolvingSymlinksInPath()
        let current = fm.fileExists(atPath: config.path) ? try String(contentsOf: config, encoding: .utf8) : ""
        guard let updated = Self.addingInclude(to: current) else { return }
        if fm.fileExists(atPath: config.path) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMddHHmmss"
            let backup = config.deletingLastPathComponent()
                .appendingPathComponent("config.bak-\(formatter.string(from: now))")
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: config, to: backup) }
        }
        try write(updated, to: config)
    }

    /// Separa los hosts que se pueden escribir en ssh_config de los inválidos
    /// (p. ej. filas escritas por otro cliente de la BD), para no frenar a todos.
    public static func exportable(_ hosts: [ManagedHost]) -> (valid: [ManagedHost], invalidAliases: [String]) {
        var valid: [ManagedHost] = []
        var invalid: [String] = []
        for host in hosts {
            if (try? host.validate()) != nil { valid.append(host) } else { invalid.append(host.alias) }
        }
        return (valid, invalid)
    }

    private func write(_ text: String, to url: URL) throws {
        try write(Data(text.utf8), to: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func render(_ hosts: [ManagedHost]) -> String {
        ([header] + hosts.map(\.block)).joined(separator: "\n\n") + "\n"
    }

    /// Lee solo el formato que escribe `render`.
    static func parse(_ text: String) -> [ManagedHost] {
        var hosts: [ManagedHost] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 2, !parts[0].hasPrefix("#") else { continue }
            let (key, value) = (parts[0].lowercased(), parts[1])
            if key == "host" {
                hosts.append(ManagedHost(alias: value, hostName: "", useBitwardenAgent: false))
                continue
            }
            guard !hosts.isEmpty else { continue }
            switch key {
            case "hostname": hosts[hosts.count - 1].hostName = value
            case "user": hosts[hosts.count - 1].user = value
            case "port": hosts[hosts.count - 1].port = Int(value)
            case "identityagent":
                hosts[hosts.count - 1].useBitwardenAgent = value == ManagedHost.bitwardenAgent
                hosts[hosts.count - 1].useTermHubAgent = value == ManagedHost.termHubAgent
            case "identityfile": hosts[hosts.count - 1].identityFile = value
            case "identitiesonly": hosts[hosts.count - 1].identitiesOnly = value.lowercased() == "yes"
            case "preferredauthentications": hosts[hosts.count - 1].passwordAuth = value.hasPrefix("password")
            default: break
            }
        }
        return hosts
    }

    /// `nil` si `config` ya incluye `termhub.conf`. El `Include` va al inicio:
    /// fuera de cualquier bloque `Host`, para que aplique a todos.
    static func addingInclude(to config: String) -> String? {
        let included = config.split(whereSeparator: \.isNewline).contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.first?.lowercased() == "include"
                && parts.dropFirst().contains { $0 == fileName || $0.hasSuffix("/.ssh/\(fileName)") }
        }
        return included ? nil : "Include \(fileName)\n\n" + config
    }
}
