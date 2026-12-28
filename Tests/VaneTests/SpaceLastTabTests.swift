import XCTest
@testable import vane

/// The row each Space was left on, kept in memory and written to the defaults after the switch.
@MainActor final class SpaceLastTabTests: XCTestCase {
    func testRememberedRowIsReadAtOnceAndWrittenOnTheNextTurn() async throws {
        TestEnvironment.prepare()
        let space = UUID(), other = UUID()
        defer {
            Spaces.rememberTab(nil, in: space)
            Spaces.rememberTab(nil, in: other)
        }
        Spaces.rememberTab("https://one.example/", in: space)
        Spaces.rememberTab("https://two.example/", in: other)
        XCTAssertEqual(Spaces.lastTab(in: space), "https://one.example/")
        XCTAssertEqual(Spaces.lastTab(in: other), "https://two.example/")

        // One write for both rows, once the turn that changed them is over.
        try await Task.sleep(for: .milliseconds(50))
        let stored = UserDefaults.vane.dictionary(forKey: "lastSpaceTab") as? [String: String]
        XCTAssertEqual(stored?[space.uuidString], "https://one.example/")
        XCTAssertEqual(stored?[other.uuidString], "https://two.example/")

        Spaces.rememberTab(nil, in: space)
        XCTAssertNil(Spaces.lastTab(in: space), "a blank tab forgets the row")
        try await Task.sleep(for: .milliseconds(50))
        let after = UserDefaults.vane.dictionary(forKey: "lastSpaceTab") as? [String: String]
        XCTAssertNil(after?[space.uuidString])
        XCTAssertEqual(after?[other.uuidString], "https://two.example/")
    }

    func testADeletedProfileTakesItsSpacesRowsWithIt() throws {
        TestEnvironment.prepare()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("last-tab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProfileManager(directory: directory, sandboxed: true)
        let kept = manager.createSpace(name: "Kept", in: manager.profiles[0].id)
        let work = manager.create(name: "Work")
        let gone = manager.createSpace(name: "Gone", in: work.id)
        defer { for space in [kept.id, gone.id] { Spaces.rememberTab(nil, in: space) } }
        Spaces.rememberTab("https://one.example/", in: kept.id)
        Spaces.rememberTab("https://two.example/", in: gone.id)
        XCTAssertTrue(manager.delete(work.id))
        XCTAssertEqual(Spaces.lastTab(in: kept.id), "https://one.example/")
        XCTAssertNil(Spaces.lastTab(in: gone.id))
    }
}
