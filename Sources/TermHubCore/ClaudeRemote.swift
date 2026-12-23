import Foundation

/// Configuración de «Claude Code remoto»: a qué host se conecta TermHub y cómo.
/// Cambiar de servidor es cambiar `hostAlias` (un alias de `~/.ssh/config`): la ruta, el
/// puerto y las llaves los resuelve OpenSSH igual que en el resto de la app.
public struct ClaudeRemoteConfig: Codable, Equatable, Sendable {
    public enum Transport: String, Codable, CaseIterable, Sendable {
        /// mosh si está instalado en este Mac; si no, ssh.
        case auto
        case mosh
        case ssh
    }

    public enum Issue: Equatable, Sendable {
        case noHost
        case unsafeHost
        case badDirectory
        case badCommand
        case badSessionName
        case badPorts
        case badMoshPath

        public var message: String {
            switch self {
            case .noHost: "Elige el servidor donde corre Claude Code."
            case .unsafeHost: "El alias del host tiene caracteres no permitidos."
            case .badDirectory: "El directorio debe ser vacío, «~» o una ruta absoluta sin espacios ni símbolos."
            case .badCommand: "El comando remoto solo admite letras, números y . _ / $ ~ = : @ + , - separados por espacios."
            case .badSessionName: "El nombre de la sesión tmux solo admite letras, números, «_» y «-» (máx. 32)."
            case .badPorts: "Puertos UDP de mosh: vacío, «60001» o un rango «60000:60010» (1-65535)."
            case .badMoshPath: "La ruta de mosh debe ser absoluta, sin espacios ni símbolos."
            }
        }
    }

    public var hostAlias: String
    public var transport: Transport
    /// Directorio donde arranca Claude Code. Vacío o «~»: el home del servidor.
    public var directory: String
    /// Comando que corre dentro de tmux. `$HOME` lo expande el shell del servidor: `claude`
    /// no suele estar en el PATH de una sesión no interactiva.
    public var command: String
    /// Prefijo de la sesión tmux; si hay directorio se le suma su nombre (una sesión por proyecto).
    public var sessionName: String
    /// Puertos UDP de mosh en el servidor. Debe coincidir con lo que abre su firewall.
    public var moshPorts: String
    /// Vacío: se busca en Homebrew y en /usr/bin.
    public var moshPath: String

    public init(hostAlias: String = "", transport: Transport = .auto, directory: String = "",
                command: String = "$HOME/.local/bin/claude", sessionName: String = "claude",
                moshPorts: String = "60000:60010", moshPath: String = "") {
        self.hostAlias = hostAlias
        self.transport = transport
        self.directory = directory
        self.command = command
        self.sessionName = sessionName
        self.moshPorts = moshPorts
        self.moshPath = moshPath
    }

    // Tolerante: una versión futura puede agregar campos y una anterior no los trae.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let base = Self()
        hostAlias = try values.decodeIfPresent(String.self, forKey: .hostAlias) ?? base.hostAlias
        transport = try values.decodeIfPresent(Transport.self, forKey: .transport) ?? base.transport
        directory = try values.decodeIfPresent(String.self, forKey: .directory) ?? base.directory
        command = try values.decodeIfPresent(String.self, forKey: .command) ?? base.command
        sessionName = try values.decodeIfPresent(String.self, forKey: .sessionName) ?? base.sessionName
        moshPorts = try values.decodeIfPresent(String.self, forKey: .moshPorts) ?? base.moshPorts
        moshPath = try values.decodeIfPresent(String.self, forKey: .moshPath) ?? base.moshPath
    }

    // MARK: Validación

    /// Todo lo que impide armar el comando. El texto termina dentro de una línea de comando
    /// (local y remota), así que solo pasan caracteres que ningún shell interpreta.
    public var issues: [Issue] {
        var found: [Issue] = []
        if hostAlias.isEmpty { found.append(.noHost) } else if !SSHHost(alias: hostAlias).isSafeAlias { found.append(.unsafeHost) }
        if !Self.isValidDirectory(directory) { found.append(.badDirectory) }
        if !Self.isValidCommand(command) { found.append(.badCommand) }
        if !Self.isValidSessionName(sessionName) { found.append(.badSessionName) }
        if !Self.isValidPorts(moshPorts) { found.append(.badPorts) }
        if !moshPath.isEmpty, !SSHHost.isShellSafePath(moshPath) { found.append(.badMoshPath) }
        return found
    }

    public var isValid: Bool { issues.isEmpty }

    static func isValidDirectory(_ value: String) -> Bool {
        value.isEmpty || value == "~" || (value.hasPrefix("/") && value.allSatisfy(isPathCharacter))
    }

    static func isValidCommand(_ value: String) -> Bool {
        let tokens = value.split(separator: " ", omittingEmptySubsequences: true)
        guard let first = tokens.first, !first.hasPrefix("-") else { return false }
        return value.allSatisfy { $0 == " " || isCommandCharacter($0) }
    }

    static func isValidSessionName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 32 && value.allSatisfy(isSessionCharacter)
    }

    private static func isSessionCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || "_-".contains(c))
    }

    static func isSafeSessionName(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy(isSessionCharacter)
    }

    static func isValidPorts(_ value: String) -> Bool {
        if value.isEmpty { return true }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        let numbers = parts.compactMap { part -> Int? in
            part.isEmpty || !part.allSatisfy({ $0.isASCII && $0.isNumber }) ? nil : Int(part)
        }
        guard numbers.count == parts.count, numbers.allSatisfy({ (1...65535).contains($0) }) else { return false }
        return numbers.count == 1 || numbers[0] <= numbers[1]
    }

    private static func isPathCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || "/._-".contains(c))
    }

    private static func isCommandCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || "._/$~=:@+,-".contains(c))
    }

    // MARK: Derivados

    /// Directorio de trabajo remoto, o `nil` para el home.
    var workingDirectory: String? {
        directory.isEmpty || directory == "~" ? nil : directory
    }

    /// `claude` en `/srv/api` y en `/srv/web` son sesiones distintas: reabrir cada proyecto
    /// vuelve a su propia sesión de tmux en vez de pisar la de otro.
    public var effectiveSessionName: String {
        guard let directory = workingDirectory,
              let last = directory.split(separator: "/").last else { return sessionName }
        let slug = String(last.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "-" }.prefix(24))
        return slug.isEmpty ? sessionName : "\(sessionName)-\(slug)"
    }

    // MARK: Persistencia

    public static let defaultsKey = "claudeRemoteConfig"

    public static func load(from defaults: UserDefaults = .standard) -> ClaudeRemoteConfig {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// Arma la línea de comando de la pestaña «Claude Code»: mosh (UDP, sobrevive a cortes y
/// cambios de red) o ssh, y en ambos casos tmux en el servidor, para que cerrar TermHub o
/// perder la conexión no mate la sesión de Claude Code.
public enum ClaudeRemoteCommand {
    /// Dónde está mosh en este Mac: `mosh` es un script que busca `mosh-client` en el PATH,
    /// y una app gráfica no hereda el de Homebrew, así que se le pasa la ruta del cliente.
    public struct MoshLocation: Equatable, Sendable {
        public var mosh: String
        public var client: String?
        public init(mosh: String, client: String? = nil) {
            self.mosh = mosh
            self.client = client
        }
    }

    public enum BuildError: Error, Equatable, LocalizedError {
        case invalid([ClaudeRemoteConfig.Issue])
        case hostMismatch
        case moshNotFound

        public var errorDescription: String? {
            switch self {
            case .invalid(let issues): issues.map(\.message).joined(separator: "\n")
            case .hostMismatch: "El host elegido ya no existe. Elige otro servidor en los ajustes de Claude Code."
            case .moshNotFound: "No encuentro mosh en este Mac. Instálalo con «brew install mosh», indica su ruta en los ajustes o usa el transporte ssh."
            }
        }
    }

    public static let moshCandidates = ["/opt/homebrew/bin/mosh", "/usr/local/bin/mosh", "/usr/bin/mosh"]

    public static func locateMosh(
        custom: String = "",
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> MoshLocation? {
        let candidates = custom.isEmpty ? moshCandidates : [custom]
        guard let mosh = candidates.first(where: isExecutable) else { return nil }
        let client = (mosh as NSString).deletingLastPathComponent + "/mosh-client"
        return MoshLocation(mosh: mosh, client: isExecutable(client) ? client : nil)
    }

    /// Lo que corre en el servidor: tmux crea la sesión o se engancha a la que ya existe.
    /// El comando va como UN solo argumento. Con mosh llega así a tmux (mosh entrecomilla cada
    /// argumento) y tmux lo pasa por un shell (`sh -c`), que expande `$HOME`; con varios
    /// argumentos tmux hace `execvp` directo y no expande nada. Con ssh, el shell remoto
    /// vuelve a partirlo y expande `$HOME` él mismo: en ambos casos el resultado es el mismo.
    public static func remoteArguments(_ config: ClaudeRemoteConfig, session: String? = nil) -> [String] {
        var arguments = ["tmux", "new-session", "-A", "-s", session ?? config.effectiveSessionName]
        if let directory = config.workingDirectory { arguments += ["-c", directory] }
        return arguments + [config.command.split(separator: " ").joined(separator: " ")]
    }

    /// `mosh` con `auto` solo si está instalado; `ssh` explícito nunca usa mosh.
    public static func resolvedTransport(_ config: ClaudeRemoteConfig, mosh: MoshLocation?) throws -> ClaudeRemoteConfig.Transport {
        switch config.transport {
        case .ssh: return .ssh
        case .auto: return mosh == nil ? .ssh : .mosh
        case .mosh:
            guard mosh != nil else { throw BuildError.moshNotFound }
            return .mosh
        }
    }

    public static func command(
        config: ClaudeRemoteConfig, host: SSHHost, mosh: MoshLocation?, controlPath: String?, session: String? = nil
    ) throws -> (command: String, transport: ClaudeRemoteConfig.Transport) {
        let issues = config.issues
        guard issues.isEmpty else { throw BuildError.invalid(issues) }
        // Va en la línea de comando: solo caracteres que ningún shell interpreta.
        if let session, !ClaudeRemoteConfig.isSafeSessionName(session) {
            throw BuildError.invalid([.badSessionName])
        }
        guard host.alias == config.hostAlias else { throw BuildError.hostMismatch }
        let transport = try resolvedTransport(config, mosh: mosh)
        let remote = remoteArguments(config, session: session)

        if transport == .ssh {
            // Una sola cadena para el shell del servidor: `ssh -t host '<comando>'`.
            guard let command = host.sshCommand(controlPath: controlPath, remoteCommand: remote.joined(separator: " ")) else {
                throw BuildError.invalid([.unsafeHost])
            }
            return (command, .ssh)
        }

        guard let mosh, SSHHost.isShellSafePath(mosh.mosh), mosh.client.map(SSHHost.isShellSafePath) ?? true else {
            throw BuildError.invalid([.badMoshPath])
        }
        // LC_ALL: mosh-client se niega a arrancar sin un locale UTF-8, y una app gráfica
        // no siempre hereda LANG. El token de cierre de la pestaña no viaja al servidor.
        var parts = ["/usr/bin/env", "LC_ALL=en_US.UTF-8", mosh.mosh]
        if let client = mosh.client { parts.append("--client=\(client)") }
        parts.append(SSHHost.singleQuoted("--ssh=/usr/bin/ssh -o SendEnv=-\(SSHHost.closeTokenVariable)"))
        if !config.moshPorts.isEmpty { parts += ["-p", config.moshPorts] }
        // Cada argumento remoto entre comillas simples: `$HOME` debe llegar literal al servidor,
        // no expandirse con el home de este Mac en el `sh -c` de la pestaña.
        parts += [host.alias, "--"] + remote.map(SSHHost.singleQuoted)
        return (parts.joined(separator: " "), .mosh)
    }

    /// Como `SSHHost.pausingOnConnectionFailure`, pero espera Enter con cualquier código
    /// distinto de 0: mosh falla con 1 (no hay UDP, falta el locale…) y sin pausa la
    /// pestaña se cerraría antes de poder leer el error.
    public static func pausingOnFailure(_ command: String) -> String {
        let script = command + #"; s=$?; if [ "$s" -ne 0 ]; then "#
            + #"printf '\n\033[2m[Claude Code terminó con código %s. Presiona Enter para cerrar.]\033[0m' "$s"; read _; fi; "#
            + #"printf '\033]777;notify;\#(SSHHost.closeNotificationTitle);%s:%s\a' "$\#(SSHHost.closeTokenVariable)" "$s"; exit "$s""#
        return "/bin/sh -c " + SSHHost.singleQuoted(script)
    }
}
