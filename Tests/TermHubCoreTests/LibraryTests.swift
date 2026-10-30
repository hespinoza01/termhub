import Foundation
import Testing
@testable import TermHubCore

@Suite struct LibraryTests {
    @Test func roundTripsThroughDisk() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("library.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let group = HostGroup(name: "CSNU-Prod")
        let library = Library(groups: [group], hosts: ["pcsnu-core": HostMetadata(groupID: group.id, os: .ubuntu)])
        try library.save(to: url)
        #expect(try Library.load(from: url) == library)
    }

    @Test func missingFileIsEmptyLibrary() throws {
        #expect(try Library.load(from: URL(fileURLWithPath: "/nonexistent/library.json")) == Library())
    }

    @Test func removingGroupUnassignsHosts() {
        let group = HostGroup(name: "g")
        var library = Library(groups: [group], hosts: ["a": HostMetadata(groupID: group.id, os: .debian)])
        #expect(library.hostCount(in: group, among: ["a", "b"]) == 1)
        library.removeGroup(group.id)
        #expect(library.groups.isEmpty)
        #expect(library.metadata(for: "a") == HostMetadata(os: .debian))
    }
}

@Suite struct TabSelectionTests {
    @Test func selectsNeighbor() {
        #expect(selectionAfterClosing(2, in: [1, 2, 3], selected: 2) == 3)
        #expect(selectionAfterClosing(3, in: [1, 2, 3], selected: 3) == 2)
        #expect(selectionAfterClosing(1, in: [1], selected: 1) == nil)
    }

    @Test func keepsSelectionWhenClosingAnother() {
        #expect(selectionAfterClosing(1, in: [1, 2, 3], selected: 3) == 3)
    }
}

@Suite struct LibraryQuarantineTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func corruptFileIsMovedAside() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("library.json")
        try Data("{ roto".utf8).write(to: url)

        let result = try Library.loadOrQuarantine(from: url, now: Date(timeIntervalSince1970: 0))
        #expect(result.library == Library())
        #expect(result.quarantinedTo?.lastPathComponent == "library.json.corrupt-1970-01-01T00-00-00Z")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: #require(result.quarantinedTo)) == Data("{ roto".utf8))
    }

    @Test func quarantinesInSameSecondDoNotCollide() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("library.json")
        let now = Date(timeIntervalSince1970: 0)

        try Data("{ uno".utf8).write(to: url)
        let first = try Library.loadOrQuarantine(from: url, now: now).quarantinedTo
        try Data("{ dos".utf8).write(to: url)
        let second = try Library.loadOrQuarantine(from: url, now: now).quarantinedTo

        #expect(second?.lastPathComponent == "library.json.corrupt-1970-01-01T00-00-00Z-2")
        #expect(try Data(contentsOf: #require(first)) == Data("{ uno".utf8))
        #expect(try Data(contentsOf: #require(second)) == Data("{ dos".utf8))
    }

    @Test func validFileLoadsWithoutQuarantine() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("library.json")
        let library = Library(groups: [HostGroup(name: "g")])
        try library.save(to: url)

        let result = try Library.loadOrQuarantine(from: url)
        #expect(result.library == library)
        #expect(result.quarantinedTo == nil)
    }

    @Test func missingFileIsEmpty() throws {
        let result = try Library.loadOrQuarantine(from: URL(fileURLWithPath: "/nonexistent/library.json"))
        #expect(result.library == Library())
        #expect(result.quarantinedTo == nil)
    }
}
