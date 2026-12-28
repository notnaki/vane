import AppKit
import XCTest
@testable import vane
@testable import VaneMenu
@testable import VaneBlocker

@MainActor final class UIBugSweepTests: XCTestCase {
    func testCountsAgreeWithTheirNouns() {
        XCTAssertEqual(counted(1, "tab"), "1 tab")
        XCTAssertEqual(counted(0, "tab"), "0 tabs")
        XCTAssertEqual(counted(2, "history entry", "history entries"), "2 history entries")
    }

    /// Nothing rebuilds the menu bar on a pin, so the title and the enabled state have to be
    /// asked for when the menu opens.
    func testTabsMenuFollowsTheShowingTab() throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Menu \(UUID())")
        let others = TabStore.all
        TabStore.all.removeAll()
        let store = TabStore(urls: [URL(string: "about:blank")!], profileID: profile.id, session: [])
        store.palette = nil
        let tab = store.newBlankTab()
        store.current = tab.id
        store.palette = nil
        // Never ordered in: `Windows.main` only asks that there is one.
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        store.window = window
        defer {
            store.window = nil
            let tabs = store.everyTab
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
            TabStore.all.append(contentsOf: others)
            _ = manager.delete(profile.id)
        }
        XCTAssertTrue(Windows.main === store)
        let tabs = try XCTUnwrap(buildMenu().item(withTitle: "Tabs")?.submenu)
        func validate(_ title: String) throws -> (item: NSMenuItem, live: Bool) {
            let item = try XCTUnwrap(tabs.item(withTitle: title), title)
            let act = try XCTUnwrap(item.target as? Act)
            return (item, act.enabled?() ?? true)
        }
        XCTAssertFalse(try validate("Separate All Tabs").live, "No split is open")
        let view = try XCTUnwrap(buildMenu().item(withTitle: "View")?.submenu)
        for command in [Command.reload, .hardReload] {
            let act = try XCTUnwrap(view.item(withTitle: command.title)?.target as? Act, command.title)
            XCTAssertEqual(act.enabled?(), false, "An empty tab has no page for \(command.title)")
        }
        let pin = try validate("Pin Tab")
        XCTAssertTrue(pin.live)
        store.togglePinned(try XCTUnwrap(store.current))
        XCTAssertTrue(try XCTUnwrap(pin.item.target as? Act).enabled?() ?? false)
        XCTAssertEqual(pin.item.title, "Unpin Tab", "The item now unpins, so it must say so")
    }

    func testRemovingAnImportedFilterListForgetsItsNameToo() {
        TestEnvironment.prepare()
        let defaults = UserDefaults.vane
        let saved = (defaults.object(forKey: "blockerImportedLists"), defaults.object(forKey: "blockerImportedNames"))
        defer {
            defaults.set(saved.0, forKey: "blockerImportedLists")
            defaults.set(saved.1, forKey: "blockerImportedNames")
        }
        defaults.set(["a.txt", "b.txt"], forKey: "blockerImportedLists")
        defaults.set(["a.txt": "A", "b.txt": "B"], forKey: "blockerImportedNames")
        Blocker.removeImportedList("a.txt")
        XCTAssertEqual(defaults.stringArray(forKey: "blockerImportedLists"), ["b.txt"])
        XCTAssertEqual(defaults.dictionary(forKey: "blockerImportedNames") as? [String: String], ["b.txt": "B"])
    }
}
