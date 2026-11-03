import Foundation

/// Escapes de rutas para pegarlas en un prompt interactivo.
public enum ShellEscape {
    /// Mismo conjunto que `Shell.escape` de Ghostty (y `TerminalShellEscape` de
    /// libghostty-spm, que es internal): una ruta arrastrada a TermHub se lee igual
    /// que una soltada en Ghostty.
    private static let escapedCharacters: Set<Unicode.Scalar> = [
        "\\", " ", "(", ")", "[", "]", "{", "}", "<", ">", "\"", "'", "`",
        "!", "#", "$", "&", ";", "|", "*", "?", "\t",
    ]

    /// Escapa con `\` cada carácter que el shell interpretaría. Trabaja por escalares:
    /// un acento combinado tras un espacio no esconde el espacio.
    public static func escape(_ string: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in string.unicodeScalars {
            if escapedCharacters.contains(scalar) { result.append("\\") }
            result.append(scalar)
        }
        return String(result)
    }

    /// Varias rutas separadas por espacio, como al soltar varios archivos.
    public static func escape(paths: [String]) -> String {
        paths.map(escape).joined(separator: " ")
    }
}

/// Cálculos de rutas POSIX (locales o del servidor), sin tocar el disco.
public enum FilePaths {
    /// `path` relativo a `base` (normalmente el cwd de la terminal). Si no está debajo
    /// de `base`, sube con `..`; con raíces distintas devuelve la absoluta.
    public static func relative(_ path: String, to base: String) -> String {
        let target = components(path)
        let from = components(base)
        guard path.hasPrefix("/"), base.hasPrefix("/") else { return path }
        var common = 0
        while common < target.count, common < from.count, target[common] == from[common] { common += 1 }
        let ups = Array(repeating: "..", count: from.count - common)
        let rest = Array(target[common...])
        let parts = ups + rest
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    /// Une `name` a `directory` sin duplicar la barra.
    public static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    /// Directorio padre; la raíz es su propio padre.
    public static func parent(_ path: String) -> String {
        let parts = components(path)
        return parts.count <= 1 ? "/" : "/" + parts.dropLast().joined(separator: "/")
    }

    /// Componentes sin vacíos ni `.`; `..` se resuelve contra el anterior.
    public static func components(_ path: String) -> [String] {
        var result: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !result.isEmpty { result.removeLast() }
            default: result.append(String(part))
            }
        }
        return result
    }

    /// Ruta absoluta normalizada.
    public static func normalized(_ path: String) -> String {
        "/" + components(path).joined(separator: "/")
    }
}
