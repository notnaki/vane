import SwiftUI
import XCTest
@testable import Vane

/// Rows keep their size up to the standard text size, and hold their text past it.
@MainActor final class LargeTextTests: XCTestCase {
    private let long = "The free encyclopedia that anyone can edit, in more than three hundred languages"
    private func height(_ view: some View, _ type: DynamicTypeSize, width: CGFloat = 370) -> CGFloat {
        UIHostingController(rootView: view.environment(\.dynamicTypeSize, type)).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    func testRowsGrowOnlyWithLargerText() {
        let row = Row(title: long, detail: "en.wikipedia.org", icon: AnyView(Image(systemName: "star"))) {}
        for type in [DynamicTypeSize.xSmall, .large] { XCTAssertEqual(height(row, type), Look.rowHeight, accuracy: 0.01) }
        // Three lines of title and its site under them.
        XCTAssertGreaterThan(height(row, .accessibility5), 4 * 50)
    }

    func testAWrappingTextKeepsItsHeightUpToTheStandardSizeAndIsWholeAboveIt() {
        let text = Text(long)
        XCTAssertEqual(height(text.room(height: 44), .large, width: 200), 44, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(height(text.room(height: 44), .accessibility5, width: 200), height(text, .accessibility5, width: 200))
    }

    func testAWiderReachMovesNothing() {
        let icon = Color.red.frame(width: 34, height: 34)
        let controller = UIHostingController(rootView: icon.reach(x: 5, y: 5))
        XCTAssertEqual(controller.sizeThatFits(in: CGSize(width: 500, height: 500)), CGSize(width: 34, height: 34))
    }
}
