import XCTest
@testable import vane

final class SpaceStripLayoutTests: XCTestCase {
    func testIconScaleResizesIconsAndDotsOnly() {
        let base = SpaceStripLayout(count: 3, availableWidth: 200)
        let large = SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.5)
        XCTAssertEqual(base.iconSize, 12)
        XCTAssertEqual(large.iconSize, 18)
        XCTAssertEqual(large.dotSize, 12)
        // Targets and spacing stay put, so the footer keeps its height and click areas.
        XCTAssertEqual(large.itemWidth, base.itemWidth)
        XCTAssertEqual(large.buttonSize, base.buttonSize)
    }

    func testIconScaleIsClampedToItsRange() {
        XCTAssertEqual(SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 9).iconSize,
                       SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.6).iconSize)
        XCTAssertEqual(SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 0).iconSize,
                       SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 0.8).iconSize)
        // The largest icon still fits inside its button.
        let largest = SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.6)
        XCTAssertLessThan(largest.iconSize, largest.buttonSize)
    }
}
