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
    ///
    /// Un nombre con caracteres de control (p. ej. un salto de línea en un archivo del
    /// servidor) ejecutaría lo que sigue al pegarse: va como `$'…'` con escapes octales.
    public static func escape(_ string: String) -> String {
        if string.unicodeScalars.contains(where: isControl) { return ansiCQuoted(string) }
        var result = String.UnicodeScalarView()
        for scalar in string.unicodeScalars {
            if escapedCharacters.contains(scalar) { result.append("\\") }
            result.append(scalar)
        }
        return String(result)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

    /// `$'…'` (bash, zsh, ksh): todo byte de control o especial dentro de las comillas va en octal.
    private static func ansiCQuoted(_ string: String) -> String {
        var bytes = Array("$'".utf8)
        for byte in string.utf8 {
            if byte < 0x20 || byte == 0x7F || byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\\") {
                bytes += Array(("\\" + String(byte, radix: 8).leftPadded(to: 3)).utf8)
            } else {
                // Los bytes de un carácter multibyte se copian tal cual y se decodifican juntos.
                bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "'"))
        return String(decoding: bytes, as: UTF8.self)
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
        guard !parts.isEmpty else { return "." }
        let joined = parts.joined(separator: "/")
        // `-rf` se leería como opción y `~x` se expandiría: `./` los deja como ruta.
        return joined.hasPrefix("-") || joined.hasPrefix("~") ? "./" + joined : joined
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

    /// Componentes sin vacíos ni `.`; `..` se resuelve contra el anterior de forma
    /// léxica (sin seguir enlaces) y nunca sale de la raíz.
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

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
