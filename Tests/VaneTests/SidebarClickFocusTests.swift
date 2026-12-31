import AppKit
import WebKit
import XCTest
@testable import vane

/// A click in the sidebar acts on the sidebar and leaves the keyboard with the page: rows
/// take focus for Tab, and one that kept it after a click had ↑ and ↓ walk the tabs.
@MainActor final class SidebarClickFocusTests: XCTestCase {
    func testAClickInTheSidebarLeavesTheKeyboardWithThePage() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        let store = TabStore(session: [])
        store.sharingReady = false
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        store.sidebarShown = true
        let first = store.newBlankTab(), second = store.newBlankTab()
        for tab in [first, second] { tab.web.loadHTMLString("<p>Page", baseURL: nil) }
        store.palette = nil
        let host = BrowserWindowHost(shown: ShownStore(store))
        window.contentView = host
        defer {
            window.contentView = nil; store.window = nil; window.close()
            store.spaceGesture.monitor.remove(); store.librarySwipeMonitor.remove()
            let tabs = store.tabs
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs); tabs.forEach { $0.tearDown() }
        }
        window.orderFrontRegardless()
        func row(_ tab: vane.Tab, in view: NSView? = nil) -> NativeSidebarRowLayoutView? {
            let view = view ?? host
            if let row = view as? NativeSidebarRowLayoutView, row.rowID.contains(tab.id.uuidString), !row.isHiddenOrHasHiddenAncestor { return row }
            return view.subviews.lazy.compactMap { row(tab, in: $0) }.first
        }
        func onPage(_ tab: vane.Tab) -> Bool {
            (window.firstResponder as? NSView)?.isDescendant(of: tab.web) == true
        }
        func press(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
        }
        func click(_ tab: vane.Tab) throws {
            let row = try XCTUnwrap(row(tab))
            try press(row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil))
        }
        // The sidebar may slide in; a row is only where it will be clicked once it rests.
        var resting = NSRect.zero
        try await compatibilityWait {
            host.layoutSubtreeIfNeeded()
            let frame = row(first).map { $0.convert($0.bounds, to: nil) } ?? .zero
            defer { resting = frame }
            guard frame.minX > 0, frame == resting else { return false }
            return second.web.window === window && second.web.bounds.width > 100
                && !second.web.isLoading
        }

        XCTAssertTrue(window.makeFirstResponder(second.web))
        try click(first)
        XCTAssertTrue(onPage(second), "The page keeps it through the click: \(String(describing: window.firstResponder))")
        try await compatibilityWait { store.current == first.id && onPage(first) }

        // Nobody has it, as after Settings: the tab shown gets it.
        window.makeFirstResponder(nil)
        try click(second)
        try await compatibilityWait { store.current == second.id && onPage(second) }

        // The other pane of a split stays on screen with the keyboard; the one picked takes it.
        store.addPane(first.id)
        try await compatibilityWait {
            host.layoutSubtreeIfNeeded()
            return store.onScreenTabs.count == 2 && first.web.window === window && second.web.window === window
        }
        try await compatibilityWait { onPage(first) }   // adding it hands the keyboard over
        store.current = second.id
        XCTAssertTrue(window.makeFirstResponder(second.web))
        store.current = first.id
        store.focusPage()
        try await compatibilityWait { onPage(first) }
    }
}
