import Foundation
import Testing
@testable import TermHubCore

@Suite struct ClaudeProjectTests {
    private let base = ClaudeRemoteConfig(hostAlias: "hespinoza")

    @Test func firstSessionKeepsTheExistingTmuxName() {
        let project = ClaudeProject(name: "Code", directory: "/root/code")
        #expect(project.tmuxName(1, base: base) == "claude-code")
        #expect(project.tmuxName(2, base: base) == "claude-code_2")
        #expect(project.nextSessionNumber == 2)
    }

    @Test func removedSessionNumbersAreNeverReused() {
        var project = ClaudeProject(name: "Code", directory: "/root/code")
        #expect(project.addSession() == 2)
        project.removeSession(2)
        #expect(project.addSession() == 3)
        project.removeSession(3)
        project.removeSession(1)
        #expect(project.sessions.isEmpty)
        #expect(project.addSession() == 4)
    }

    @Test func remoteCommandUsesTheSessionName() {
        let project = ClaudeProject(name: "API", directory: "/srv/api")
        let arguments = ClaudeRemoteCommand.remoteArguments(project.config(from: base), session: "claude-api_2")
        #expect(Array(arguments.prefix(7)) == ["tmux", "new-session", "-A", "-s", "claude-api_2", "-c", "/srv/api"])
    }

    @Test func rejectsProjectsSharingATmuxSession() {
        let existing = ClaudeProject(name: "A", directory: "/root/a/api")
        let clash = ClaudeProject(name: "B", directory: "/root/b/api")
        #expect(clash.problem(among: [existing], base: base) != nil)
        #expect(existing.problem(among: [existing], base: base) == nil)
        #expect(ClaudeProject(name: " ", directory: "/srv").problem(among: [], base: base) != nil)
        #expect(ClaudeProject(name: "x", directory: "/srv;id").problem(among: [], base: base) != nil)
    }

    @Test func rejectsClashWithTheGeneralSession() {
        var general = base
        general.directory = "/a/api"
        #expect(ClaudeProject(name: "B", directory: "/b/api").problem(among: [], base: general) != nil)
        #expect(ClaudeProject(name: "A", directory: "/a/api/").problem(among: [], base: general) == nil)
    }

    @Test func numberingContinuesAfterRecreatingAProject() {
        var project = ClaudeProject(name: "API", directory: "/srv/api")
        project.start(after: 0)
        #expect(project.sessions == [1])
        project.start(after: 3)
        #expect(project.sessions == [4])
        #expect(project.addSession() == 5)
        #expect(!project.hasSameFolder(as: ClaudeProject(name: "x", directory: "/b/api")))
        #expect(project.hasSameFolder(as: ClaudeProject(name: "x", directory: "/srv/api/")))
    }

    @Test func rejectsUnsafeSessionName() {
        let host = SSHHost(alias: "hespinoza")
        #expect(throws: ClaudeRemoteCommand.BuildError.self) {
            try ClaudeRemoteCommand.command(config: base, host: host, mosh: nil, controlPath: nil, session: "a;id")
        }
    }

    @Test func persistsProjectsAndTabStyles() throws {
        let suite = "termhub-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var project = ClaudeProject(name: "API", directory: "/srv/api", sessions: [1, 3])
        project.addSession()
        project.removeSession(4)
        ClaudeProject.save([project], to: defaults)
        #expect(ClaudeProject.load(from: defaults) == [project])
        #expect(ClaudeProject.load(from: defaults).first?.nextSessionNumber == 5)
        TabStyle.save(["k": TabStyle(title: "n", color: .green)], to: defaults)
        #expect(TabStyle.load(from: defaults)["k"] == TabStyle(title: "n", color: .green))
    }
}
