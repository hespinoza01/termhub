import Foundation
import Testing
@testable import TermHubCore

@Suite struct GitParsingTests {
    private func data(_ records: [String]) -> Data {
        Data(records.map { $0 + "\0" }.joined().utf8)
    }

    @Test func statusHeadersAndFiles() {
        let status = GitStatus.parse(data([
            "# branch.oid 1234567890abcdef",
            "# branch.head feat/ruleta",
            "# branch.upstream origin/feat/ruleta",
            "# branch.ab +2 -3",
            "1 M. N... 100644 100644 100644 aaa bbb src/app.swift",
            "1 .M N... 100644 100644 100644 aaa bbb carpeta con espacios/a b.txt",
            "1 MM N... 100644 100644 100644 aaa bbb doble.txt",
            "2 R. N... 100644 100644 100644 aaa bbb R100 nuevo/nombre.txt",
            "viejo/nombre.txt",
            "u UU N... 100644 100644 100644 100644 a b c conflicto.txt",
            "? raro\nsalto.txt",
            "! ignorado.log",
        ]))
        #expect(status.branch == "feat/ruleta")
        #expect(status.head == "1234567890abcdef")
        #expect(status.upstream == "origin/feat/ruleta")
        #expect(status.ahead == 2 && status.behind == 3)
        #expect(status.files.map(\.path) == ["src/app.swift", "carpeta con espacios/a b.txt", "doble.txt",
                                             "nuevo/nombre.txt", "conflicto.txt", "raro\nsalto.txt"])
        #expect(status.staged.map(\.path) == ["src/app.swift", "doble.txt", "nuevo/nombre.txt"])
        #expect(status.unstaged.map(\.path) == ["carpeta con espacios/a b.txt", "doble.txt", "raro\nsalto.txt"])
        #expect(status.conflicts.map(\.path) == ["conflicto.txt"])
        #expect(status.files[3].originalPath == "viejo/nombre.txt")
        #expect(status.files[3].letter(staged: true) == "R")
        #expect(status.files[5].letter(staged: false) == "U")
        #expect(status.files[4].letter(staged: false) == "!")
        #expect(status.files[1].name == "a b.txt" && status.files[1].folder == "carpeta con espacios")
    }

    @Test func statusDetachedAndInitial() {
        let detached = GitStatus.parse(data(["# branch.oid abc", "# branch.head (detached)"]))
        #expect(detached.branch == nil && detached.head == "abc")
        let initial = GitStatus.parse(data(["# branch.oid (initial)", "# branch.head main", "? a.txt"]))
        #expect(initial.head == nil && initial.branch == "main" && initial.changeCount == 1)
    }

    @Test func logParsing() {
        let raw = "c3\u{1F}c2 b1\u{1F}Ana\u{1F}1700000000\u{1F}HEAD -> main, origin/main\u{1F}Merge rama\0"
            + "c2\u{1F}c1\u{1F}Luis\u{1F}1699999000\u{1F}\u{1F}fix: algo | con\u{1F}separadores\0"
        let commits = GitLog.parse(Data(raw.utf8))
        #expect(commits.count == 2)
        #expect(commits[0].parents == ["c2", "b1"])
        #expect(commits[0].refs == ["HEAD -> main", "origin/main"])
        #expect(commits[1].refs.isEmpty)
        #expect(commits[1].subject == "fix: algo | con\u{1F}separadores")
        #expect(commits[0].date == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func graphWithMerge() {
        func commit(_ hash: String, _ parents: [String]) -> GitCommit {
            GitCommit(hash: hash, parents: parents, author: "", date: Date(), refs: [], subject: hash)
        }
        //  M (merge de B en A)
        //  |\
        //  A |
        //  | B
        //  |/
        //  R
        let rows = GitGraph.rows([commit("M", ["A", "B"]), commit("A", ["R"]), commit("B", ["R"]), commit("R", [])])
        #expect(rows[0] == GitGraphRow(column: 0, incoming: [], outgoing: [0, 1], passing: [], width: 2))
        #expect(rows[1] == GitGraphRow(column: 0, incoming: [0], outgoing: [0], passing: [1], width: 2))
        #expect(rows[2] == GitGraphRow(column: 1, incoming: [1], outgoing: [0], passing: [0], width: 2))
        #expect(rows[3] == GitGraphRow(column: 0, incoming: [0], outgoing: [], passing: [], width: 1))
    }
}

@Suite struct LineDiffTests {
    private func diff(_ old: String, _ new: String, context: Int = 3) -> DiffResult {
        LineDiff.unified(old: Data(old.utf8), new: Data(new.utf8), context: context)
    }

    @Test func addRemoveChange() {
        guard case .text(let hunks) = diff("a\nb\nc\n", "a\nB\nc\nd\n") else { Issue.record("sin hunks"); return }
        #expect(hunks.count == 1)
        let lines = hunks[0].lines
        #expect(lines.map(\.kind) == [.context, .removed, .added, .context, .added])
        #expect(lines.map(\.text) == ["a", "b", "B", "c", "d"])
        #expect(lines[1].oldNumber == 2 && lines[1].newNumber == nil)
        #expect(lines[4].newNumber == 4 && lines[4].oldNumber == nil)
    }

    @Test func contextSplitsDistantChanges() {
        let old = (1...30).map(String.init).joined(separator: "\n")
        var lines = (1...30).map(String.init)
        lines[1] = "dos"
        lines[27] = "veintiocho"
        guard case .text(let hunks) = diff(old, lines.joined(separator: "\n"), context: 2) else {
            Issue.record("sin hunks"); return
        }
        #expect(hunks.count == 2)
        #expect(hunks[0].oldStart == 1 && hunks[0].lines.count == 5)
        #expect(hunks[1].oldStart == 26 && hunks[1].newStart == 26)
    }

    @Test func newAndDeletedFiles() {
        guard case .text(let added) = diff("", "x\ny") else { Issue.record("sin hunks"); return }
        #expect(added[0].lines.allSatisfy { $0.kind == .added })
        guard case .text(let removed) = diff("x\ny\n", "") else { Issue.record("sin hunks"); return }
        #expect(removed[0].lines.allSatisfy { $0.kind == .removed })
        #expect(diff("igual\r\n", "igual\n") == .lineEndingsOnly)
        #expect(diff("igual", "igual\n") == .lineEndingsOnly)
        #expect(diff("igual\n", "igual\n") == .identical)
        guard case .text(let crlf) = diff("a\r\nb\r\n", "a\r\nc\r\n") else { Issue.record("sin hunks"); return }
        #expect(crlf[0].lines.map(\.text) == ["a", "b", "c"])
    }

    @Test func binaryAndTooLarge() {
        #expect(LineDiff.unified(old: Data([0x41, 0x00, 0x42]), new: Data("A".utf8)) == .binary)
        let big = Data(count: Int(LineDiff.sizeLimit) + 1)
        #expect(LineDiff.unified(old: Data(), new: big) == .tooLarge)
    }
}

@Suite(.serialized) struct GitRepositoryTests {
    private func makeRepo(in dir: URL, runner: any GitRunner) async throws -> GitRepository {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await runner.run(["init", "-q", "-b", "main"], in: dir.path)
        _ = try await runner.run(["config", "user.name", "Prueba"], in: dir.path)
        _ = try await runner.run(["config", "user.email", "prueba@example.invalid"], in: dir.path)
        _ = try await runner.run(["config", "commit.gpgsign", "false"], in: dir.path)
        let repo = try #require(try await GitRepository.open(at: dir.path, runner: runner))
        return repo
    }

    @Test func notARepository() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("th-git-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try await GitRepository.open(at: dir.path, runner: LocalGitRunner()) == nil)
    }

    @Test func localWorkflow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("th-git-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try await makeRepo(in: dir, runner: LocalGitRunner())
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        // Desde una subcarpeta se encuentra la misma raíz.
        let fromSub = try #require(try await GitRepository.open(at: sub.path, runner: LocalGitRunner()))
        #expect(URL(fileURLWithPath: fromSub.root).resolvingSymlinksInPath() == URL(fileURLWithPath: repo.root).resolvingSymlinksInPath())

        try Data("uno\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("-x\n".utf8).write(to: dir.appendingPathComponent("-raro.txt"))
        var status = try await repo.status()
        #expect(status.head == nil && status.branch == "main")
        #expect(Set(status.unstaged.map(\.path)) == ["a.txt", "-raro.txt"])
        #expect(try await repo.log(status: status).isEmpty)

        // Sin HEAD: stage y unstage con rm --cached.
        try await repo.stage(["a.txt", "-raro.txt"])
        #expect(try await repo.status().staged.count == 2)
        try await repo.unstage(["-raro.txt"], hasHead: false)
        status = try await repo.status()
        #expect(status.staged.map(\.path) == ["a.txt"])

        // Sin commits todavía: HEAD no existe y el archivo cuenta como nuevo.
        #expect(try await repo.contents(of: "a.txt", at: .head) == nil)
        try await repo.commit(message: "primero \"con comillas\" y 'simples'\n\ncuerpo")
        status = try await repo.status()
        #expect(status.head != nil)
        let log = try await repo.log(status: status)
        #expect(log.map(\.subject) == ["primero \"con comillas\" y 'simples'"])
        #expect(log[0].refs.contains("HEAD -> main"))

        // Cambio preparado y otro encima sin preparar.
        try Data("uno\ndos\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try await repo.stage(["a.txt"])
        try Data("uno\ndos\ntres\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        #expect(try await repo.contents(of: "a.txt", at: .head) == Data("uno\n".utf8))
        #expect(try await repo.contents(of: "a.txt", at: .index) == Data("uno\ndos\n".utf8))
        #expect(try await repo.contents(of: "-raro.txt", at: .head) == nil)

        try await repo.unstage(["a.txt"], hasHead: true)
        status = try await repo.status()
        #expect(status.staged.isEmpty)

        // Descartar: el rastreado vuelve a HEAD y el no rastreado se borra.
        try await repo.discard(tracked: ["a.txt"], untracked: ["-raro.txt"])
        #expect(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8) == "uno\n")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("-raro.txt").path))
        #expect(try await repo.status().files.isEmpty)

        // Nombres con comodines son literales: descartar `*.txt` no toca `b.txt`.
        try Data("x".utf8).write(to: dir.appendingPathComponent("*.txt"))
        try Data("y".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try Data("cambio\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try await repo.stage(["*.txt"])
        #expect(try await repo.status().staged.map(\.path) == ["*.txt"])
        try await repo.unstage(["*.txt"], hasHead: true)
        try await repo.discard(tracked: [], untracked: ["*.txt"])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("*.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("b.txt").path))
        #expect(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8) == "cambio\n")
    }

    @Test func remoteWorkflow() async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("th-git-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let sshd = try TestSSHD.start(in: dir) else {
            Issue.record("sshd local no arrancó")
            return
        }
        defer { sshd.stop() }
        let socket = dir.appendingPathComponent("m.sock").path
        let master = MasterConnection(alias: "t", controlPath: socket, environment: ProcessInfo.processInfo.environment,
                                      extraArguments: ["-F", sshd.config.path])
        defer { master.close() }
        #expect(await master.open(passwordAuth: false) == .ready)
        let remote = RemoteFileSystem(alias: "t", controlPath: socket, cacheDirectory: dir.appendingPathComponent("cache"))
        let runner = RemoteGitRunner(fileSystem: remote)

        let work = dir.appendingPathComponent("repo de prueba")
        let repo = try await makeRepo(in: work, runner: runner)
        try Data("hola".utf8).write(to: work.appendingPathComponent("it's.txt"))
        var status = try await repo.status()
        #expect(status.unstaged.map(\.path) == ["it's.txt"])
        try await repo.stage(["it's.txt"])
        try await repo.commit(message: "remoto ' con $(echo comilla)")
        status = try await repo.status()
        #expect(status.files.isEmpty && status.head != nil)
        #expect(try await repo.log(status: status).map(\.subject) == ["remoto ' con $(echo comilla)"])

        // Argumentos con caracteres de control no llegan al servidor.
        await #expect(throws: FileSystemError.self) { try await repo.stage(["a\nb"]) }
    }
}

@Suite struct GitDiffPlanTests {
    @Test func sourcesPerSection() {
        let modified = GitFileChange(path: "src/a.swift", index: "M", worktree: "M")
        #expect(GitDiffPlan.plan(for: modified, staged: true)
            == GitDiffPlan(subtitle: "Cambios preparados", canOpenFile: true,
                           old: .head("src/a.swift"), new: .index("src/a.swift")))
        #expect(GitDiffPlan.plan(for: modified, staged: false)
            == GitDiffPlan(subtitle: "Cambios", canOpenFile: true, old: .index("src/a.swift"), new: .worktree))

        let renamed = GitFileChange(path: "nuevo.txt", originalPath: "viejo.txt", index: "R")
        #expect(GitDiffPlan.plan(for: renamed, staged: true).old == .head("viejo.txt"))

        let stagedDelete = GitFileChange(path: "b.txt", index: "D")
        let plan = GitDiffPlan.plan(for: stagedDelete, staged: true)
        #expect(plan.new == .empty && !plan.canOpenFile)

        let worktreeDelete = GitFileChange(path: "c.txt", worktree: "D")
        #expect(GitDiffPlan.plan(for: worktreeDelete, staged: false)
            == GitDiffPlan(subtitle: "Cambios", canOpenFile: false, old: .index("c.txt"), new: .empty))

        let untracked = GitFileChange(path: "d.txt", isUntracked: true)
        #expect(GitDiffPlan.plan(for: untracked, staged: false)
            == GitDiffPlan(subtitle: "Sin rastrear", canOpenFile: true, old: .empty, new: .worktree))

        let conflict = GitFileChange(path: "e.txt", index: "U", worktree: "U", isConflicted: true)
        #expect(GitDiffPlan.plan(for: conflict, staged: false)
            == GitDiffPlan(subtitle: "Conflicto", canOpenFile: true, old: .head("e.txt"), new: .worktree))
    }

    @Test func missingObjectVersusRealError() {
        #expect(GitRepository.isMissingObject(GitError(status: 128, message: "fatal: path 'x' does not exist in 'HEAD'")))
        #expect(GitRepository.isMissingObject(GitError(status: 128, message: "fatal: path 'x' exists on disk, but not in the index")))
        #expect(GitRepository.isMissingObject(GitError(status: 128, message: "fatal: path 'x' exists on disk, but not in 'HEAD'")))
        #expect(GitRepository.isMissingObject(GitError(status: 128, message: "fatal: Not a valid object name HEAD:x")))
        #expect(!GitRepository.isMissingObject(GitError(status: 128, message: "fatal: bad object 1234")))
        #expect(!GitRepository.isMissingObject(GitError(status: 1, message: "does not exist")))
    }

    @Test func environmentKeepsUserSSHCommand() {
        #expect(!GitEnvironment.variables.contains { $0.hasPrefix("GIT_SSH_COMMAND=") })
        #expect(GitEnvironment.variables.contains("SSH_ASKPASS_REQUIRE=force"))
    }
}
