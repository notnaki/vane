import Combine
import XCTest
@testable import vane

@MainActor final class SpaceSavePublicationTests: XCTestCase {
    private func manager() throws -> ProfileManager {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return ProfileManager(directory: directory, sandboxed: true)
    }

    func testMissingAndMalformedEmptyFilesPublishSuccessfulRepair() throws {
        let manager = try manager(), profile = manager.active.id
        let file = ProfileManager.spacesURL(for: profile, in: manager.directory)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        var revisions = 0
        let subscription = manager.$spacesRevision.dropFirst().sink { _ in revisions += 1 }
        defer { subscription.cancel() }
        XCTAssertTrue(manager.saveSpaces([], for: profile))
        XCTAssertEqual(revisions, 1)
        try Data("malformed".utf8).write(to: file)
        XCTAssertTrue(manager.saveSpaces([], for: profile))
        XCTAssertEqual(revisions, 2)
        XCTAssertEqual(try JSONDecoder().decode([Space].self, from: Data(contentsOf: file)), [])
        XCTAssertTrue(manager.saveSpaces([], for: profile))
        XCTAssertEqual(revisions, 2)
    }

    func testCommittedStaleLayoutAndForeignRecordRepairsPublish() throws {
        let manager = try manager(), profile = manager.active.id
        let file = ProfileManager.spacesURL(for: profile, in: manager.directory)
        var space = Space(name: "Repair", profileID: profile, tabURLs: [URL(string: "https://example.com/new")!])
        space.layout = SpaceLayout(tabs: [], pins: Pins(), today: Pins(), splits: [], selected: nil)
        try space.layout!.validate()
        XCTAssertFalse(space.layout!.matches(space))
        try JSONEncoder().encode([space]).write(to: file)
        var revisions = 0
        let subscription = manager.$spacesRevision.dropFirst().sink { _ in revisions += 1 }
        defer { subscription.cancel() }
        XCTAssertTrue(manager.saveSpaces([space], for: profile))
        XCTAssertEqual(revisions, 1)
        let repaired = try XCTUnwrap(manager.spaces(for: profile).first)
        XCTAssertTrue(try XCTUnwrap(repaired.layout).matches(repaired))
        XCTAssertTrue(manager.saveSpaces([repaired], for: profile))
        XCTAssertEqual(revisions, 1)
        try JSONEncoder().encode([repaired, Space(name: "Foreign", profileID: UUID())]).write(to: file)
        XCTAssertTrue(manager.saveSpaces([repaired], for: profile))
        XCTAssertEqual(revisions, 2)
        XCTAssertEqual(try JSONDecoder().decode([Space].self, from: Data(contentsOf: file)), [repaired])
    }

    func testDeletedProfileCannotBeRecreatedByStaleSave() throws {
        let manager = try manager()
        let victim = manager.create(name: "Removed")
        let space = Space(name: "Stale", profileID: victim.id)
        XCTAssertTrue(manager.saveSpaces([space], for: victim.id))
        XCTAssertTrue(manager.delete(victim.id))
        let file = ProfileManager.spacesURL(for: victim.id, in: manager.directory)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        let revision = manager.spacesRevision
        var changes = 0
        let subscription = manager.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        XCTAssertFalse(manager.saveSpaces([space], for: victim.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(manager.spacesRevision, revision)
        XCTAssertEqual(changes, 0)
    }

}
