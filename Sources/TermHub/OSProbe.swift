import Foundation
import TermHubCore

/// Detecta el SO del servidor por el ControlMaster de la sesión: reutiliza la
/// conexión ya autenticada, sin volver a pedir la llave ni ensuciar la terminal.
enum OSProbe {
    static func detect(alias: String, controlPath: String) async -> HostOS? {
        // El socket aparece cuando ssh termina de autenticar (aprobación en Bitwarden incluida).
        for _ in 0..<120 where !FileManager.default.fileExists(atPath: controlPath) {
            try? await Task.sleep(for: .seconds(1))
        }
        guard FileManager.default.fileExists(atPath: controlPath) else { return nil }
        let output = await run([
            "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)", "-o", "BatchMode=yes",
            "-T", "--", alias, HostOS.probeCommand,
        ])
        return output.flatMap(HostOS.detect(fromProbeOutput:))
    }

    /// Ejecuta ssh sin shell intermedio; se corta a los 10 s.
    private static func run(_ arguments: [String]) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(data: data, encoding: .utf8))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
