import SwiftUI
import XCTest
@testable import vane

final class SpaceDotDragTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    func testDraggedDotTakesNeighbourSlotOnEntry() {
        // Rightward and leftward, one step and several.
        XCTAssertEqual(SpaceDragging.previewing([a, b, c, d], moving: a, onto: b), [b, a, c, d])
        XCTAssertEqual(SpaceDragging.previewing([a, b, c, d], moving: a, onto: d), [b, c, d, a])
        XCTAssertEqual(SpaceDragging.previewing([a, b, c, d], moving: d, onto: c), [a, b, d, c])
        XCTAssertEqual(SpaceDragging.previewing([a, b, c, d], moving: d, onto: a), [d, a, b, c])
        XCTAssertEqual(SpaceDragging.previewing([a, b, c], moving: a, onto: a), [a, b, c])
    }

    func testDropLandsWherePreviewShowsIt() {
        let strip = [a, b, c, d]
        // Dragged right across two dots, then back one.
        var order = SpaceDragging.previewing(strip, moving: a, onto: b)
        order = SpaceDragging.previewing(order, moving: a, onto: c)
        XCTAssertEqual(SpaceDragging.landing(original: strip, preview: order, moving: a), c)
        order = SpaceDragging.previewing(order, moving: a, onto: c)
        XCTAssertEqual(order, [b, a, c, d])
        XCTAssertEqual(SpaceDragging.landing(original: strip, preview: order, moving: a), b)
        // Back where it started: no move.
        order = SpaceDragging.previewing(order, moving: a, onto: b)
        XCTAssertNil(SpaceDragging.landing(original: strip, preview: order, moving: a))
    }

    func testLandingMatchesSavedReorder() {
        // Committing the landing the way `SpaceDrop` does gives the order the preview showed.
        let strip = [a, b, c, d]
        for moving in strip {
            for target in strip where target != moving {
                let preview = SpaceDragging.previewing(strip, moving: moving, onto: target)
                let landing = SpaceDragging.landing(original: strip, preview: preview, moving: moving)
                let from = strip.firstIndex(of: moving)!, to = strip.firstIndex(of: landing!)!
                XCTAssertEqual(Spaces.reordered(strip, from: from, to: to > from ? to + 1 : to), preview)
            }
        }
    }

    func testStripDrawsInPreviewOrder() {
        let p = UUID()
        let spaces = [a, b, c].map { Space(id: $0, name: "S", profileID: p) }
        XCTAssertEqual(SpaceDragging.arranged(spaces, by: [c, a, b]).map(\.id), [c, a, b])
        XCTAssertEqual(SpaceDragging.arranged(spaces, by: nil).map(\.id), [a, b, c])
        // A Space the preview doesn't know stays at the end.
        XCTAssertEqual(SpaceDragging.arranged(spaces, by: [b, a]).map(\.id), [b, a, c])
    }

    /// Every Space Move to Space lists takes the drop, another profile's too.
    @MainActor func testATabCanBeDroppedOnAnotherProfilesSpace() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: ProfileManager.defaultID)
        let tab = store.newBlankTab(focus: false)
        tab.park(url: URL(string: "https://example.test/")!, Parked(title: "Example"))
        defer {
            Dragging.shared.tab = nil
            let owned = store.tabs; TabStore.all.removeAll { $0 === store }; SharedTabs.release(owned)
        }
        let drop = SpaceDrop(store: store, space: Space(name: "Elsewhere", profileID: UUID()), strip: [], over: .constant(false))
        Dragging.shared.tab = tab.id
        XCTAssertTrue(drop.validate())
        Dragging.shared.tab = UUID()
        XCTAssertFalse(drop.validate(), "A tab of another window")
    }
}
