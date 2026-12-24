import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class NativeTopRowTests: XCTestCase {
    private func fixture() -> TabStore {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        store.sharingReady = false
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(store.tabs)
            Store.forget(store.profileID)
        }
        store.tabs = (0..<2).map { _ in Tab(profileID: store.profileID) }
        return store
    }

    private func mount(_ store: TabStore, available: CGFloat = .infinity,
                       inSidebar: Bool = false) -> (NSWindow, NSView, NativeTopRowView) {
        let sidebar = SidebarWidth.fitting(SidebarWidth.shared.width, in: available)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: sidebar, height: 60), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: NativeTopRow(store: store)
            .frame(width: sidebar - Look.inset * 2)
            .environment(\.sidebarWindowWidth, available)
            .environment(\.windowDragGroundInSidebar, inSidebar)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let row = Self.find(in: host)
        XCTAssertNotNil(row)
        addTeardownBlock { @MainActor in window.contentView = nil }
        return (window, host, row ?? NativeTopRowView())
    }

    private static func find(in view: NSView) -> NativeTopRowView? {
        if let row = view as? NativeTopRowView { return row }
        return view.subviews.lazy.compactMap { find(in: $0) }.first
    }

    /// Laid out as `TopRowContent`, following the selected tab's navigation by itself, and
    /// leaving its bare ground to the window drag beneath.
    func testFollowsTheSelectedTabAndLaysOutLikeTheSwiftUIRow() {
        let store = fixture()
        let (window, host, row) = mount(store)
        let layout = SidebarChromeLayout(width: row.bounds.width + Look.inset * 2)
        XCTAssertFalse(layout.usesOverflow)
        XCTAssertEqual(row.bounds.height, Look.topRow)
        XCTAssertEqual(row.toggle.frame.minX, Look.trafficLights + layout.headerSpacing, accuracy: 0.5)
        XCTAssertEqual(row.reload.frame.maxX, row.bounds.maxX, accuracy: 0.5)
        XCTAssertEqual(row.reload.frame.minX - row.forward.frame.maxX, layout.navigationSpacing, accuracy: 0.5)
        XCTAssertTrue(row.overflow.isHidden)

        XCTAssertFalse(row.back.isAccessibilityEnabled())
        XCTAssertFalse(row.reload.isAccessibilityEnabled(), "No page: reload stays, disabled")
        let tabs = store.tabs
        store.current = tabs[0].id
        XCTAssertTrue(row.reload.isAccessibilityEnabled())
        tabs[0].canGoBack = true
        tabs[0].loading = true
        XCTAssertTrue(row.back.isAccessibilityEnabled())
        XCTAssertNotNil(row.back.accessibilityCustomActions(), "History is offered where there is one")
        XCTAssertNil(row.forward.accessibilityCustomActions())
        let showMenu = #selector(NSView.accessibilityPerformShowMenu)
        XCTAssertTrue(row.back.isAccessibilitySelectorAllowed(showMenu))
        XCTAssertFalse(row.forward.isAccessibilitySelectorAllowed(showMenu))
        XCTAssertEqual(row.reload.accessibilityLabel(), "Stop Loading")
        XCTAssertEqual(row.back.accessibilityHelp(), "Back. Hold for recent pages. ⌘[")
        store.current = tabs[1].id
        XCTAssertFalse(row.back.isAccessibilityEnabled())
        XCTAssertEqual(row.reload.accessibilityLabel(), "Reload Page")
        tabs[0].canGoBack = false
        tabs[1].canGoForward = true
        XCTAssertTrue(row.forward.isAccessibilityEnabled())

        let glyph = row.back.convert(NSPoint(x: Look.control / 2, y: Look.control / 2), to: nil)
        XCTAssertTrue(host.hitTest(glyph) === row.back)
        let lights = row.convert(NSPoint(x: Look.trafficLights / 2, y: Look.topRow / 2), to: nil)
        XCTAssertFalse(host.hitTest(lights)?.isDescendant(of: row) ?? false)
        _ = window
    }

    /// Too narrow for every target: the toggle joins reload in the overflow menu.
    func testNarrowRowMovesReloadAndToggleIntoOverflow() {
        let store = fixture()
        let (window, _, row) = mount(store, available: SidebarWidth.minimum)
        XCTAssertTrue(SidebarChromeLayout(width: row.bounds.width + Look.inset * 2).usesOverflow)
        XCTAssertTrue(row.toggle.isHidden)
        XCTAssertTrue(row.reload.isHidden)
        XCTAssertFalse(row.overflow.isHidden)
        XCTAssertEqual(row.overflow.frame.maxX, row.bounds.maxX, accuracy: 0.5)
        XCTAssertEqual(row.overflow.accessibilityLabel(), "Navigation Actions")
        _ = window
    }

    /// A hidden sidebar is only slid away, so the row keeps its frame over the page's
    /// top-left corner. Its buttons must leave those clicks to the page (Google Docs' menus).
    func testHiddenSidebarLeavesClicksToThePage() {
        let store = fixture()
        let (window, host, row) = mount(store, inSidebar: true)
        store.window = window
        let glyph = row.back.convert(NSPoint(x: Look.control / 2, y: Look.control / 2), to: nil)
        XCTAssertTrue(host.hitTest(glyph) === row.back)
        store.sidebarShown = false
        XCTAssertNil(host.hitTest(glyph).flatMap { $0.isDescendant(of: row) ? $0 : nil })
        store.sidebarShown = true
        XCTAssertTrue(host.hitTest(glyph) === row.back)
    }
}
