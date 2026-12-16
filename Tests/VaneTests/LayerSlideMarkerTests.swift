import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class LayerSlideMarkerTests: XCTestCase {
    private final class PageView: NSView {}
    private struct Page: NSViewRepresentable {
        func makeNSView(context: Context) -> PageView { PageView() }
        func updateNSView(_ view: PageView, context: Context) {}
    }

    /// The sidebar sits over the page's left edge with its slide marker behind it. Hidden, it
    /// is inert and the page takes the click; shown over the page, the marker keeps it.
    func testMarkerLetsClicksThroughOnlyWhileItsSurfaceIsHidden() throws {
        var marker: NSView?
        var hidden = true
        let host = NSHostingView(rootView: ZStack(alignment: .leading) {
            Page()
            Color.clear.allowsHitTesting(false)
                .frame(width: 200)
                .background(LayerSlideMarker(passesClicks: { _ in hidden }) { marker = $0 })
                .geometryGroup()
                .zIndex(1)
        }.frame(width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let covering = try XCTUnwrap(marker)
        let point = NSPoint(x: 100, y: 200)
        XCTAssertTrue(covering.convert(covering.bounds, to: nil).contains(point), "the marker covers the click")
        XCTAssertTrue(host.hitTest(point) is PageView, "got \(String(describing: host.hitTest(point)))")
        hidden = false
        XCTAssertTrue(host.hitTest(point) === covering, "got \(String(describing: host.hitTest(point)))")
        XCTAssertTrue(host.hitTest(NSPoint(x: 400, y: 200)) is PageView)
    }

    /// The rule the sidebar's marker, rows and window-drag ground all ask at the click.
    func testSidebarCountsAsHiddenOnlyWhenPutAwayOrUnderTheLibrary() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        defer {
            store.libraryOpen = false
            store.window = nil
            TabStore.all.removeAll { $0 === store }
            window.close()
        }
        var hidden: Bool { LibrarySidebarCover.hidesSidebar(in: window) }

        store.sidebarShown = true
        XCTAssertFalse(hidden, "docked")
        store.sidebarShown = false
        XCTAssertTrue(hidden, "hidden")
        store.sidebarPeeking = true
        XCTAssertFalse(hidden, "out over the page")
        store.sidebarPeeking = false
        store.sidebarShown = true
        store.libraryOpen = true
        XCTAssertTrue(hidden, "under the Library")
    }
}
