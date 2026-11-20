import Foundation
import Testing
@testable import TermHubCore

@Suite struct ManagedHostsTests {
    private func makeSSHDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func roundTripsAndParsesWithSSHConfigParser() throws {
        let dir = try makeSSHDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ManagedHostsFile(sshDirectory: dir)
        let hosts = [
            ManagedHost(alias: "web-1", hostName: "10.0.0.5", user: "root", port: 2222),
            ManagedHost(alias: "db", hostName: "db.example.com", useBitwardenAgent: false),
        ]
        try file.save(hosts)

        #expect(try file.load() == hosts)
        let parsed = SSHConfigParser.load(from: dir.appendingPathComponent("config"), sshDirectory: dir)
        #expect(parsed.map(\.alias) == ["web-1", "db"])
        #expect(parsed.first?.port == 2222)
        let mode = try FileManager.default.attributesOfItem(atPath: file.fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func addsIncludeOnceAndBacksUpConfig() throws {
        let dir = try makeSSHDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = "Host old\n  HostName 1.2.3.4\n"
        try original.write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        let file = ManagedHostsFile(sshDirectory: dir)
        let now = Date(timeIntervalSince1970: 0)

        try file.save([ManagedHost(alias: "a", hostName: "h")], now: now)
        try file.save([ManagedHost(alias: "b", hostName: "h")], now: now)

        let config = try String(contentsOf: dir.appendingPathComponent("config"), encoding: .utf8)
        #expect(config == "Include termhub.conf\n\n" + original)
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("config.bak-") }
        #expect(backups.count == 1)
        #expect(try String(contentsOf: dir.appendingPathComponent(backups[0]), encoding: .utf8) == original)
    }

    @Test func backsUpPreviousManagedFile() throws {
        let dir = try makeSSHDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ManagedHostsFile(sshDirectory: dir)
        try file.save([ManagedHost(alias: "a", hostName: "h")])
        #expect(!FileManager.default.fileExists(atPath: file.backupURL.path))
        let first = try String(contentsOf: file.fileURL, encoding: .utf8)

        try file.save([ManagedHost(alias: "b", hostName: "h")])
        #expect(try String(contentsOf: file.backupURL, encoding: .utf8) == first)
        let mode = try FileManager.default.attributesOfItem(atPath: file.backupURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func identicalSaveKeepsBackup() throws {
        let dir = try makeSSHDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ManagedHostsFile(sshDirectory: dir)
        try file.save([ManagedHost(alias: "a", hostName: "h")])
        try file.save([ManagedHost(alias: "b", hostName: "h")])
        let backup = try String(contentsOf: file.backupURL, encoding: .utf8)

        try file.save([ManagedHost(alias: "b", hostName: "h")])
        #expect(try String(contentsOf: file.backupURL, encoding: .utf8) == backup)
    }

    @Test func exportableSeparatesInvalidHosts() {
        let good = ManagedHost(alias: "ok", hostName: "h")
        let result = ManagedHostsFile.exportable([good, ManagedHost(alias: "bad", hostName: "h\nProxyCommand x")])
        #expect(result.valid == [good])
        #expect(result.invalidAliases == ["bad"])
    }

    @Test func recognizesExistingInclude() {
        #expect(ManagedHostsFile.addingInclude(to: "Include ~/.colima/ssh_config termhub.conf\n") == nil)
        #expect(ManagedHostsFile.addingInclude(to: "include /Users/x/.ssh/termhub.conf\n") == nil)
        #expect(ManagedHostsFile.addingInclude(to: "# Include termhub.conf\n") != nil)
    }

    @Test(arguments: [
        ManagedHost(alias: "a b", hostName: "h"),
        ManagedHost(alias: "-x", hostName: "h"),
        ManagedHost(alias: "a", hostName: "h\nProxyCommand evil"),
        ManagedHost(alias: "a", hostName: "-oProxyCommand=x"),
        ManagedHost(alias: "a", hostName: "h", user: "ro ot"),
        ManagedHost(alias: "a", hostName: "h", port: 0),
    ])
    func rejectsUnsafeValues(_ host: ManagedHost) throws {
        #expect(throws: ManagedHost.Invalid.self) { try host.validate() }
        let dir = try makeSSHDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ManagedHost.Invalid.self) { try ManagedHostsFile(sshDirectory: dir).save([host]) }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("config").path))
    }
}

@Suite struct HostOSDetectionTests {
    @Test(arguments: [
        ("ID=ubuntu\nVERSION_ID=\"24.04\"\nLinux", HostOS.ubuntu),
        ("ID=debian\nLinux", .debian),
        ("ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"", .redhat),
        ("ID=linuxmint\nID_LIKE=\"ubuntu debian\"", .ubuntu),
        ("ID=alpine", .alpine),
        ("ID=arch\nLinux", .linux),
        ("Linux", .linux),
        ("Darwin", .macos),
    ])
    func detects(_ output: String, _ expected: HostOS) {
        #expect(HostOS.detect(fromProbeOutput: output) == expected)
    }

    @Test func unknownOutputIsNil() {
        #expect(HostOS.detect(fromProbeOutput: "") == nil)
        #expect(HostOS.detect(fromProbeOutput: "'cat' is not recognized") == nil)
    }

    @Test func controlPathCommand() {
        let host = SSHHost(alias: "pcsnu-core")
        #expect(host.sshCommand(controlPath: "/Users/x/Library/Caches/TermHub/s/ab12")
            == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -o ControlMaster=auto -o ControlPersist=no -o ControlPath=/Users/x/Library/Caches/TermHub/s/ab12 -- pcsnu-core")
        #expect(host.sshCommand(controlPath: "/Users/a b/s") == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- pcsnu-core")
        #expect(host.sshCommand(controlPath: nil) == "/usr/bin/ssh -o SendEnv=-TERMHUB_TAB_TOKEN -- pcsnu-core")
    }
}
