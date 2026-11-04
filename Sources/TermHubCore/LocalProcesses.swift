import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Directorios de trabajo reales de los procesos hijos de la app (los shells de
/// las pestañas locales, vía `login`).
///
/// OSC 7 lo puede imprimir cualquier cosa que llegue a la PTY (un `ssh` anidado,
/// un `cat` de un archivo), no solo el shell. Una ruta reportada solo se sigue si
/// algún shell propio está de verdad ahí.
public enum LocalProcesses {
    /// cwd físico de cada descendiente de `root` (sin incluir a `root`).
    public static func workingDirectories(descendantsOf root: pid_t = getpid()) -> Set<String> {
        #if canImport(Darwin)
        var result = Set<String>()
        var pending = children(of: root)
        var seen = Set<pid_t>()
        while let pid = pending.popLast(), seen.insert(pid).inserted {
            if let cwd = workingDirectory(of: pid) { result.insert(cwd) }
            pending += children(of: pid)
        }
        return result
        #else
        return []
        #endif
    }

    /// `path` (lo que dijo OSC 7) coincide con alguno de `directories` (cwd físicos).
    /// Sin tocar el disco: resolver `path` ya haría el lookup que se quiere evitar
    /// (automount de `/net/<host>`, avisos de permisos). `/tmp`, `/var` y `/etc`
    /// son firmlinks a `/private/…`; otros enlaces no se siguen.
    /// Compara en NFC: el kernel devuelve el nombre como está en disco y el shell
    /// como se tecleó.
    public static func matches(_ path: String, anyOf directories: Set<String>) -> Bool {
        let path = FilePaths.normalized(path).precomposedStringWithCanonicalMapping
        let directories = Set(directories.map(\.precomposedStringWithCanonicalMapping))
        return directories.contains(path) || directories.contains("/private" + path)
    }

    #if canImport(Darwin)
    private static func children(of pid: pid_t) -> [pid_t] {
        let count = proc_listchildpids(pid, nil, 0)
        guard count > 0 else { return [] }
        // Margen por si nacen hijos entre las dos llamadas.
        var buffer = [pid_t](repeating: 0, count: Int(count) + 16)
        let filled = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        return Array(buffer.prefix(Int(filled)))
    }

    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        // Falla para procesos de otro usuario (`login` corre como root): no importa.
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }
    #endif
}
