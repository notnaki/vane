import XCTest
@testable import vane

/// Engine.swift, first half: state a tab carries across a section move. Windowless.
@MainActor
final class WiderEngine1Tests: XCTestCase {
    func testPinnedRowMovedToFavouritesKeepsThePageItWasPinnedAt() {
        TestEnvironment.prepare()
        let home = URL(string: "https://example.com/home")!
        let wander = URL(string: "https://example.com/wander")!
        let tab = Tab()
        tab.kind = .pinned
        tab.restore(url: wander, home: home, parked: Parked(title: "Wandered"))
        XCTAssertEqual(tab.homeURL, home)
        tab.kind = .favourite
        XCTAssertEqual(tab.homeURL, home)
        XCTAssertFalse(tab.atHome)
        tab.kind = .today
        XCTAssertNil(tab.homeURL)
    }
}
