import Foundation

/// Un host definido en `~/.ssh/config` (bloque `Host <alias>`).
public struct SSHHost: Identifiable, Hashable, Sendable {
    public var id: String { alias }
    public let alias: String
    public var hostName: String?
    public var user: String?
    public var port: Int?

    public init(alias: String, hostName: String? = nil, user: String? = nil, port: Int? = nil) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
    }

    /// Solo caracteres que no requieren escape en un shell: el alias termina dentro
    /// del comando que ejecuta la terminal, así que se rechaza todo lo demás.
    /// `@` queda fuera: `ssh foo@bar` se interpreta como usuario@host, no como alias.
    public var isSafeAlias: Bool {
        !alias.isEmpty && !alias.hasPrefix("-")
            && alias.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// Comando que la superficie de Ghostty ejecuta en la PTY.
    public var sshCommand: String? {
        sshCommand(controlPath: nil)
    }

    /// Con `controlPath`, la sesión abre su propio ControlMaster ahí: un canal lateral
    /// para consultas ocultas (detección del SO) sin volver a autenticar.
    /// Con `remoteCommand` (p. ej. `RemoteShellBootstrap`), ssh lo ejecuta en el servidor
    /// con PTY (`-t`) en lugar de abrir el shell de login directamente.
    public func sshCommand(controlPath: String?, remoteCommand: String? = nil) -> String? {
        guard isSafeAlias else { return nil }
        var parts = ["/usr/bin/ssh"]
        if remoteCommand != nil { parts.append("-t") }
        if let controlPath, Self.isShellSafePath(controlPath) {
            // ControlPersist=no: el master muere con la pestaña aunque el config diga otra cosa.
            parts += ["-o ControlMaster=auto", "-o ControlPersist=no", "-o ControlPath=\(controlPath)"]
        }
        parts += ["--", alias]
        if let remoteCommand { parts.append(Self.singleQuoted(remoteCommand)) }
        return parts.joined(separator: " ")
    }

    /// Envuelve el comando de una pestaña: al salir con `exit` la pestaña se cierra sola;
    /// solo si ssh mismo falla (código 255: no conectó, se cortó) espera Enter para que
    /// el error quede a la vista.
    public static func pausingOnConnectionFailure(_ command: String) -> String {
        let script = command + #"; s=$?; if [ "$s" -eq 255 ]; then "#
            + #"printf '\n\033[2m[La conexión falló o se cortó. Presiona Enter para cerrar.]\033[0m'; read _; fi; exit "$s""#
        return "/bin/sh -c " + singleQuoted(script)
    }

    /// Para comandos de un solo uso (`ssh-copy-id`): siempre espera Enter, para que el
    /// resultado o el error quede a la vista antes de cerrar la pestaña.
    public static func pausingAlways(_ command: String) -> String {
        let script = command + #"; s=$?; printf '\n\033[2m[Terminó con código %s. Presiona Enter para cerrar.]\033[0m' "$s"; "#
            + #"read _; exit "$s""#
        return "/bin/sh -c " + singleQuoted(script)
    }

    /// Un solo argumento para el shell local, sea cual sea su contenido.
    static func singleQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// La ruta va sin comillas en un comando que interpreta el shell.
    static func isShellSafePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
    }
}
