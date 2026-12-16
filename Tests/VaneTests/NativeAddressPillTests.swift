import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class NativeAddressPillTests: XCTestCase {
    func testToolbarPopoverInkIgnoresOppositePageTint() throws {
        for browser in [ColorScheme.light, .dark] {
            let sample = HStack(spacing: 0) {
                Rectangle().frame(width: 10, height: 10)
                Color.clear.frame(width: 10, height: 10)
            }
            .toolbarPopoverSurface()
            .foregroundStyle(browser == .light ? Color.white : Color.black)
            .environment(\.popoverScheme, browser)
            .environment(\.colorScheme, browser == .light ? .dark : .light)
            .background(browser == .light ? Color.black : Color.white)
            let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: sample).cgImage))
            let ink = try XCTUnwrap(pixels.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB)).redComponent
            let surface = try XCTUnwrap(pixels.colorAt(x: 15, y: 5)?.usingColorSpace(.sRGB)).redComponent
            XCTAssertGreaterThan(browser == .light ? surface - ink : ink - surface, 0.6)
        }
    }

    private func fixture(isPrivate: Bool = false) -> TabStore {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: isPrivate, profileID: UUID(), session: [])
        store.sharingReady = false
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(store.tabs)
            Store.forget(store.profileID)
        }
        store.tabs = (0..<2).map { i in
            let tab = Tab(isPrivate: isPrivate, profileID: store.profileID)
            tab.park(url: URL(string: "https://www.example\(i).com/page")!, Parked(title: "Page \(i)"))
            return tab
        }
        return store
    }

    private func mount(_ store: TabStore, available: CGFloat = .infinity,
                       pointer: SidebarPointer = SidebarPointer()) -> (NSWindow, NativeAddressPillView) {
        let sidebar = SidebarWidth.fitting(SidebarWidth.shared.width, in: available)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: sidebar, height: 60), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        store.sidebarShown = true
        let host = NSHostingView(rootView: NativeAddressPill(store: store, pointer: pointer, dragPreview: nil)
            .frame(width: sidebar - Look.inset * 2)
            .environment(\.sidebarWindowWidth, available)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let pill = Self.find(in: host)
        XCTAssertNotNil(pill)
        addTeardownBlock { @MainActor in
            window.contentView = nil
            store.window = nil
        }
        return (window, pill ?? NativeAddressPillView())
    }

    private static func find(in view: NSView) -> NativeAddressPillView? {
        if let pill = view as? NativeAddressPillView { return pill }
        return view.subviews.lazy.compactMap { find(in: $0) }.first
    }

    /// Lets the pill's after-the-turn reads land.
    private func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    private func click(_ pill: NativeAddressPillView, at point: NSPoint) {
        guard let window = pill.window else { return XCTFail("No window") }
        let location = pill.convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { pill.mouseDown(with: event) } else { pill.mouseUp(with: event) }
        }
    }

    func testPageFocusRestoresSidebarAndManualShowExits() {
        let store = fixture()
        store.sidebarShown = true
        store.togglePageFocus()
        XCTAssertTrue(store.pageFocused)
        XCTAssertFalse(store.sidebarShown)
        store.togglePageFocus()
        XCTAssertTrue(store.sidebarShown)
        store.sidebarShown = false
        store.togglePageFocus()
        store.togglePageFocus()
        XCTAssertFalse(store.sidebarShown)
        XCTAssertFalse(store.pageFocused)
        store.togglePageFocus()
        store.toggleSidebar()
        XCTAssertTrue(store.sidebarShown)
        XCTAssertFalse(store.pageFocused)
    }

    func testFocusTravelsWithTheWindowNotTheParkedProfile() {
        let departing = fixture(), arriving = fixture()
        departing.sidebarShown = true
        departing.togglePageFocus()
        arriving.inheritSidebar(from: departing)
        XCTAssertFalse(departing.pageFocused)
        XCTAssertTrue(arriving.pageFocused)
        XCTAssertFalse(arriving.sidebarShown)
        arriving.togglePageFocus()
        XCTAssertTrue(arriving.sidebarShown)
    }

    func testPageMenuTargetsOnlyVisiblePaneAndCapturedPage() throws {
        let store = fixture()
        let first = store.tabs[0], second = store.tabs[1]
        let url = try XCTUnwrap(second.currentURL)
        store.current = first.id
        var calls = 0
        let menu = ToolbarPageMenu(store: store, tab: second, url: url)
        menu.run { calls += 1 }
        XCTAssertEqual(calls, 0)
        store.splits = [try XCTUnwrap(Split(tabs: [first.id, second.id]))]
        menu.run { calls += 1 }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(store.active === second)
        let stale = ToolbarPageMenu(store: store, tab: second, url: try XCTUnwrap(first.currentURL))
        stale.run { calls += 1 }
        store.profileVisible = false
        menu.run { calls += 1 }
        XCTAssertEqual(calls, 1)
    }

    func testToolbarLinkPillReservesTwoTargetsButOnlyShareInPrivateWindows() throws {
        for isPrivate in [false, true] {
            let store = fixture(isPrivate: isPrivate)
            let tab = try XCTUnwrap(store.tabs.first)
            let host = NSHostingView(rootView: ToolbarLinkPill(store: store, tab: tab,
                copied: false, copyLink: {}).buttonStyle(TactileButtonStyle()))
            let size = MainToolbar.groupHeight
            XCTAssertEqual(host.fittingSize, CGSize(width: isPrivate ? size : 2 * size, height: size))
            if !isPrivate {
                store.toggleFavourite(tab.id)
                XCTAssertEqual(tab.kind, .favourite)
                XCTAssertEqual(host.fittingSize.width, 2 * size)
                store.toggleFavourite(tab.id)
                XCTAssertEqual(tab.kind, .today)
            }
        }
    }

    func testToolbarReportsFullAddressSlotInWindowCoordinates() {
        let store = fixture()
        store.current = store.tabs[0].id
        let host = NSHostingView(rootView:
            MainToolbarRow(spacing: 8) {
                Color.clear.frame(width: 92, height: 24)
                AddressPill(store: store, tab: store.active, plain: true, actions: false)
            }
            .frame(width: 900, height: 36)
            .padding(.leading, 200)
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 36),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        window.contentView = host
        defer { window.contentView = nil; store.window = nil }
        host.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(1)
        while store.toolbarAddress.frame.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        let frame = store.toolbarAddress.frame
        XCTAssertEqual(frame.midX, 650, accuracy: 1)
        XCTAssertEqual(frame.midY, 18, accuracy: 1)
        XCTAssertEqual(frame.width, 700, accuracy: 1)
    }

    /// Follows the selected tab by itself: the prompt with no page, the host with one, and
    /// what the keyboard endpoint says and does about it.
    func testFollowsTheSelectedTabAndOpensTheCommandBar() {
        let store = fixture()
        let (window, pill) = mount(store)
        XCTAssertEqual(pill.bounds.height, Look.pillHeight)
        XCTAssertNil(pill.tab)
        XCTAssertEqual(pill.address, "")
        XCTAssertEqual(pill.endpoint.accessibilityLabel(), "Address and Search")
        XCTAssertEqual(pill.endpoint.accessibilityValue() as? String, "Empty")
        XCTAssertEqual(pill.endpoint.accessibilityCustomActions()?.map(\.name),
                       ["Copy Link", "Site Controls", "Actual Size"])
        XCTAssertTrue(store.mountedAddressEndpoint === pill.endpoint)

        // No page: the bar opens to make one.
        click(pill, at: NSPoint(x: 40, y: Look.pillHeight / 2))
        XCTAssertEqual(store.palette, .newTab)
        store.palette = nil

        let tabs = store.tabs
        store.current = tabs[0].id
        XCTAssertTrue(pill.tab === tabs[0])
        XCTAssertEqual(pill.host, "example0.com")
        XCTAssertEqual(pill.endpoint.accessibilityValue() as? String, "https://www.example0.com/page")
        store.current = tabs[1].id
        XCTAssertTrue(pill.tab === tabs[1])
        XCTAssertEqual(pill.host, "example1.com")

        // A change to the page itself lands after the turn, as the SwiftUI pill re-read it.
        tabs[1].zoom = 1.25
        settle { pill.zoom != nil }
        XCTAssertEqual(pill.zoom, "125%")
        XCTAssertEqual(pill.endpoint.accessibilityValue() as? String,
                       "https://www.example1.com/page, zoomed to 125%")

        // The label is the pill's: a click on it opens the bar on the page's address.
        XCTAssertTrue(pill.hitTest(pill.convert(NSPoint(x: 40, y: Look.pillHeight / 2), to: pill.superview)) === pill)
        click(pill, at: NSPoint(x: 40, y: Look.pillHeight / 2))
        XCTAssertEqual(store.palette, .address)
        store.palette = nil
        // So does VoiceOver's press on the endpoint.
        XCTAssertTrue(pill.endpoint.accessibilityPerformPress())
        XCTAssertEqual(store.palette, .address)
        store.palette = nil

        // The Site Controls action opens the popover's state; a tab switch closes it.
        XCTAssertTrue(pill.endpoint.accessibilityCustomActions()?.first { $0.name == "Site Controls" }?
            .handler?() ?? false)
        XCTAssertTrue(pill.siteControls.shown)
        store.current = tabs[0].id
        XCTAssertFalse(pill.siteControls.shown)

        // A selection that goes away settles on the empty pill after the turn.
        store.current = nil
        settle { pill.tab == nil }
        XCTAssertNil(pill.tab)
        XCTAssertEqual(pill.address, "")
        _ = window
    }

    /// Narrower than the default sidebar: the compact face, which has its menu and no glyphs.
    func testNarrowSidebarUsesTheCompactFace() {
        let store = fixture()
        let (window, pill) = mount(store, available: SidebarWidth.minimum)
        XCTAssertTrue(SidebarChromeLayout(width: SidebarWidth.fitting(SidebarWidth.shared.width,
                                                                        in: SidebarWidth.minimum)).compact)
        store.current = store.tabs[0].id
        settle()
        XCTAssertTrue(pill.contentHost.rootView.inputs.compact)
        XCTAssertFalse(pill.glyphHost.rootView.inputs.full)
        XCTAssertEqual(pill.contentHost.rootView.inputs.host, "example0.com")
        _ = window
    }
    /// The glyphs take their own clicks; one in the gap between Copy Link and Site Controls
    /// is the pill's, as it was when SwiftUI hit-tested the whole pill.
    func testClickBetweenGlyphsOpensTheCommandBar() {
        let store = fixture()
        let pointer = SidebarPointer()
        pointer.inside = true
        let (window, pill) = mount(store, pointer: pointer)
        store.current = store.tabs[0].id
        settle()
        window.contentView?.layoutSubtreeIfNeeded()
        settle()
        let frames = pill.glyphHitFrames.sorted { $0.minX < $1.minX }
        XCTAssertEqual(frames.count, 2)
        guard frames.count == 2 else { return }
        let y = frames[0].midY
        let onGlyph = NSPoint(x: frames[0].midX, y: y)
        let gap = NSPoint(x: (frames[0].maxX + frames[1].minX) / 2, y: y)
        XCTAssertLessThan(frames[0].maxX, frames[1].minX)
        XCTAssertTrue(pill.hitTest(pill.convert(onGlyph, to: pill.superview)) === pill.glyphHost)
        XCTAssertTrue(pill.hitTest(pill.convert(gap, to: pill.superview)) === pill)
        click(pill, at: gap)
        XCTAssertEqual(store.palette, .address)
        store.palette = nil
    }
}
