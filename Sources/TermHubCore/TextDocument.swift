import Foundation

/// Un archivo de texto abierto en el editor interno: ver y hacer ediciones rápidas.
public struct TextDocument: Equatable, Sendable {
    /// Más grande que esto se abre con otra app: el editor no es para logs gigantes.
    public static let sizeLimit: Int64 = 5 * 1024 * 1024

    public enum Encoding: Equatable, Sendable {
        case utf8
        /// Fallback para archivos viejos que no son UTF-8 válido.
        case latin1
    }

    public enum OpenError: Error, Equatable {
        case binary
    }

    public enum SaveError: Error, Equatable {
        /// El texto tiene caracteres que Latin-1 no representa.
        case notRepresentable
    }

    public let path: String
    public let encoding: Encoding
    /// Bytes tal como estaban en disco al abrir o tras el último guardado: con ellos
    /// se detecta si otro proceso cambió el archivo.
    public private(set) var original: Data
    public var text: String
    private var savedText: String

    public var name: String { (path as NSString).lastPathComponent }
    public var isDirty: Bool { text != savedText }

    /// Decodifica `data`. Un NUL en los primeros 8 KB indica binario.
    public init(path: String, data: Data) throws(OpenError) {
        if data.prefix(8192).contains(0) { throw .binary }
        self.path = path
        original = data
        if let text = String(data: data, encoding: .utf8) {
            encoding = .utf8
            self.text = text
        } else {
            encoding = .latin1
            // Latin-1 decodifica cualquier secuencia de bytes: cada byte es un carácter.
            self.text = String(data.map { Character(Unicode.Scalar($0)) })
        }
        savedText = text
    }

    /// Bytes del texto actual en el encoding original.
    public func encoded() throws(SaveError) -> Data {
        switch encoding {
        case .utf8: return Data(text.utf8)
        case .latin1:
            guard let data = text.data(using: .isoLatin1) else { throw .notRepresentable }
            return data
        }
    }

    /// Tras guardar `data` (lo que devolvió `encoded()`).
    public mutating func markSaved(_ data: Data) {
        original = data
        savedText = text
    }

    /// Nombre de lenguaje (`tsName` de tree-sitter) para archivos que no se reconocen
    /// por extensión: dotfiles de shell, `Dockerfile.dev`, `.env`. `nil` = detección normal.
    public static func languageHint(forFileNamed name: String) -> String? {
        let lower = name.lowercased()
        let shell: Set = [".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".bashrc", ".bash_profile",
                          ".bash_login", ".bash_logout", ".profile", ".bash_aliases", ".env", ".envrc"]
        if shell.contains(lower) || lower.hasPrefix(".env.") || lower.hasSuffix(".zsh") || lower.hasSuffix(".env") {
            return "bash"
        }
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") || lower.hasSuffix(".dockerfile") {
            return "dockerfile"
        }
        if lower == "go.mod" { return "gomod" }
        return nil
    }
}
