import XCTest
@testable import vane

@MainActor final class Feel09FeedbackTests: XCTestCase {
    private func toasts() -> Toasts {
        TestEnvironment.prepare()
        let toasts = Toasts.shared
        toasts.showing.forEach { toasts.dismiss($0) }
        addTeardownBlock { @MainActor in
            toasts.showing.forEach { toasts.dismiss($0) }
        }
        return toasts
    }

    /// The pill's margins at the page's corner match, and it clears the download box.
    func testPillKeepsEvenDistancesFromThePagesCorner() throws {
        let page = CGRect(x: 10, y: 10, width: 900, height: 600)
        let resting = ToastBounds.corner(of: page, sidebarWidth: 240, downloadsVisible: false)
        XCTAssertEqual(resting.minX + Look.inset - page.minX, 16)
        XCTAssertEqual(page.maxY - resting.maxY, 16)
        let box = try XCTUnwrap(DownloadFeedbackBounds.destination(page: page, bucket: nil, chrome: false))
        let raised = ToastBounds.corner(of: page, sidebarWidth: 240, downloadsVisible: true)
        XCTAssertEqual(box.minY - raised.maxY, Look.inset)
    }

    func testReplacedToastCannotRunItsOldActionOrHoldHover() throws {
        let toasts = toasts()
        var oldActions = 0
        Toasts.show("First", action: ("Undo", { oldActions += 1 }), in: nil)
        let old = try XCTUnwrap(toasts.current)
        toasts.hover(old, true)
        Toasts.show("Second", in: nil)
        let current = try XCTUnwrap(toasts.current)
        // SwiftUI can deliver departure hover and activation callbacks after replacement.
        toasts.hover(old, true)
        toasts.hover(old, false)
        toasts.hover(old, true)
        toasts.act(old)
        XCTAssertEqual(oldActions, 0)
        XCTAssertEqual(toasts.current?.id, current.id)
        XCTAssertTrue(toasts.hovering.isEmpty)
    }

    func testToastActionRunsOnlyOnceAndMayShowItsSuccessor() throws {
        let toasts = toasts()
        var actions = 0
        Toasts.show("First", action: ("Undo", {
            actions += 1
            Toasts.show("Undone", in: nil)
        }), in: nil)
        let first = try XCTUnwrap(toasts.current)
        toasts.act(first)
        toasts.act(first)
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(toasts.current?.text, "Undone")
    }

    func testReplacingOrRemovingStickyToastReleasesHover() throws {
        let toasts = toasts()
        let first = UUID(), second = UUID()
        Toasts.stick("Update", id: first)
        toasts.hover(try XCTUnwrap(toasts.current), true)
        Toasts.stick("New update", id: second)
        XCTAssertTrue(toasts.hovering.isEmpty)
        toasts.hover(try XCTUnwrap(toasts.current), true)
        Toasts.unstick(first)
        XCTAssertEqual(toasts.current?.id, second)
        Toasts.unstick(second)
        XCTAssertTrue(toasts.hovering.isEmpty)
    }

    func testRewrittenStickyActionRejectsStaleActivation() throws {
        let toasts = toasts()
        let id = UUID()
        var oldActions = 0, newActions = 0
        Toasts.stick("Available", id: id, action: ("Download", { oldActions += 1 }))
        let old = try XCTUnwrap(toasts.current)
        Toasts.stick("Ready", id: id, action: ("Restart", { newActions += 1 }))
        toasts.act(old)
        XCTAssertEqual(oldActions, 0)
        XCTAssertEqual(newActions, 0, "A press begun on Download must not become Restart")
        toasts.act(try XCTUnwrap(toasts.current))
        XCTAssertEqual(newActions, 1)
        XCTAssertNil(toasts.current)
    }
}
