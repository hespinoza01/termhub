import Foundation
import GRDB
import Testing
@testable import TermHubCore

@Suite struct IdentityDatabaseTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func v2MigratesV1DataWithDefaultsAndBacksUp() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        // BD como la dejaba la versión anterior: solo v1, con un host.
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v1")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO host (id, alias, host_name, user, port, use_bitwarden_agent, created_at, updated_at)
                    VALUES ('1', 'web', '10.0.0.5', 'root', 2222, 1, 'x', 'x')
                    """)
            }
            try queue.close()
        }

        let database = try TermHubDatabase.open(at: url)
        #expect(try database.snapshot().hosts == [
            ManagedHost(alias: "web", hostName: "10.0.0.5", user: "root", port: 2222, useBitwardenAgent: true),
        ])
        let applied = try database.writer.read { db in try TermHubDatabase.migrator.appliedMigrations(db) }
        #expect(applied == ["v1", "v2", "v3"])

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backups = files.filter { $0.hasPrefix("termhub.sqlite.v1-") && $0.hasSuffix(".bak") }
        #expect(backups.count == 1)
        #expect(!files.contains { $0.hasSuffix(".tmp") })
        let backupURL = dir.appendingPathComponent(backups[0])
        #expect(try FileManager.default.attributesOfItem(atPath: backupURL.path)[.posixPermissions] as? Int == 0o600)
        // La copia es una BD v1 con el host.
        let copy = try DatabaseQueue(path: backupURL.path)
        #expect(try copy.read { db in try TermHubDatabase.migrator.appliedMigrations(db) } == ["v1"])
        #expect(try copy.read { db in try String.fetchOne(db, sql: "SELECT alias FROM host") } == "web")
    }

    @Test func freshDatabaseNeedsNoBackup() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try TermHubDatabase.open(at: dir.appendingPathComponent("termhub.sqlite"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.hasSuffix(".bak") })
    }

    @Test func identityColumnsRoundTripAndCheckConstraints() throws {
        let database = try TermHubDatabase.inMemory()
        let hosts = [
            ManagedHost(alias: "git", hostName: "gitlab.com", useBitwardenAgent: true,
                        identityFile: "~/.ssh/gitlab.pub", identitiesOnly: true),
            ManagedHost(alias: "nas", hostName: "192.168.1.5", user: "admin", useBitwardenAgent: false, passwordAuth: true),
        ]
        for host in hosts { try database.upsertHost(host, replacing: nil, externalAliases: []) }
        #expect(try database.snapshot().hosts == hosts)

        var edited = hosts[0]
        edited.identityFile = nil
        edited.identitiesOnly = false
        try database.upsertHost(edited, replacing: "git", externalAliases: [])
        #expect(try database.snapshot().hosts.first == edited)

        #expect(throws: (any Error).self) {
            try database.writer.write { db in try db.execute(sql: "UPDATE host SET password_auth = 2") }
        }
    }
}

@Suite struct IdentityExportTests {
    @Test func blockEmitsIdentityDirectives() {
        let agentKey = ManagedHost(alias: "git", hostName: "gitlab.com", useBitwardenAgent: true,
                                   identityFile: "~/.ssh/gitlab.pub", identitiesOnly: true).block
        #expect(agentKey.contains("  IdentityAgent \(ManagedHost.bitwardenAgent)"))
        #expect(agentKey.contains("  IdentityFile ~/.ssh/gitlab.pub"))
        #expect(agentKey.contains("  IdentitiesOnly yes"))
        #expect(!agentKey.contains("IdentitiesOnly no"))

        let agent = ManagedHost(alias: "a", hostName: "h").block
        #expect(agent.contains("  IdentitiesOnly no") && !agent.contains("IdentityFile"))

        let password = ManagedHost(alias: "nas", hostName: "h", useBitwardenAgent: false, passwordAuth: true).block
        #expect(password.contains("  PreferredAuthentications password,keyboard-interactive"))
        #expect(!password.contains("IdentitiesOnly") && !password.contains("IdentityAgent"))
    }

    @Test func v3AddsTermHubAgentAndEmitsIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("termhub.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TermHubDatabase.migrator.migrate(queue, upTo: "v2")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO host (id, alias, host_name, use_bitwarden_agent, password_auth, created_at, updated_at)
                    VALUES ('1', 'nas', '10.0.0.9', 0, 1, 'x', 'x')
                    """)
            }
            try queue.close()
        }
        let database = try TermHubDatabase.open(at: url)
        #expect(try database.snapshot().hosts == [
            ManagedHost(alias: "nas", hostName: "10.0.0.9", useBitwardenAgent: false, passwordAuth: true),
        ])

        let host = ManagedHost(alias: "own", hostName: "h", useBitwardenAgent: false,
                               identityFile: "~/.ssh/termhub-own.pub", identitiesOnly: true, useTermHubAgent: true)
        try database.upsertHost(host, replacing: nil, externalAliases: [])
        #expect(try database.snapshot().hosts.first { $0.alias == "own" } == host)
        #expect(host.block.contains("  IdentityAgent \(ManagedHost.termHubAgent)"))
        #expect(ManagedHostsFile.parse(ManagedHostsFile.render([host])) == [host])

        let both = ManagedHost(alias: "x", hostName: "h", useBitwardenAgent: true, useTermHubAgent: true)
        #expect(throws: ManagedHost.Invalid.twoAgents) { try both.validate() }
        #expect(throws: ManagedHost.Invalid.twoAgents) { try database.upsertHost(both, replacing: nil, externalAliases: []) }
        #expect(throws: (any Error).self) {
            try database.writer.write { try $0.execute(sql: "UPDATE host SET use_termhub_agent = 2") }
        }
    }

    @Test func parseReadsBackIdentity() {
        let hosts = [
            ManagedHost(alias: "git", hostName: "gitlab.com", identityFile: "~/.ssh/gitlab.pub", identitiesOnly: true),
            ManagedHost(alias: "nas", hostName: "h", useBitwardenAgent: false, passwordAuth: true),
        ]
        #expect(ManagedHostsFile.parse(ManagedHostsFile.render(hosts)) == hosts)
    }

    @Test(arguments: ["relativo/key", "~/con espacio", "/a%d", "/x\nHost *", "~", "/tmp/\"q\"", "~user/key"])
    func rejectsUnsafeIdentityFiles(_ path: String) {
        #expect(throws: ManagedHost.Invalid.identityFile) {
            try ManagedHost(alias: "a", hostName: "h", identityFile: path).validate()
        }
    }

    @Test(arguments: ["~/.ssh/id_ed25519", "/Users/me/.ssh/k.pub", "~/.ssh/a+b@c-d_e"])
    func acceptsIdentityFiles(_ path: String) throws {
        try ManagedHost(alias: "a", hostName: "h", identityFile: path).validate()
    }
}

@Suite struct AskpassTests {
    @Test(arguments: [
        ("root@10.0.0.5's password: ", Askpass.Prompt.password),
        ("(admin@nas) Password: ", .password),
        ("Password:", .password),
        ("The authenticity of host 'h (1.2.3.4)' can't be established.\nED25519 key fingerprint is SHA256:x.\n"
            + "Are you sure you want to continue connecting (yes/no/[fingerprint])? ", .confirmation),
        ("Allow use of key /Users/me/.ssh/id?\nKey fingerprint SHA256:x.", .confirmation),
        ("Allow use of key id?", .confirmation),
        ("Enter passphrase for key '/Users/me/.ssh/id_ed25519': ", .other),
        ("Verification code: ", .other),
        ("(admin@nas) Verification code: ", .other),
        ("New password: ", .other),
    ])
    func classifiesOpenSSHPrompts(_ prompt: String, _ expected: Askpass.Prompt) {
        #expect(Askpass.classify(prompt) == expected)
    }

    @Test func storedPasswordOnlyForExactPromptOfTargetHost() {
        #expect(Askpass.isStoredPasswordPrompt("root@10.0.0.5's password: ", user: "root", hostName: "10.0.0.5"))
        #expect(Askpass.isStoredPasswordPrompt("root@10.0.0.5's password: ", user: nil, hostName: "10.0.0.5"))
        #expect(Askpass.isStoredPasswordPrompt("(admin@NAS.lan) Password: ", user: "admin", hostName: "nas.lan"))
        // Otro usuario, un salto de ProxyJump u otro host.
        #expect(!Askpass.isStoredPasswordPrompt("deploy@10.0.0.5's password: ", user: "root", hostName: "10.0.0.5"))
        #expect(!Askpass.isStoredPasswordPrompt("Root@10.0.0.5's password: ", user: "root", hostName: "10.0.0.5"))
        #expect(Askpass.isStoredPasswordPrompt("root@10.0.0.5's password: ", user: "root", hostName: "10.0.0.5"))
        #expect(!Askpass.isStoredPasswordPrompt("root@bastion's password: ", user: "root", hostName: "10.0.0.5"))
        #expect(!Askpass.isStoredPasswordPrompt("root@10.0.0.55's password: ", user: "root", hostName: "10.0.0.5"))
        // Texto de keyboard-interactive que pone el servidor: solo "Password:" pelado.
        #expect(!Askpass.isStoredPasswordPrompt("(admin@nas.lan) Enter PIN (not your password): ",
                                                user: "admin", hostName: "nas.lan"))
        #expect(!Askpass.isStoredPasswordPrompt("(admin@nas.lan) Password for root@otro: ",
                                                user: "admin", hostName: "nas.lan"))
        #expect(!Askpass.isStoredPasswordPrompt("Password for root@10.0.0.5's password: ",
                                                user: nil, hostName: "10.0.0.5"))
        #expect(!Askpass.isStoredPasswordPrompt("Enter passphrase for key: ", user: nil, hostName: "10.0.0.5"))
        #expect(!Askpass.isStoredPasswordPrompt("root@10.0.0.5's password: ", user: nil, hostName: ""))
    }

    @Test func markerRefusesSymlinkAndForeignFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("destino")
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("termhub-askpass-77").path,
                                                   withDestinationPath: target.path)
        #expect(!Askpass.consumeStoredPasswordAttempt(parent: 77, directory: dir, now: Date().addingTimeInterval(3600)))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func storedPasswordIsOfferedOncePerParent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        #expect(Askpass.consumeStoredPasswordAttempt(parent: 4242, directory: dir, now: now))
        #expect(!Askpass.consumeStoredPasswordAttempt(parent: 4242, directory: dir, now: now))
        #expect(Askpass.consumeStoredPasswordAttempt(parent: 4243, directory: dir, now: now))
        // Una marca vieja es de otro proceso con el mismo PID.
        #expect(Askpass.consumeStoredPasswordAttempt(parent: 4242, directory: dir, now: now.addingTimeInterval(601)))
        let marker = dir.appendingPathComponent("termhub-askpass-4243").path
        #expect(try FileManager.default.attributesOfItem(atPath: marker)[.posixPermissions] as? Int == 0o600)
    }
}

@Suite struct KeychainStoreTests {
    @Test func saveReadMoveDelete() throws {
        let store = KeychainStore(service: "TermHub SSH tests \(UUID().uuidString)")
        defer { try? store.delete("a"); try? store.delete("b") }
        #expect(try store.password(for: "a") == nil)
        try store.save("uno", for: "a")
        try store.save("dos", for: "a")
        #expect(try store.password(for: "a") == "dos")
        #expect(store.hasPassword(for: "a"))
        try store.move(from: "a", to: "b")
        #expect(try store.password(for: "a") == nil)
        #expect(try store.password(for: "b") == "dos")
        try store.delete("b")
        try store.delete("b")
        #expect(!store.hasPassword(for: "b"))
    }
}

@Suite struct KeyGeneratorTests {
    @Test func generatesPairAndNeverOverwrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pub = try await KeyGenerator.generate(name: "prueba_1", comment: "yo@mac", directory: dir)
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: dir.appendingPathComponent("prueba_1").path)[.posixPermissions] as? Int == 0o600)
        let line = try String(contentsOf: pub, encoding: .utf8)
        #expect(line.hasPrefix("ssh-ed25519 ") && line.contains("yo@mac"))

        await #expect(throws: KeyGenerator.Failure.exists(dir.appendingPathComponent("prueba_1").path)) {
            try await KeyGenerator.generate(name: "prueba_1", comment: "", directory: dir)
        }
        #expect(throws: KeyGenerator.Failure.exists(dir.appendingPathComponent("prueba_1").path)) {
            try KeyGenerator.interactiveCommand(name: "prueba_1", comment: "", directory: dir)
        }
    }

    @Test(arguments: ["", ".oculta", "-x", "a/b", "con espacio", "ñ", String(repeating: "a", count: 65)])
    func rejectsBadNames(_ name: String) {
        #expect(!KeyGenerator.isValidName(name))
    }

    @Test(arguments: ["a\u{9B}b", "a\u{202E}b", "a\u{2028}b", "a\tb"])
    func rejectsControlAndBidiInComment(_ comment: String) {
        #expect(!KeyGenerator.isValidComment(comment))
    }

    @Test func commentStartingWithDashIsAnArgument() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pub = try await KeyGenerator.generate(name: "k", comment: "-f /tmp/otro", directory: dir)
        #expect(try String(contentsOf: pub, encoding: .utf8).contains("-f /tmp/otro"))
    }

    @Test func interactiveCommandQuotesComment() throws {
        let dir = URL(fileURLWithPath: "/tmp/no-existe-\(UUID().uuidString)")
        let command = try KeyGenerator.interactiveCommand(name: "k", comment: "it's me", directory: dir)
        #expect(command.hasPrefix("/usr/bin/ssh-keygen -t ed25519 -C "))
        #expect(command.contains(SSHHost.singleQuoted("it's me")))
        #expect(!command.contains(" -N "))
        #expect(throws: KeyGenerator.Failure.invalidComment) {
            try KeyGenerator.interactiveCommand(name: "k", comment: "a\nb", directory: dir)
        }
    }
}

@Suite struct AgentKeysTests {
    @Test func parsesPublicKeysAndStates() {
        let key = KnownHostsTests.key
        let output = "ssh-ed25519 \(key) Trabajo GitLab\nssh-ed25519 \(key)\nbasura\n"
        guard case .keys(let keys) = AgentKeys.parse(status: 0, output: output, error: "") else {
            Issue.record("esperaba llaves")
            return
        }
        #expect(keys.count == 2)
        #expect(keys[0].comment == "Trabajo GitLab")
        #expect(keys[0].fingerprint == KnownHostsTests.fingerprint)
        #expect(keys[0].publicKeyLine == "ssh-ed25519 \(key) Trabajo GitLab")
        #expect(keys[1].comment.isEmpty)

        #expect(AgentKeys.parse(status: 1, output: "", error: "The agent has no identities.") == .empty)
        #expect(AgentKeys.parse(status: 2, output: "", error: "Error connecting to agent") == .unavailable)
        #expect(AgentKeys.parse(status: 3, output: "", error: "boom") == .failed("boom"))
    }

    @Test func missingSocketIsUnavailable() async {
        #expect(await AgentKeys.list(socket: "/tmp/no-hay-agente-\(UUID().uuidString)") == .unavailable)
    }
}
