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
}
