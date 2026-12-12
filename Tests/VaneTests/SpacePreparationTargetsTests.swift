import XCTest
@testable import vane

@MainActor final class SpacePreparationTargetsTests: XCTestCase {
    func testCyclingPastEitherEndPreparesTheWrappedSpace() {
        let profile = UUID()
        let strip = (0..<3).map { Space(name: "S\($0)", profileID: profile) }
        func targets(_ index: Int) -> [String] {
            SwipeMonitor.preparationTargets(around: index, in: strip).map { "\($0.space.name)\($0.direction)" }
        }
        XCTAssertEqual(targets(0), ["S21", "S11"])
        XCTAssertEqual(targets(1), ["S0-1", "S21"])
        XCTAssertEqual(targets(2), ["S1-1", "S0-1"])
        XCTAssertEqual(SwipeMonitor.preparationTargets(around: 0, in: Array(strip.prefix(2))).map(\.space.name), ["S1"])
        XCTAssertTrue(SwipeMonitor.preparationTargets(around: 0, in: Array(strip.prefix(1))).isEmpty)
    }
}
