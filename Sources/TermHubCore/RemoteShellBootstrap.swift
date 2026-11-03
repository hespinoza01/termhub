import Foundation

/// Comando remoto que carga la integración de shell de libghostty (MIT) en el
/// servidor sin instalar nada: OSC 7 (cwd) y OSC 133 (inicio/fin de comando).
///
/// Los scripts viajan en base64 dentro del propio comando y se escriben a un
/// directorio temporal que se borra al salir, también si se cae la conexión.
/// zsh y bash reciben la integración; cualquier otro shell abre normal.
public enum RemoteShellBootstrap {
    /// Archivos de `shell-integration/` que se copian, por shell.
    static let zshFiles = ["zsh/.zshenv", "zsh/ghostty-integration"]
    static let bashFiles = ["bash/bash-preexec.sh", "bash/ghostty.bash"]

    /// `resources` es `GHOSTTY_RESOURCES_DIR` (contiene `shell-integration/`).
    /// `nil` si falta algún script: se conecta sin integración.
    public static func command(resources: URL) -> String? {
        let base = resources.appendingPathComponent("shell-integration")
        var encoded: [String: String] = [:]
        for file in zshFiles + bashFiles {
            guard var text = try? String(contentsOf: base.appendingPathComponent(file), encoding: .utf8) else { return nil }
            if file.hasSuffix("ghostty-integration") || file.hasSuffix("ghostty.bash") {
                // Si libghostty cambió el script y el reemplazo no aplica, el cwd no llegaría:
                // mejor conectar sin integración que con una a medias.
                guard let rewritten = reportingLocalHost(text) else { return nil }
                text = rewritten
            }
            encoded[file] = Data(text.utf8).base64EncodedString()
        }
        return command(encoded: encoded)
    }

    /// Ghostty descarta un OSC 7 cuyo host no es esta Mac. La copia remota lo reporta
    /// como `localhost`: la app ya sabe que la sesión es remota y lee la ruta como tal.
    /// `nil` si el script no trae el OSC 7 esperado (zsh o bash).
    static func reportingLocalHost(_ script: String) -> String? {
        let rewritten = script
            .replacingOccurrences(of: "file://'\"${HOST-}", with: "file://localhost'\"")
            .replacingOccurrences(of: "file://%s%s\\007' \"${HOSTNAME:-}\"", with: "file://localhost%s\\007'")
        return rewritten == script ? nil : rewritten
    }

    /// La integración reemplaza al shell de login: no se usa si el host ya define
    /// qué ejecutar (`RemoteCommand`) o no abre una sesión de shell (`SessionType`).
    /// `dump` es la salida de `ssh -G <alias>`.
    static func allowsInjection(sshConfigDump dump: String) -> Bool {
        var allowed = false
        for line in dump.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts.first?.lowercased() {
            case "remotecommand": return false
            case "sessiontype": if parts.count > 1, parts[1] != "default" { return false }
            case "hostname": allowed = true
            default: break
            }
        }
        // Sin `hostname` la salida no es de `ssh -G`: mejor no inyectar.
        return allowed
    }

    /// Lee `ssh -G` del alias (sin red) y decide; cualquier fallo → sin integración.
    /// Se corta a los 3 s: un `Match exec` lento no debe retrasar la conexión.
    public static func allowsInjection(alias: String) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-G", "--", alias]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if process.isRunning { process.terminate() }
            }
            // Leer hasta EOF antes de esperar: una salida grande no bloquea el pipe.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return false }
            return allowsInjection(sshConfigDump: String(data: data, encoding: .utf8) ?? "")
        }.value
    }

    /// `encoded`: ruta relativa (`zsh/.zshenv`) → contenido en base64.
    static func command(encoded: [String: String]) -> String {
        func write(_ file: String) -> String {
            let name = file.split(separator: "/").last.map(String.init) ?? file
            return "printf %s \(encoded[file] ?? "") | base64 -d > \"$d/\(name)\""
        }
        // Si no se pudieron escribir los scripts, shell normal en vez de uno sin sus rc.
        func writeAll(_ files: [String]) -> String {
            "{ " + files.map(write).joined(separator: " && ") + "; } || exec \"$SHELL\" -l"
        }
        // Sin comillas simples ni saltos de línea: todo va dentro de '…' para `sh -c`,
        // y csh no acepta saltos de línea dentro de comillas.
        let zsh = [
            writeAll(zshFiles),
            // Si el usuario tenía ZDOTDIR, la integración lo restaura antes de leer sus rc.
            "if [ -n \"${ZDOTDIR+x}\" ]; then export GHOSTTY_ZSH_ZDOTDIR=\"$ZDOTDIR\"; fi",
            "ZDOTDIR=\"$d\" \"$SHELL\" -il",
        ].joined(separator: "; ")
        let bash = [
            writeAll(bashFiles),
            // Contrato de inyección de ghostty.bash: sale de POSIX y lee los rc de un login.
            "GHOSTTY_BASH_INJECT=1 ENV=\"$d/ghostty.bash\" \"$SHELL\" --posix -il",
        ].joined(separator: "; ")
        let script = [
            "d=$(mktemp -d \"${TMPDIR:-/tmp}/termhub.XXXXXX\") || exec \"${SHELL:-/bin/sh}\" -l",
            "trap \"rm -rf \\\"$d\\\"\" EXIT HUP INT TERM",
            "case \"${SHELL##*/}\" in zsh) \(zsh) ;; bash) \(bash) ;; *) \"${SHELL:-/bin/sh}\" -l ;; esac",
        ].joined(separator: "; ")
        // `exec /bin/sh -c '…'` funciona aunque el shell de login sea fish o csh.
        return "exec /bin/sh -c '\(script)'"
    }
}
