import Foundation
import Testing
@testable import TermHubCore

@Suite struct ConnectionTestTests {
    private let host = ManagedHost(alias: "prueba-ct", hostName: "10.0.0.9", user: "deploy", port: 2222,
                                   useBitwardenAgent: false, identityFile: "~/.ssh/termhub-x.pub", identitiesOnly: true,
                                   useTermHubAgent: true)

    /// ssh acepta el archivo temporal y los valores del formulario ganan a los de ~/.ssh/config.
    @Test func configParsesAndFormWins() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let userConfig = dir.appendingPathComponent("config")
        try Data("Host prueba-ct\n  HostName 192.168.1.1\n  Port 22\n  ProxyJump bastion\n".utf8).write(to: userConfig)
        let file = dir.appendingPathComponent("test.conf")
        try Data(ConnectionTest.configText(for: host, userConfig: userConfig).utf8).write(to: file)

        let args = ConnectionTest.arguments(for: host, configFile: file, acceptNewHostKey: false)
        let resolved = try await RemoteFileSystem.execute("/usr/bin/ssh", arguments: ["-G"] + args.dropLast(), input: Data())
        let text = String(decoding: resolved.stdout, as: UTF8.self)
        #expect(resolved.status == 0, "\(String(decoding: resolved.stderr, as: UTF8.self))")
        #expect(text.contains("hostname 10.0.0.9\n"))
        #expect(text.contains("port 2222\n"))
        #expect(text.contains("user deploy\n"))
        #expect(text.contains("proxyjump bastion\n")) // lo que TermHub no maneja sigue viniendo del config
        #expect(text.contains("identityagent ~/.termhub/agent.sock\n") || text.contains("/.termhub/agent.sock\n"))
        #expect(text.contains("batchmode yes\n"))
        #expect(text.contains("stricthostkeychecking true\n") || text.contains("stricthostkeychecking yes\n"))
        #expect(text.contains("controlmaster false\n") || text.contains("controlmaster no\n"))
    }

    @Test func passwordHostsAllowOnePromptAndAcceptNewIsOptIn() {
        var withPassword = host
        withPassword.passwordAuth = true
        withPassword.useTermHubAgent = false
        withPassword.identityFile = nil
        let args = ConnectionTest.arguments(for: withPassword, configFile: URL(fileURLWithPath: "/x"), acceptNewHostKey: true)
        #expect(args.contains("BatchMode=no"))
        #expect(args.contains("NumberOfPasswordPrompts=1"))
        #expect(args.contains("StrictHostKeyChecking=accept-new"))
        #expect(args.suffix(3) == ["-T", "prueba-ct", "exit"])
    }

    @Test func classifiesCommonFailures() {
        #expect(ConnectionTest.classify(status: 0, stderr: "", seconds: 1) == .success(seconds: 1))
        #expect(ConnectionTest.classify(status: 255, stderr: """
            No ED25519 host key is known for [10.0.0.9]:2222 and you have requested strict checking.
            Host key verification failed.
            """, seconds: 1) == .unknownHostKey)
        #expect(ConnectionTest.classify(status: 255, stderr: """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            Host key verification failed.
            """, seconds: 1) == .changedHostKey)
        #expect(ConnectionTest.classify(status: 255, stderr: "deploy@10.0.0.9: Permission denied (publickey).",
                                        seconds: 1) == .authenticationFailed("deploy@10.0.0.9: Permission denied (publickey)."))
        #expect(ConnectionTest.classify(status: 255, stderr: "ssh: connect to host 10.0.0.9 port 2222: Connection refused",
                                        seconds: 1) == .unreachable("ssh: connect to host 10.0.0.9 port 2222: Connection refused"))
        #expect(ConnectionTest.classify(status: 255, stderr: "ssh: Could not resolve hostname nope: nodename nor servname provided",
                                        seconds: 1) == .unreachable("ssh: Could not resolve hostname nope: nodename nor servname provided"))
    }
}
