import Foundation

/// Destino escrito a mano en la barra "ssh usuario@host[:puerto]".
public struct QuickConnectTarget: Equatable, Sendable {
    public let user: String?
    public let host: String
    public let port: Int?

    /// Acepta `host`, `usuario@host`, `host:puerto`, `usuario@host:puerto`,
    /// con o sin un `ssh ` delante. Todo lo demás se rechaza: el resultado termina
    /// dentro del comando que ejecuta la PTY.
    public init?(_ input: String) {
        var text = input.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("ssh ") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }

        var user: String?
        if let at = text.lastIndex(of: "@") {
            user = String(text[..<at])
            text = String(text[text.index(after: at)...])
        }

        var port: Int?
        let pieces = text.split(separator: ":", omittingEmptySubsequences: false)
        if pieces.count == 2 {
            guard let value = Int(pieces[1]), (1...65535).contains(value) else { return nil }
            port = value
            text = String(pieces[0])
        } else if pieces.count > 2 {
            return nil  // IPv6 sin corchetes: ambiguo, no soportado aún
        }

        guard Self.isValid(text, extra: ".-"), !text.hasPrefix("-") else { return nil }
        if let user {
            guard Self.isValid(user, extra: "._-"), !user.hasPrefix("-") else { return nil }
        }
        self.user = user
        self.host = text
        self.port = port
    }

    private static func isValid(_ value: String, extra: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }

    public var destination: String { user.map { "\($0)@\(host)" } ?? host }

    public var sshCommand: String {
        let portFlag = port.map { "-p \($0) " } ?? ""
        // El token de cierre de la pestaña nunca viaja al servidor, aunque el config tenga `SendEnv *`.
        return "/usr/bin/ssh -o SendEnv=-\(SSHHost.closeTokenVariable) \(portFlag)-- \(destination)"
    }
}

/// Qué abrir con lo escrito en la barra: un alias exacto de `~/.ssh/config`
/// o un destino manual. Nunca adivina a partir del filtro de búsqueda.
public enum QuickConnectResolution: Equatable, Sendable {
    case alias(String)
    case target(QuickConnectTarget)

    public static func resolve(_ input: String, aliases: [String]) -> QuickConnectResolution? {
        let text = input.trimmingCharacters(in: .whitespaces)
        if aliases.contains(text) { return .alias(text) }
        return QuickConnectTarget(text).map(QuickConnectResolution.target)
    }
}
