import Combine
import SwiftUI
import XCTest
@testable import vane

@MainActor final class SearchTypingTests: XCTestCase {
    private func window(isPrivate: Bool = false) -> TabStore {
        TestEnvironment.prepare()
        // An unregistered profile has no user tabs, preferences, or history to touch.
        let store = TabStore(isPrivate: isPrivate, profileID: UUID(), session: [])
        SearchSuggestions.enabled = false
        addTeardownBlock { @MainActor in
            store.clearSuggestions()
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        return store
    }

    private func waitForResults(_ store: TabStore) async throws {
        let deadline = Date.now.addingTimeInterval(5)
        while store.suggestions.isEmpty && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.suggestions.isEmpty, "The latest query must eventually produce results")
    }

    func testLateSuggestionsKeepTheKeyboardDestinationSelected() {
        XCTAssertEqual(Palette.selectedIndex(selectedID: "tab:weak",
            rowIDs: ["typed", "url:history", "tab:weak"], reset: false), 2)
        XCTAssertEqual(Palette.selectedIndex(selectedID: "cmd:reload",
            rowIDs: ["typed", "cmd:reload"], reset: false), 1)
        XCTAssertEqual(Palette.selectedIndex(selectedID: "url:deleted",
            rowIDs: ["typed", "tab:weak"], reset: false), 0)
        XCTAssertEqual(Palette.selectedIndex(selectedID: "url:deleted",
            rowIDs: ["typed", "tab:weak"], reset: false, forgottenAt: 2), 1,
            "A forgotten row's slot passes to the next row, clamped to the list")
        XCTAssertEqual(Palette.selectedIndex(selectedID: "tab:weak",
            rowIDs: ["typed", "url:history", "tab:weak"], reset: true), 0)
    }

    /// Return handled in the same turn as the text before it, as when Vane was busy while
    /// both were typed. The window is never ordered in.
    func testReturnActsOnTheTextTypedJustBeforeIt() async throws {
        let store = window()
        _ = NSApplication.shared
        store.palette = .newTab
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                             backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: BrowserPaletteOverlay()
            .environmentObject(store).environmentObject(ProfileManager.shared))
        panel.contentView = content
        defer {
            panel.contentView = nil
            for tab in store.everyTab { tab.tearDown() }
        }
        content.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { fields($0) }
        }
        func bar() -> NSTextField? { fields(content).first { $0.delegate is CommandField.Coordinator } }
        for _ in 0..<250 where bar() == nil { try await Task.sleep(for: .milliseconds(20)) }
        let field = try XCTUnwrap(bar())
        let coordinator = try XCTUnwrap(field.delegate as? CommandField.Coordinator)
        try await Task.sleep(for: .milliseconds(100))
        field.stringValue = "http://127.0.0.1:2/typed"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertTrue(coordinator.parent.onKey(.enter))
        for _ in 0..<250 where store.active?.currentURL == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.active?.currentURL?.absoluteString, "http://127.0.0.1:2/typed")
        XCTAssertEqual(store.tabs.count, 1)
    }

    func testNewQueryClearsOldRowsAndSeesHistoryChanges() async throws {
        let store = window()
        let url = URL(string: "https://common.example")!
        store.history.record(url, title: "Common page")
        store.suggest("common")
        try await waitForResults(store)
        XCTAssertEqual(store.suggestions.map(\.title), ["Common page"])
        store.history.forget(url: url.absoluteString)
        store.history.toggleBookmark(URL(string: "https://latest.example")!, title: "Latest bookmark")
        store.suggest("latest")
        XCTAssertTrue(store.suggestions.isEmpty, "Rows from the previous query must disappear immediately")
        try await waitForResults(store)
        XCTAssertEqual(store.suggestions.map(\.title), ["Latest bookmark"])
        XCTAssertTrue(store.suggestions[0].bookmarked)
        store.suggest("common")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(store.suggestions.isEmpty, "The reader must see committed history deletions")
    }

    func testPrivateSearchDoesNotReadSavedHistory() async throws {
        let store = window(isPrivate: true)
        store.history.record(URL(string: "https://common.example")!, title: "Common page")
        store.suggest("common")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(store.suggestions.isEmpty)
    }

    func testSiteSearchOnlySuggestsHistoryFromItsSiteAndCancelsOnExit() async throws {
        let store = window()
        store.history.record(URL(string: "https://www.youtube.com/watch?v=1")!, title: "Cats video")
        store.history.record(URL(string: "https://other.example/cats")!, title: "Cats elsewhere")
        store.suggest("cats", scopedTo: Bangs.lookup("yt"))
        try await waitForResults(store)
        XCTAssertEqual(store.suggestions.map(\.title), ["Cats video"])
        store.suggest("cats", scopedTo: Bangs.lookup("yt"))
        store.suggest("cats")
        try await waitForResults(store)
        XCTAssertEqual(Set(store.suggestions.map(\.title)), ["Cats video", "Cats elsewhere"])
    }

    func testSiteSearchFindsMatchingHistoryBelowTheGlobalLimit() async throws {
        let store = window()
        store.history.record([(URL(string: "https://www.youtube.com/watch?v=1")!, "Cats video",
                               Date(timeIntervalSince1970: 1))])
        for i in 0..<12 {
            store.history.record(URL(string: "https://other.example/cats/\(i)")!, title: "Cats elsewhere")
        }
        store.suggest("cats", scopedTo: Bangs.lookup("yt"))
        try await waitForResults(store)
        XCTAssertEqual(store.suggestions.map(\.title), ["Cats video"])
    }
}
