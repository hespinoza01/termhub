import Darwin
import Foundation
#if canImport(Security)
import Security
#endif

/// Quién le pide una firma al agente. Las conexiones que abre la propia TermHub
/// (pestañas de ssh, "Probar conexión", `ssh-copy-id`) son el `ssh` de Apple corriendo
/// como hijo de la app: para esas no se pregunta. Un `ssh` lanzado desde otra terminal
/// o app, cualquier otro programa, o una firma pedida por un reenvío (`ssh -A`) sí pregunta.
public enum PeerTrust {
    /// Requisito de firma del `/usr/bin/ssh` del sistema.
    static let sshRequirement = #"identifier "com.apple.ssh" and anchor apple"#

    /// `true` si el proceso del audit token (tomado al conectarse) sigue siendo ese mismo
    /// proceso, es el ssh firmado por Apple y desciende de `ancestor` (por defecto, esta app).
    /// Validar con el token y no con el pid evita que un proceso conecte, escriba su
    /// pedido y luego haga `exec` del ssh para heredar la confianza.
    public static func isAppSSH(auditToken: Data?, ancestor: pid_t = getpid()) -> Bool {
        guard let auditToken, auditToken.count == MemoryLayout<audit_token_t>.size,
              isAppleSSH(auditToken: auditToken) else { return false }
        return isDescendant(pid(of: auditToken), of: ancestor)
    }

    /// pid dentro del audit token (`audit_token_to_pid`: `val[5]`).
    static func pid(of auditToken: Data) -> pid_t {
        auditToken.withUnsafeBytes { pid_t(bitPattern: $0.loadUnaligned(fromByteOffset: 5 * 4, as: UInt32.self)) }
    }

    static func isAppleSSH(auditToken: Data) -> Bool {
        #if canImport(Security)
        var code: SecCode?
        // Con un token viejo (el proceso hizo exec o murió) esto falla: el pidversion no coincide.
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: auditToken] as CFDictionary, [], &code)
                == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(sshRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        #else
        return false
        #endif
    }

    public static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool {
        var current = pid
        // Profundidad acotada: launchd (1) es la raíz.
        for _ in 0..<64 {
            guard current > 1, let parent = parentPID(current) else { return false }
            if parent == ancestor { return true }
            current = parent
        }
        return false
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == pid else { return nil }
        return info.kp_eproc.e_ppid
    }
}
