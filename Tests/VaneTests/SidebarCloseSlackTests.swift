import XCTest
@testable import vane

/// Closing a tab at the bottom of a scrolled sidebar must not shrink the content while
/// the pointer is still there, or the offset clamps and every row above jumps down.
@MainActor final class SidebarCloseSlackTests: XCTestCase {
    func testHoveredSidebarHoldsItsHeightUntilThePointerLeaves() {
        let viewport = SidebarViewportHeight()
        viewport.measure(800)
        XCTAssertEqual(viewport.held, 0, "nothing is held without the pointer")
        viewport.hover(true)
        XCTAssertEqual(viewport.held, 800)
        viewport.measure(760)
        XCTAssertEqual(viewport.held, 800, "a close keeps the slack")
        viewport.measure(840)
        XCTAssertEqual(viewport.held, 840, "a new tab still grows it")
        viewport.hover(false)
        XCTAssertEqual(viewport.held, 0)
    }
}
