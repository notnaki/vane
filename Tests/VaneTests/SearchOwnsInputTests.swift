import AppKit
import SwiftUI
import XCTest
@testable import vane

/// Open search owns the window: the browser behind it takes no shortcut and no focus (`SearchCover`).
@MainActor final class SearchOwnsInputTests: XCTestCase {
    func testOpenSearchHoldsShortcutsAndFocusBehindIt() throws {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        store.sharingReady = false
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
        }
        let host = BrowserHostingView(rootView: Color.clear)
        host.store = store
        let behind = ShortcutView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        host.addSubview(behind)
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "k",
            charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))

        store.palette = nil  // an empty window opens search by itself
        XCTAssertTrue(host.performKeyEquivalent(with: key), "closed search: the shortcut reaches the view behind")
        store.palette = .newTab
        XCTAssertFalse(host.performKeyEquivalent(with: key))
        XCTAssertFalse(host.acceptsFirstResponder)
        XCTAssertFalse(window.makeFirstResponder(behind), "nothing behind open search takes focus")
        XCTAssertTrue(SearchCover.covers(behind))
        store.palette = nil
        XCTAssertTrue(host.performKeyEquivalent(with: key))
        XCTAssertEqual(behind.taken, 2)
        XCTAssertTrue(window.makeFirstResponder(behind))
    }
}

private final class ShortcutView: NSView {
    var taken = 0
    override var acceptsFirstResponder: Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { taken += 1; return true }
}
