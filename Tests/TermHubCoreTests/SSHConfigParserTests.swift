import Foundation
import Testing
@testable import TermHubCore

@Suite struct SSHConfigParserTests {
    @Test func parsesHostsAndFields() {
        let hosts = SSHConfigParser.parse("""
        # comentario
        Host core db
          HostName 10.0.0.1
          User root
          Port 2222

        Host *
          ServerAliveInterval 30
        """)
        #expect(hosts.map(\.alias) == ["core", "db"])
        #expect(hosts[0].hostName == "10.0.0.1")
        #expect(hosts[1].user == "root")
        #expect(hosts[0].port == 2222)
    }

    @Test func firstValueWinsLikeOpenSSH() {
        let hosts = SSHConfigParser.parse("""
        Host a
          HostName first
        Host a
          HostName second
        """)
        #expect(hosts.count == 1)
        #expect(hosts[0].hostName == "first")
    }

    @Test func matchBlockDoesNotLeak() {
        let hosts = SSHConfigParser.parse("""
        Host a
        Match host a
          User other
        """)
        #expect(hosts[0].user == nil)
    }

    @Test func splitsOnTabsQuotesAndEquals() {
        let hosts = SSHConfigParser.parse("Host\ta\t\"b\"\nHost=c\n  HostName = 1.2.3.4")
        #expect(hosts.map(\.alias) == ["a", "b", "c"])
        #expect(hosts[2].hostName == "1.2.3.4")
    }

    @Test func negatedPatternExcludesAlias() {
        #expect(SSHConfigParser.parse("Host a !a b").map(\.alias) == ["b"])
    }

    @Test func rejectsUnsafeAliases() {
        #expect(SSHHost(alias: "pcsnu-core").sshCommand == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- pcsnu-core")
        #expect(SSHHost(alias: "x;rm -rf ~").sshCommand == nil)
        #expect(SSHHost(alias: "-oProxyCommand=evil").sshCommand == nil)
        #expect(SSHHost(alias: "$(whoami)").sshCommand == nil)
        #expect(SSHHost(alias: "foo@bar").sshCommand == nil)
    }

    @Test func parsesIncludes() {
        #expect(SSHConfigParser.includes(in: "Include ~/.colima/ssh_config\nInclude a b conf.d/*")
            == ["~/.colima/ssh_config", "a", "b", "conf.d/*"])
    }

    @Test func loadFollowsGlobIncludesRelativeToSSHDirAndSurvivesCycles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("conf.d"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try "Include conf.d/*\nHost main\n".write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "Host one\nInclude config\n".write(to: dir.appendingPathComponent("conf.d/1.conf"), atomically: true, encoding: .utf8)
        try "Host two\n".write(to: dir.appendingPathComponent("conf.d/2.conf"), atomically: true, encoding: .utf8)

        let hosts = SSHConfigParser.load(from: dir.appendingPathComponent("config"), sshDirectory: dir)
        #expect(Set(hosts.map(\.alias)) == ["main", "one", "two"])
    }

    @Test func loadSkipsGivenFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "Include termhub.conf\nHost web\n".write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "Host web\nHost db\n".write(to: dir.appendingPathComponent("termhub.conf"), atomically: true, encoding: .utf8)

        let hosts = SSHConfigParser.load(from: dir.appendingPathComponent("config"), sshDirectory: dir,
                                         skipping: [dir.appendingPathComponent("termhub.conf")])
        #expect(hosts.map(\.alias) == ["web"])
    }

    @Test func loadIgnoresNonRegularFiles() {
        #expect(SSHConfigParser.load(from: URL(fileURLWithPath: "/dev/zero")).isEmpty)
    }
}
