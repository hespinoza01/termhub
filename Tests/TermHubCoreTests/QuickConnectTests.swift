import Testing
@testable import TermHubCore

@Suite struct QuickConnectTests {
    @Test func parsesValidForms() {
        #expect(QuickConnectTarget("10.0.0.5")?.sshCommand == "/usr/bin/ssh -- 10.0.0.5")
        #expect(QuickConnectTarget("root@srv.example.com")?.sshCommand == "/usr/bin/ssh -- root@srv.example.com")
        #expect(QuickConnectTarget("ssh deploy@1.2.3.4:2222")?.sshCommand == "/usr/bin/ssh -p 2222 -- deploy@1.2.3.4")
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
