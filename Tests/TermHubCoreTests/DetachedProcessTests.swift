import Foundation
import Testing
@testable import TermHubCore

@Suite struct DetachedProcessTests {
    private func sh(_ script: String, input: String = "", timeout: TimeInterval = 10) async throws
        -> DetachedProcess.Result {
        try await DetachedProcess.run("/bin/sh", arguments: ["-c", script], input: Data(input.utf8), timeout: timeout)
    }

    @Test func runsInOwnSessionWithoutTerminal() async throws {
        // Líder de su propio grupo (setsid) y sin /dev/tty, aunque las pruebas corran en una terminal.
        let result = try await sh("echo $$ $(ps -o pgid= -p $$); if (exec </dev/tty) 2>/dev/null; then echo con-tty; else echo sin-tty; fi")
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n")
        try #require(lines.count == 2)
        let ids = lines[0].split(separator: " ")
        #expect(ids.count == 2 && ids[0] == ids[1])
        #expect(lines[1] == "sin-tty")
    }

    @Test func pipesInputOutputErrorAndStatus() async throws {
        let result = try await sh("cat; echo fallo >&2; exit 3", input: "hola\n")
        #expect(result.status == 3)
        #expect(result.stdout == Data("hola\n".utf8))
        #expect(result.stderr == Data("fallo\n".utf8))
        // El hijo no lee la entrada: escribirla no debe tumbar la app (SIGPIPE).
        let ignored = try await sh("exit 0", input: String(repeating: "x", count: 1_000_000))
        #expect(ignored.status == 0)
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let result = try await sh("head -c 3000000 /dev/zero; head -c 300000 /dev/zero >&2")
        #expect(result.stdout.count == 3_000_000 && result.stderr.count == 300_000)
    }

    @Test func timeoutKillsWholeGroup() async throws {
        let start = Date()
        // El `sleep` hijo hereda stdout: si no muriera con el grupo, la lectura esperaría 30 s.
        await #expect(throws: FileSystemError.self) {
            _ = try await sh("sleep 30; echo fin", timeout: 0.5)
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func ignoredTermEscalatesToKill() async throws {
        let start = Date()
        await #expect(throws: FileSystemError.self) {
            _ = try await sh("trap '' TERM; sleep 30", timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < DetachedProcess.killGrace + 3)
    }

    @Test func cancellationStopsProcess() async throws {
        let start = Date()
        let task = Task { try await sh("sleep 30") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func gitRunsDetached() async throws {
        // El runner local usa este lanzador: git y lo que lance (ssh) quedan sin terminal.
        let output = try await LocalGitRunner().run(
            ["-c", "alias.probe=!sh -c 'if (exec </dev/tty) 2>/dev/null; then echo con-tty; else echo sin-tty; fi'", "probe"],
            in: FileManager.default.temporaryDirectory.path)
        #expect(String(decoding: output, as: UTF8.self) == "sin-tty\n")
    }
}
