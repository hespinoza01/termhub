import Foundation

/// Lógica del modo `--askpass` de TermHub (`SSH_ASKPASS`). Con
/// `SSH_ASKPASS_REQUIRE=force` ssh manda aquí todos sus prompts, no solo la
/// contraseña: también la confirmación de huellas y los códigos OTP.
public enum Askpass {
    /// Variables que `SessionStore` pone en la pestaña de un host con contraseña: el
    /// alias (cuenta del Keychain) y el `HostName` al que va dirigida.
    public static let hostVariable = "TERMHUB_ASKPASS_HOST"
    public static let hostNameVariable = "TERMHUB_ASKPASS_HOSTNAME"
    /// Usuario del host, si TermHub lo conoce (si no, el que ssh resuelva).
    public static let userVariable = "TERMHUB_ASKPASS_USER"

    public enum Prompt: Equatable, Sendable {
        /// Contraseña de la cuenta: la del Keychain.
        case password
        /// Pregunta de sí/no (huella nueva, confirmar uso de una llave).
        case confirmation
        /// Passphrase, OTP u otra cosa que solo sabe el usuario.
        case other
    }

    /// `SSH_ASKPASS_PROMPT` (OpenSSH ≥ 8.9): `confirm` se responde solo con el código de
    /// salida (0 = sí) y `none` es un aviso sin respuesta (p. ej. tocar la llave de seguridad).
    public enum Kind: String, Sendable { case confirm, notice = "none" }
    public static let kindVariable = "SSH_ASKPASS_PROMPT"

    public static func classify(_ prompt: String) -> Prompt {
        let text = prompt.lowercased()
        if text.contains("yes/no") || text.hasPrefix("allow use of key") { return .confirmation }
        if text.contains("passphrase") || text.contains("new password") || text.contains("verification code") {
            return .other
        }
        if text.contains("password") { return .password }
        // "Allow use of key …?" y similares.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") { return .confirmation }
        return .other
    }

    /// La contraseña guardada solo responde a los dos prompts exactos que arma ssh,
    /// con el usuario y el host de este alias:
    /// - `usuario@host's password: ` (método password);
    /// - `(usuario@host) Password: ` (keyboard-interactive, cuyo texto tras el
    ///   prefijo lo pone el servidor: solo se acepta un `Password:` pelado).
    /// Cualquier otra cosa (un salto de `ProxyJump`, otro host, "PIN", OTP) va al usuario.
    public static func isStoredPasswordPrompt(_ prompt: String, user: String?, hostName: String) -> Bool {
        guard !hostName.isEmpty else { return false }
        // ssh pasa el HostName a minúsculas; el usuario no (`Root` y `root` son cuentas distintas).
        var text = Substring(prompt)
        let interactive = text.hasPrefix("(")
        if interactive { text.removeFirst() }
        guard let at = text.firstIndex(of: "@") else { return false }
        let promptUser = text[..<at]
        if let user {
            guard promptUser == user else { return false }
        } else if promptUser.isEmpty || promptUser.contains(where: { $0 == " " || $0 == "(" || $0 == ")" }) {
            return false
        }
        let rest = text[text.index(after: at)...].lowercased()
        let host = hostName.lowercased()
        return interactive ? rest == "\(host)) password: " : rest == "\(host)'s password: "
    }

    /// La contraseña guardada se entrega una vez por proceso `ssh` (el padre del
    /// askpass). Si el servidor la rechaza y ssh vuelve a preguntar, se le pide al
    /// usuario en vez de repetir en bucle una contraseña equivocada.
    ///
    /// Marca en `directory/termhub-askpass-<pid>`, creada con `O_EXCL|O_NOFOLLOW`
    /// (sin carrera entre comprobar y crear, sin seguir un enlace plantado). Una marca
    /// de más de 10 minutos es de otro proceso que reutilizó el PID y se reemplaza.
    /// `directory` debe ser del usuario: el temporal por usuario de macOS
    /// (`/var/folders/…/T`, 0700), nunca `/tmp`.
    public static func consumeStoredPasswordAttempt(parent: pid_t, directory: URL, now: Date = Date()) -> Bool {
        let marker = directory.appendingPathComponent("termhub-askpass-\(parent)").path
        for _ in 0..<2 {
            let fd = open(marker, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                close(fd)
                return true
            }
            guard errno == EEXIST else { return false }
            var info = stat()
            guard lstat(marker, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
                  now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) >= 600 else { return false }
            unlink(marker)
        }
        return false
    }
}
