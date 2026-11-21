import Foundation

/// Túnel de ssh guardado: `-L` (local), `-R` (remoto) o `-D` (SOCKS dinámico).
/// Lo corre `TunnelSupervisor` como un `ssh -N` propio contra `hostAlias`.
public struct PortForward: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// `-L`: un puerto de este Mac lleva a `targetHost:targetPort` visto desde el servidor.
        case local
        /// `-R`: un puerto del servidor lleva a `targetHost:targetPort` visto desde este Mac.
        case remote
        /// `-D`: proxy SOCKS en este Mac que sale a internet por el servidor.
        case dynamic
    }

    public var id: UUID
    /// Texto libre para la lista; vacío = se muestra el resumen.
    public var name: String
    /// Alias de `~/.ssh/config` o de TermHub: de ahí salen host, usuario, llave y saltos.
    public var hostAlias: String
    public var kind: Kind
    /// Dónde escucha: en este Mac (`local`/`dynamic`) o en el servidor (`remote`).
    public var bindAddress: String
    public var listenPort: Int
    /// `nil` solo en `dynamic`.
    public var targetHost: String?
    public var targetPort: Int?
    /// Arranca al abrir TermHub.
    public var autoStart: Bool

    public static let defaultBindAddress = "127.0.0.1"

    public init(id: UUID = UUID(), name: String = "", hostAlias: String, kind: Kind,
                bindAddress: String = defaultBindAddress, listenPort: Int, targetHost: String? = nil,
                targetPort: Int? = nil, autoStart: Bool = false) {
        (self.id, self.name, self.hostAlias, self.kind) = (id, name, hostAlias, kind)
        (self.bindAddress, self.listenPort, self.targetHost, self.targetPort) = (bindAddress, listenPort, targetHost, targetPort)
        self.autoStart = autoStart
    }

    public enum Invalid: Error, Equatable {
        case name, hostAlias, bindAddress, listenPort, targetHost, targetPort
        /// `dynamic` no lleva destino; `local` y `remote` lo necesitan.
        case target
    }

    /// Cada valor termina en un argumento de `ssh` (`-L bind:port:host:port`): sin
    /// espacios, comillas ni `-` inicial, y `:` solo en una IPv6 válida (que va entre
    /// corchetes en la spec). La BD solo chequea tipos y rangos; `portForwards()` vuelve
    /// a validar al leer.
    public func validate() throws {
        guard name.count <= 64, !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw Invalid.name }
        guard SSHHost(alias: hostAlias).isSafeAlias else { throw Invalid.hostAlias }
        guard Self.isSafeAddress(bindAddress) || bindAddress == "*" else { throw Invalid.bindAddress }
        guard (1...65535).contains(listenPort) else { throw Invalid.listenPort }
        switch kind {
        case .dynamic:
            guard targetHost == nil, targetPort == nil else { throw Invalid.target }
        case .local, .remote:
            guard let targetHost, let targetPort else { throw Invalid.target }
            guard Self.isSafeAddress(targetHost) else { throw Invalid.targetHost }
            guard (1...65535).contains(targetPort) else { throw Invalid.targetPort }
        }
    }

    /// Escucha solo en este equipo: nadie de la red puede usar el puerto.
    public var isLoopbackBind: Bool {
        if bindAddress.lowercased() == "localhost" || bindAddress == "::1" { return true }
        var address = in_addr()
        // Solo una IPv4 literal de 127.0.0.0/8; un nombre como "127.algo.com" no cuenta.
        return inet_pton(AF_INET, bindAddress, &address) == 1 && UInt32(bigEndian: address.s_addr) >> 24 == 127
    }

    /// Nombre o IPv4 (letras, dígitos y `.-`, sin empezar con `-`), o una IPv6 válida.
    static func isSafeAddress(_ value: String) -> Bool {
        if value.contains(":") { return isIPv6(value) }
        return !value.isEmpty && value.count <= 253 && !value.hasPrefix("-")
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }
    }

    static func isIPv6(_ value: String) -> Bool {
        var address = in6_addr()
        return inet_pton(AF_INET6, value, &address) == 1
    }
}

// MARK: - Argumentos de ssh

extension PortForward {
    /// Marca en el argv (`-o Tag=…`) para reconocer túneles de TermHub que quedaron vivos
    /// si la app se cayó sin cerrarlos.
    public static let tagPrefix = "termhub-tunnel-"
    public var tag: String { Self.tagPrefix + id.uuidString.lowercased() }

    /// Spec de `-L`/`-R` (`bind:puerto:destino:puerto`) o `-D` (`bind:puerto`). Las IPv6
    /// van entre corchetes; `*` escucha en todas las interfaces.
    public var forwardSpec: String {
        let listen = "\(Self.bracketed(bindAddress)):\(listenPort)"
        guard kind != .dynamic, let targetHost, let targetPort else { return listen }
        return "\(listen):\(Self.bracketed(targetHost)):\(targetPort)"
    }

    var flag: String {
        switch kind {
        case .local: "-L"
        case .remote: "-R"
        case .dynamic: "-D"
        }
    }

    /// argv de `/usr/bin/ssh` (sin el ejecutable): sin shell, así que ningún valor se
    /// interpreta. `-N` sin comando remoto; `ExitOnForwardFailure` para que un puerto que
    /// no se puede abrir termine el proceso en vez de dejar un túnel a medias.
    public func sshArguments(passwordAuth: Bool) throws -> [String] {
        try validate()
        var options = [
            "ExitOnForwardFailure=yes",
            "ServerAliveInterval=15", "ServerAliveCountMax=3",
            // Un host que no responde no deja el túnel "Conectando…" ~75 s.
            "ConnectTimeout=15",
            // Proceso propio: ni usa ni deja una sesión maestra de las pestañas.
            "ControlMaster=no", "ControlPath=none",
            "SendEnv=-TERMHUB_*",
            "Tag=\(tag)",
        ]
        if passwordAuth {
            options += ["BatchMode=no", "NumberOfPasswordPrompts=1", "KbdInteractiveAuthentication=no"]
        } else {
            options.append("BatchMode=yes")
        }
        return ["-N", "-T"] + options.flatMap { ["-o", $0] } + [flag, forwardSpec, "--", hostAlias]
    }

    static func bracketed(_ address: String) -> String {
        address.contains(":") ? "[\(address)]" : address
    }
}
