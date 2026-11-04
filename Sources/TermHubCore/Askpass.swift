import Foundation

/// Lógica del modo `--askpass` de TermHub (`SSH_ASKPASS`). Con
/// `SSH_ASKPASS_REQUIRE=force` ssh manda aquí todos sus prompts, no solo la
/// contraseña: también la confirmación de huellas y los códigos OTP.
public enum Askpass {
    /// Variables que `SessionStore` pone en la pestaña de un host con contraseña.
    public static let hostVariable = "TERMHUB_ASKPASS_HOST"
    public static let argument = "--askpass"

    public enum Prompt: Equatable, Sendable {
        /// Contraseña de la cuenta: la del Keychain.
        case password
        /// Pregunta de sí/no (huella nueva, confirmar uso de una llave).
        case confirmation
        /// Passphrase, OTP u otra cosa que solo sabe el usuario.
        case other
    }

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

    /// La contraseña guardada se entrega una vez por proceso `ssh` (el padre del
    /// askpass). Si el servidor la rechaza y ssh vuelve a preguntar, se le pide al
    /// usuario en vez de repetir en bucle una contraseña equivocada.
    ///
    /// Marca en `directory/termhub-askpass-<pid>` (0600). Una marca de más de 10
    /// minutos es de otro proceso que reutilizó el PID y no cuenta.
    public static func consumeStoredPasswordAttempt(parent: pid_t, directory: URL, now: Date = Date()) -> Bool {
        let marker = directory.appendingPathComponent("termhub-askpass-\(parent)")
        let fm = FileManager.default
        if let modified = (try? fm.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < 600 {
            return false
        }
        try? fm.removeItem(at: marker)
        return fm.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
}
