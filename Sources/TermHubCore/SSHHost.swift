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
    public func sshCommand(controlPath: String?) -> String? {
        guard isSafeAlias else { return nil }
        guard let controlPath, Self.isShellSafePath(controlPath) else { return "/usr/bin/ssh -- \(alias)" }
        // ControlPersist=no: el master muere con la pestaña aunque el config diga otra cosa.
        return "/usr/bin/ssh -o ControlMaster=auto -o ControlPersist=no -o ControlPath=\(controlPath) -- \(alias)"
    }

    /// La ruta va sin comillas en un comando que interpreta el shell.
    static func isShellSafePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
    }
}
