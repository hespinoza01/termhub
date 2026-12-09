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
        // El token de cierre de la pestaña nunca viaja al servidor, aunque el config tenga `SendEnv *`.
        var parts = ["/usr/bin/ssh", "-o SendEnv=-\(Self.closeTokenVariable)"]
        if remoteCommand != nil { parts.append("-t") }
        if let controlPath, Self.isShellSafePath(controlPath) {
            // ControlPersist=no: el master muere con la pestaña aunque el config diga otra cosa.
            parts += ["-o ControlMaster=auto", "-o ControlPersist=no", "-o ControlPath=\(controlPath)"]
        }
        parts += ["--", alias]
        if let remoteCommand { parts.append(Self.singleQuoted(remoteCommand)) }
        return parts.joined(separator: " ")
    }

    /// Variable con el token de la pestaña: el aviso de cierre solo cuenta si lo trae.
    public static let closeTokenVariable = "TERMHUB_TAB_TOKEN"
    /// Título de la notificación OSC 777 con la que el envoltorio pide cerrar la pestaña.
    public static let closeNotificationTitle = "termhub-exit"

    /// Envuelve el comando de una pestaña. Ghostty siempre espera una tecla cuando la
    /// pestaña corre un comando, así que al salir bien el envoltorio avisa a TermHub
    /// (OSC 777 con el token de la pestaña) y la app la cierra. Si ssh mismo falla
    /// (código 255: no conectó, se cortó) antes espera Enter para que el error quede a la vista.
    /// El aviso lleva `<token>:<código de salida>`.
    public static func pausingOnConnectionFailure(_ command: String) -> String {
        let script = command + #"; s=$?; if [ "$s" -eq 255 ]; then "#
            + #"printf '\n\033[2m[La conexión falló o se cortó. Presiona Enter para cerrar.]\033[0m'; read _; fi; "#
            + #"printf '\033]777;notify;\#(closeNotificationTitle);%s:%s\a' "$\#(closeTokenVariable)" "$s"; exit "$s""#
        return "/bin/sh -c " + singleQuoted(script)
    }

    /// Código de salida del aviso de cierre de la pestaña con `token`; `nil` si es de otra.
    public static func exitCode(fromCloseNotification body: String, token: String) -> Int32? {
        guard body.hasPrefix(token + ":") else { return nil }
        return Int32(body.dropFirst(token.count + 1))
    }

    /// Para comandos de un solo uso (`ssh-copy-id`): siempre espera Enter, para que el
    /// resultado o el error quede a la vista antes de cerrar la pestaña.
    public static func pausingAlways(_ command: String) -> String {
        let script = command + #"; s=$?; printf '\n\033[2m[Terminó con código %s. Presiona Enter para cerrar.]\033[0m' "$s"; "#
            + #"read _; printf '\033]777;notify;\#(closeNotificationTitle);%s:%s\a' "$\#(closeTokenVariable)" "$s"; exit "$s""#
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
