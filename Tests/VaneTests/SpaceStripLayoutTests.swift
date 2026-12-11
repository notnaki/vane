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

    func testScaledIconsStayInsideNarrowSlots() {
        // Ten Spaces at the standard sidebar width leave ~13pt slots.
        for count in [5, 10] {
            let layout = SpaceStripLayout(count: count, availableWidth: count == 5 ? 68 : 132, iconScale: 1.6)
            XCTAssertLessThan(layout.iconSize, layout.itemWidth)
            XCTAssertLessThan(layout.dotSize, layout.itemWidth)
        }
        // The default scale is untouched by the cap.
        XCTAssertEqual(SpaceStripLayout(count: 10, availableWidth: 132).iconSize, 10)
        XCTAssertEqual(SpaceStripLayout(count: 7, availableWidth: 132).dotSize, 6.4, accuracy: 0.001)
    }
}
