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
