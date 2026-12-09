import Foundation
import Testing
@testable import TermHubCore

@Suite struct QuickConnectTests {
    @Test func parsesValidForms() {
        #expect(QuickConnectTarget("10.0.0.5")?.sshCommand == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- 10.0.0.5")
        #expect(QuickConnectTarget("root@srv.example.com")?.sshCommand == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- root@srv.example.com")
        #expect(QuickConnectTarget("ssh deploy@1.2.3.4:2222")?.sshCommand == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -p 2222 -- deploy@1.2.3.4")
        #expect(QuickConnectTarget("  host:22  ")?.port == 22)
    }

    @Test(arguments: [
        "", "ssh -p 22 h", "-oProxyCommand=x", "root@-evil", "-u@host", "a b", "host;id",
        "$(id)@h", "h:0", "h:70000", "h:abc", "::1", "us`er`@h", "h|sh",
    ])
    func rejectsUnsafeOrInvalid(_ input: String) {
        #expect(QuickConnectTarget(input) == nil)
    }
}

@Suite struct QuickConnectResolutionTests {
    let aliases = ["pcsnu-core", "pcsnu-web"]

    @Test func exactAliasWins() {
        #expect(QuickConnectResolution.resolve(" pcsnu-core ", aliases: aliases) == .alias("pcsnu-core"))
    }

    @Test func partialTextIsNeverAnAlias() {
        // Antes, si el filtro dejaba un solo host visible, "pcsnu-c" abría ese host.
        #expect(QuickConnectResolution.resolve("pcsnu-c", aliases: aliases) == .target(QuickConnectTarget("pcsnu-c")!))
    }

    @Test func manualDestination() {
        #expect(QuickConnectResolution.resolve("root@10.0.0.5:2222", aliases: aliases) == .target(QuickConnectTarget("root@10.0.0.5:2222")!))
    }

    @Test func invalidInput() {
        #expect(QuickConnectResolution.resolve("host;id", aliases: aliases) == nil)
    }
}

@Suite struct PausingCommandTests {
    private func run(_ command: String) async throws -> (Int32, String) {
        let wrapped = SSHHost.pausingOnConnectionFailure(command)
        let result = try await RemoteFileSystem.execute("/usr/bin/env", arguments: ["TERMHUB_TAB_TOKEN=tok", "/bin/sh", "-c", wrapped],
                                                        input: Data("\n".utf8))
        return (result.status, String(decoding: result.stdout, as: UTF8.self))
    }

    /// `exit` normal o con código del shell remoto: sale sin esperar; 255 (fallo de ssh) avisa.
    @Test func pausesOnlyWhenSSHFails() async throws {
        // Salida normal: solo el aviso de cierre con el token de la pestaña.
        #expect(try await run("true") == (0, "\u{1B}]777;notify;termhub-exit;tok:0\u{07}"))
        #expect(try await run("(exit 3)").0 == 3)
        #expect(try await run("(exit 3)").1 == "\u{1B}]777;notify;termhub-exit;tok:3\u{07}")
        #expect(SSHHost.exitCode(fromCloseNotification: "tok:3", token: "tok") == 3)
        #expect(SSHHost.exitCode(fromCloseNotification: "otro:3", token: "tok") == nil)
        #expect(SSHHost.exitCode(fromCloseNotification: "tok", token: "tok") == nil)
        let failed = try await run("(exit 255)")
        #expect(failed.0 == 255)
        #expect(failed.1.contains("La conexión falló"))
        // Comillas del comando interno (p. ej. el bootstrap remoto) se conservan.
        #expect(try await run("echo 'a b' \"c\"").1.hasPrefix("a b c\n"))
    }

    @Test func oneShotCommandsAlwaysPause() async throws {
        let result = try await RemoteFileSystem.execute("/bin/sh", arguments: ["-c", SSHHost.pausingAlways("(exit 4)")],
                                                        input: Data("\n".utf8))
        #expect(result.status == 4)
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("Terminó con código 4"))
    }
}
