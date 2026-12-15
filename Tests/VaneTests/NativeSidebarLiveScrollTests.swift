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
}
