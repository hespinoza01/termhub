import Foundation
import Testing
@testable import TermHubCore

@Suite struct OpenPolicyTests {
    @Test(arguments: ["notas.txt", "config.json", "a.yaml", "app.log", "README.md",
                      "foto.png", "doc.pdf", "video.mp4"])
    func documentsAreInert(_ name: String) {
        #expect(OpenPolicy.isInert(fileNamed: name))
    }

    @Test(arguments: ["x.terminal", "run.command", "a.sh", "s.py", "app.jar", "i.fileloc", "w.webloc",
                      "p.html", "pom.xml", "logo.svg", "perfil.mobileconfig", "a.scpt", "a.applescript", "Mac.app", "nginx.conf", ".env", "README", "sin-extension."])
    func actionableOrUnknownTypesAreNot(_ name: String) {
        #expect(!OpenPolicy.isInert(fileNamed: name))
    }
}

@Suite struct RemoteCopyQuarantineTests {
    @Test func marksCopyAsDownloaded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".terminal")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("x".utf8).write(to: file)
        try RemoteFileSystem.quarantine(file)
        let values = try file.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties?["LSQuarantineType"] as? String == "LSQuarantineTypeOtherDownload")
    }
}

@Suite struct LocalProcessesTests {
    @Test func matchesOnlyRealDirectoriesWithoutResolving() {
        let dirs: Set = ["/Users/me/Documentos", "/private/tmp/x"]
        #expect(LocalProcesses.matches("/Users/me/Documentos", anyOf: dirs))
        #expect(LocalProcesses.matches("/Users/me/./Documentos/", anyOf: dirs))
        #expect(LocalProcesses.matches("/tmp/x", anyOf: dirs))
        #expect(!LocalProcesses.matches("/net/192.0.2.10", anyOf: dirs))
        #expect(!LocalProcesses.matches("/Users/me", anyOf: dirs))
        // `..` se resuelve antes de comparar: lo validado es lo que se lista.
        #expect(FilePaths.normalized("/net/192.0.2.10/../../Users/me/Documentos") == "/Users/me/Documentos")
        // NFD (disco) contra NFC (tecleado).
        #expect(LocalProcesses.matches("/Users/me/Canci\u{00F3}n", anyOf: ["/Users/me/Cancio\u{0301}n"]))
        #expect(!LocalProcesses.matches("/Users/me/Documentos", anyOf: []))
    }

    @Test func readsChildWorkingDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        child.currentDirectoryURL = dir
        try child.run()
        defer { child.terminate() }

        // `resolvingSymlinksInPath` quita `/private`; el cwd del kernel lo trae.
        let physical = String(cString: realpath(dir.path, nil))
        #expect(LocalProcesses.workingDirectories().contains(physical))
        #expect(LocalProcesses.matches(dir.path, anyOf: LocalProcesses.workingDirectories()))
        #expect(!LocalProcesses.matches("/net/192.0.2.10", anyOf: LocalProcesses.workingDirectories()))
    }
}
