import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class FavouriteTileHitTests: XCTestCase {
    /// A click in the gap between tiles selects the nearest tile instead of nothing.
    func testClickInGridGapSelectsNearestTile() throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let store = TabStore(isPrivate: true)
        store.sharingReady = false
        store.tabs = (0..<3).map { index in
            let tab = Tab(isPrivate: true, profileID: store.profileID)
            tab.park(url: URL(string: "https://example\(index).com/")!, Parked(title: "Tile \(index)", needsRecovery: true))
            return tab
        }
        store.syncShapes()
        for tab in store.tabs { store.move(tab.id, to: .favourite) }
        addTeardownBlock { @MainActor in
            store.dropStashes()
            SharedTabs.release(store.tabs)
            TabStore.all.removeAll { $0 === store }
        }
        let width: CGFloat = 240
        let host = NSHostingView(rootView: Favorites(store: store).environmentObject(SidebarDragPreview())
            .frame(width: width).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        // Three columns of equal width with `Look.inset` between them.
        let tile = (width - 2 * Look.inset) / 3
        let middle = host.bounds.height - Look.tileHeight / 2
        var stamp = ProcessInfo.processInfo.systemUptime
        func click(x: CGFloat) -> Int? {
            store.current = nil
            stamp += 2
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try! XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: middle),
                    modifierFlags: [], timestamp: stamp, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                NSApp.sendEvent(event)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            return store.tabs.firstIndex { $0.id == store.current }
        }
        XCTAssertEqual(click(x: tile / 2), 0)
        // Just inside the gap on each side of the first boundary.
        XCTAssertEqual(click(x: tile + 1), 0)
        XCTAssertEqual(click(x: tile + Look.inset - 1), 1)
    }
}
