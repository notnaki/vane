import XCTest
@testable import vane

@MainActor final class SidebarTidyExitTests: XCTestCase {
    func testDividerLingersOnlyUntilItsFadeIsOver() {
        let exit = SidebarTidyExit()
        let space = UUID()
        XCTAssertFalse(exit.leaving(shown: true, in: space))
        XCTAssertTrue(exit.arriving)
        XCTAssertFalse(exit.leaving(shown: true, in: space))
        XCTAssertFalse(exit.arriving)
        // Today empties: the divider stays, fading, until the fade it began is over.
        XCTAssertTrue(exit.leaving(shown: false, in: space))
        let generation = exit.generation
        XCTAssertTrue(exit.leaving(shown: false, in: space))
        XCTAssertTrue(exit.finish(generation))
        XCTAssertFalse(exit.leaving(shown: false, in: space))
        XCTAssertFalse(exit.finish(generation))
    }

    func testReturningOrSwitchingSpaceCancelsTheExit() {
        let exit = SidebarTidyExit()
        let space = UUID()
        _ = exit.leaving(shown: true, in: space)
        XCTAssertTrue(exit.leaving(shown: false, in: space))
        let stale = exit.generation
        XCTAssertFalse(exit.leaving(shown: true, in: space))
        // Back before it had gone: the same divider stays, so nothing is inserted.
        XCTAssertFalse(exit.arriving)
        XCTAssertFalse(exit.finish(stale))
        // Another Space never shows this one's divider fading.
        XCTAssertFalse(exit.leaving(shown: false, in: UUID()))
    }
}
