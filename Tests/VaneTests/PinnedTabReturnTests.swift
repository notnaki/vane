import AppKit
import XCTest
@testable import vane

@MainActor final class PinnedTabReturnTests: XCTestCase {
    private let home = URL(string: "about:blank#pinned-home")!
    private let away = URL(string: "about:blank#separated-page")!

    func testLastTodayTabHandsOverToMostRecentlyUsedOpenPin() {
        let d = { (t: Double) in Date(timeIntervalSince1970: t) }
        XCTAssertEqual(TabStore.recentOpenPin(kinds: [.favourite, .pinned, .pinned, .pinned],
                                              lastActive: [d(9), d(1), d(5), d(7)],
                                              open: [true, true, true, false]), 2)
        XCTAssertNil(TabStore.recentOpenPin(kinds: [.favourite, .pinned], lastActive: [d(0), d(0)],
                                            open: [true, false]))
    }

    func testUnloadingShownPinHandsOverToMostRecentOpenTab() {
        withStore { store in
            let parked = store.newBlankTab(focus: false)
            parked.park(url: away, Parked())
            let open = store.newBlankTab(focus: false)
            open.park(url: away, Parked())
            store.current = open.id
            let pin = store.newBlankTab(focus: false, as: .pinned)
            pin.park(url: home, Parked())
            store.current = pin.id
            // The parked tab is the most recent one: only "open pages only" passes it over.
            parked.lastActive = .now
            XCTAssertNotNil(open.existingWeb)

            store.close(pin.id)

            XCTAssertTrue(pin.suspended)
            XCTAssertEqual(store.current, open.id)
            XCTAssertTrue(parked.suspended, "The handover must not wake a parked tab")
        }
    }

    func testClosingAPinLeavesItLoadedInAnotherWindowShowingIt() {
        withStore { store in
            withStore { peer in
                let pin = store.newBlankTab(focus: false, as: .pinned)
                pin.park(url: home, Parked())
                peer.tabs = [pin]
                store.current = pin.id
                peer.current = pin.id
                XCTAssertFalse(pin.suspended)

                store.close(pin.id)
                XCTAssertFalse(pin.suspended, "the other window is showing it")
                XCTAssertNil(store.current)

                pin.suspend()
                pin.park(url: away, Parked())
                pin.resume()
                store.current = pin.id
                store.close(pin.id)
                XCTAssertEqual(pin.currentURL, home)
                XCTAssertFalse(pin.suspended, "sent home, and loaded there for the other window")
            }
        }
    }

    func testSeparateRestoresPinAndOpensAwayURLAtHeadOfToday() throws {
        for selected in [false, true] {
            try withStore { store in
                let pin = store.newBlankTab(focus: false, as: .pinned)
                pin.park(url: home, Parked(title: "Pinned home"))
                pin.park(url: away, Parked(title: "Away page"))
                let folder = try XCTUnwrap(store.pins.newFolder(named: "Keep this folder"))
                store.pins.move(pin.id.uuidString, into: folder.id)
                let pinsBefore = store.pins
                let existing = store.newBlankTab()
                if selected { store.current = pin.id }

                store.goHome(pin.id, separating: true)

                let today = store.tabs.filter { $0.kind == .today }
                let opened = try XCTUnwrap(today.first)
                XCTAssertNotEqual(opened.id, existing.id)
                XCTAssertEqual(opened.currentURL, away)
                XCTAssertEqual(store.current, opened.id)
                XCTAssertEqual(today.map(\.id), [opened.id, existing.id])
                XCTAssertTrue(store.tabs.first { $0.id == pin.id } === pin)
                XCTAssertEqual(pin.kind, .pinned)
                XCTAssertEqual(pin.homeURL, home)
                XCTAssertEqual(pin.currentURL, home)
                XCTAssertTrue(pin.suspended, "The background pin should not reload merely to reset it")
                XCTAssertEqual(store.pins, pinsBefore)
            }
        }
    }

    func testOrdinaryReturnDoesNotCreateTodayTab() {
        withStore { store in
            let pin = store.newBlankTab(focus: false, as: .pinned)
            pin.park(url: home, Parked())
            pin.park(url: away, Parked())
            store.current = pin.id

            store.goHome(pin.id)

            XCTAssertEqual(pin.currentURL, home)
            XCTAssertEqual(store.current, pin.id)
            XCTAssertTrue(store.tabs.allSatisfy { $0.kind != .today })
            XCTAssertFalse(pin.suspended, "Returning the visible pin must restore its page")
        }
    }

    func testSeparateAtHomeOrOnTodayDoesNotCreateDuplicate() {
        withStore { store in
            let pin = store.newBlankTab(focus: false, as: .pinned)
            pin.park(url: home, Parked())
            let today = store.newBlankTab()
            today.park(url: away, Parked())
            let before = store.tabs.map(\.id)

            store.goHome(pin.id, separating: true)
            store.goHome(today.id, separating: true)
            store.goHome(UUID(), separating: true)

            XCTAssertEqual(store.tabs.map(\.id), before)
            XCTAssertEqual(store.current, today.id)
            XCTAssertEqual(pin.currentURL, home)
            XCTAssertEqual(today.currentURL, away)
        }
    }

    private func withStore(_ body: (TabStore) throws -> Void) rethrows {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let store = TabStore(isPrivate: true)
        store.sharingReady = false
        defer {
            store.dropStashes()
            let tabs = store.tabs
            tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
        }
        try body(store)
    }
}
