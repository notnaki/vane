import AppKit
import XCTest
@testable import vane

@MainActor final class NativeSidebarLiveScrollTests: XCTestCase {
    /// A swipe that claims the gesture swallows the list's end: hover must come back anyway.
    func testSwipeClaimEndsTheListsLiveScroll() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        scroll.documentView = row
        window.contentView = scroll
        NativeSidebarLiveScroll.install()
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        XCTAssertTrue(NativeSidebarLiveScroll.scrolls(row))
        NativeSidebarLiveScroll.end(in: window)
        XCTAssertFalse(NativeSidebarLiveScroll.scrolls(row))
        window.contentView = nil
    }

    /// AppKit asks every row where the window may be dragged from: once a scroll, not once a frame.
    func testScrollingListLeavesTheWindowsDragAreaForItsEnd() async throws {
        let reset = NSSelectorFromString("_resetDragMarginsIfNeeded")
        try XCTSkipUnless(NSWindow.instancesRespond(to: reset)
            && NSWindow.instancesRespond(to: NSSelectorFromString("_needsToResetDragMargins"))
            && NSWindow.instancesRespond(to: NSSelectorFromString("_setNeedsToResetDragMargins:")),
            "AppKit no longer works this way")
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        window.contentView = scroll
        NativeSidebarLiveScroll.install()
        func pending() -> Bool? { window.value(forKey: "_needsToResetDragMargins") as? Bool }
        func frame() {
            window.setValue(true, forKey: "needsToResetDragMargins")
            window.perform(reset)
        }
        frame()
        XCTAssertEqual(pending(), false)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        frame()
        XCTAssertEqual(pending(), true)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(pending(), false, "The scroll's end settles it")
        window.contentView = nil
    }
}
