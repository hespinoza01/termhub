import Foundation

/// Nombres para crear, duplicar y pegar archivos.
public enum FileNaming {
    /// Primer nombre libre para una copia: `a.txt` → `a copia.txt` → `a copia 2.txt`.
    /// En carpetas y en archivos sin extensión (`.env`, `Makefile`) se agrega al final.
    public static func copyName(for name: String, isDirectory: Bool, existing: Set<String>) -> String {
        var base = name, ext = ""
        if !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex {
            base = String(name[..<dot])
            ext = String(name[dot...])
        }
        var candidate = "\(base) copia\(ext)"
        var number = 2
        while existing.contains(candidate) {
            candidate = "\(base) copia \(number)\(ext)"
            number += 1
        }
        return candidate
    }
}

extension FilePaths {
    /// Nombre de un solo componente: no vacío, sin `/`, sin `.`/`..` ni caracteres de control.
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed != "." && trimmed != ".." && !name.contains("/")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// `/`, el home o una carpeta que lo contiene (p. ej. `/Users`): no se borran desde la app.
    public static func isProtectedFromDeletion(_ path: String, home: String) -> Bool {
        let path = normalized(path), home = normalized(home)
        return path == "/" || path.isEmpty || path == home || home.hasPrefix(path + "/")
    }
}
