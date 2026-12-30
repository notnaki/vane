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

    /// A hiding sidebar is laid out offscreen at once and its layer moved back into view, so
    /// the surface's clip must not cut it at the window's edge: it left only a sliver of its
    /// trailing edge sliding away over the bared page.
    func testSidebarSlidingOutIsNotCut() throws {
        for floating in [true, false] {
            let monitor = LibrarySwipeMonitor(), state = SidebarSlideState()
            state.holdingOut = true
            state.dockedSliding = !floating
            let host = NSHostingView(rootView: LibraryNavigationLayout(
                gesture: LibraryGesture(), libraryOpen: false, sidebarShown: false, floating: floating,
                slideState: state, pageGap: 8, panelWidth: 300, palettePresented: false, monitor: monitor,
                page: Color.blue, sidebar: Color.red.geometryGroup().offset(x: -400), panel: Color.green)
                .frame(width: 900, height: 400))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()

            let layer = try XCTUnwrap(monitor.slide.sidebarLayers()?.sidebar)
            let root = try XCTUnwrap(host.layer)
            // The render server's first frame: the whole layer moved back by the slide.
            layer.setAffineTransform(CGAffineTransform(translationX: 400, y: 0).concatenating(layer.affineTransform()))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 400,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            root.render(in: try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap)).cgContext)
            let leading = try XCTUnwrap(bitmap.colorAt(x: 20, y: 200))
            XCTAssertGreaterThan(leading.redComponent, 0.8, "floating \(floating): \(leading)")
            XCTAssertLessThan(leading.blueComponent, 0.5, "floating \(floating): \(leading)")
        }
    }

    /// Flicking the pointer out of the window and back keeps the edge peek out.
    func testPeekOutlastsABriefTripOutOfTheWindow() {
        var release = PeekRelease()
        let start = ContinuousClock.now
        XCTAssertFalse(release.ends(.outsideWindow, at: start))
        XCTAssertFalse(release.ends(.outsideWindow, at: start + .milliseconds(300)))
        XCTAssertFalse(release.ends(.over, at: start + .milliseconds(330)))
        XCTAssertFalse(release.ends(.outsideWindow, at: start + .milliseconds(600)), "a new trip starts over")
        XCTAssertTrue(release.ends(.outsideWindow, at: start + .milliseconds(1_000)))
        XCTAssertTrue(release.ends(.past, at: start), "past it on the page, it leaves at once")
    }

    /// Swiping back to a profile the window has already shown carries the peek to a view that
    /// is still mounted. It has to start watching the pointer again, or the sidebar stays out.
    func testPeekCarriedBackToAVisitedProfileStillCloses() async throws {
        TestEnvironment.prepare()
        let first = TabStore(profileID: UUID(), session: []), second = TabStore(profileID: UUID(), session: [])
        // Never ordered in, and far from any pointer.
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 900, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for store in [first, second] { store.sidebarShown = false }
        first.window = window
        let shown = ShownStore(first)
        let host = BrowserWindowHost(shown: shown)
        window.contentView = host
        defer {
            for store in [first, second] { store.window = nil }
            TabStore.all.removeAll { $0 === first || $0 === second }
            window.contentView = nil
            window.close()
        }
        func settle(_ time: Duration) async throws {
            let end = ContinuousClock.now + time
            while ContinuousClock.now < end {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        /// What `Windows.hop` does to the peek.
        func hop(_ from: TabStore, to: TabStore) {
            to.sidebarShown = false
            to.sidebarPeeking = true
            to.sidebarPresentationRevision &+= 1
            from.sidebarPeeking = false
            from.window = nil
            from.profileVisible = false
            to.window = window
            to.profileVisible = true
            shown.store = to
        }
        try await settle(.milliseconds(300))
        for (from, to, visit) in [(first, second, "first visit"), (second, first, "back"),
                                  (first, second, "parked docked")] {
            // The sidebar was hidden from the other profile since this one was last shown.
            if visit == "parked docked" {
                to.sidebarShown = true
                try await settle(.milliseconds(300))
            }
            hop(from, to: to)
            XCTAssertTrue(to.sidebarPeeking, visit)
            let deadline = ContinuousClock.now + .seconds(10)
            while to.sidebarPeeking, ContinuousClock.now < deadline { try await settle(.milliseconds(50)) }
            XCTAssertFalse(to.sidebarPeeking, "\(visit): the sidebar stayed out")
        }
    }
}
