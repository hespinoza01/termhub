import Foundation
import Testing
@testable import TermHubCore

@Suite struct RemoteShellBootstrapTests {
    /// Recursos reales de libghostty-spm tal como los resolvió SwiftPM.
    private var ghosttyResources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/checkouts/libghostty-spm/Sources/GhosttyTerminal/Resources/Ghostty")
    }

    private func decodedFiles(in command: String) -> [String] {
        command.split(separator: " ").filter { $0.count > 200 }.compactMap { token in
            Data(base64Encoded: String(token)).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    @Test func buildsCommandFromRealScriptsReportingLocalhost() throws {
        let command = try #require(RemoteShellBootstrap.command(resources: ghosttyResources))
        #expect(command.hasPrefix("exec /bin/sh -c '"))
        #expect(command.hasSuffix("'"))
        let script = String(command.dropFirst("exec /bin/sh -c '".count).dropLast())
        // Dentro de '…' no puede haber otra comilla simple ni saltos de línea (csh).
        #expect(!script.contains("'"))
        #expect(!script.contains("\n"))
        #expect(script.contains("trap \"rm -rf \\\"$d\\\"\" EXIT HUP INT TERM"))
        #expect(script.contains("zsh) "))
        #expect(script.contains("bash) "))
        #expect(script.contains("*) \"${SHELL:-/bin/sh}\" -l ;; esac"))

        let files = decodedFiles(in: script)
        #expect(files.count == 4)
        #expect(files.contains { $0.contains("file://localhost'\"$(_ghostty_encoded_pwd)") })
        #expect(files.contains { $0.contains("file://localhost%s\\007' \"$(_ghostty_encoded_pwd)\"") })
        #expect(!files.contains { $0.contains("${HOST-}$(_ghostty") || $0.contains("\"${HOSTNAME:-}\" \"$(_ghostty") })
    }

    @Test func missingOrChangedScriptsDisableIntegration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(RemoteShellBootstrap.command(resources: dir) == nil)

        // Un script sin el OSC 7 esperado (libghostty cambió): sin integración.
        for file in RemoteShellBootstrap.zshFiles + RemoteShellBootstrap.bashFiles {
            let url = dir.appendingPathComponent("shell-integration").appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "echo otro".write(to: url, atomically: true, encoding: .utf8)
        }
        #expect(RemoteShellBootstrap.command(resources: dir) == nil)
        #expect(RemoteShellBootstrap.reportingLocalHost("echo otro") == nil)
    }

    @Test func injectionFollowsSSHConfig() {
        #expect(RemoteShellBootstrap.allowsInjection(sshConfigDump: "user root\nhostname 10.0.0.1\nsessiontype default\n"))
        #expect(!RemoteShellBootstrap.allowsInjection(sshConfigDump: "hostname h\nremotecommand tmux attach\n"))
        #expect(!RemoteShellBootstrap.allowsInjection(sshConfigDump: "hostname h\nsessiontype none\n"))
        #expect(!RemoteShellBootstrap.allowsInjection(sshConfigDump: ""))
    }

    @Test func sshCommandWithRemoteCommand() {
        let host = SSHHost(alias: "web")
        #expect(host.sshCommand(controlPath: "/tmp/s/ab", remoteCommand: "echo 'hi'")
            == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -t -o ControlMaster=auto -o ControlPersist=no -o ControlPath=/tmp/s/ab -- web 'echo '\\''hi'\\'''")
        // Ruta insegura: sin ControlPath, pero el comando remoto sigue.
        #expect(host.sshCommand(controlPath: "/tmp/a b", remoteCommand: "x") == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -t -- web 'x'")
        #expect(host.sshCommand(controlPath: nil) == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- web")
        #expect(SSHHost(alias: "-oProxyCommand=x").sshCommand(controlPath: nil, remoteCommand: "x") == nil)
    }

    @Test func singleQuotedSurvivesShell() throws {
        let text = "a 'b' $HOME \"c\" \\ `d`"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s \(SSHHost.singleQuoted(text))"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == text)
    }
}
