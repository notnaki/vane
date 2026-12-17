import Combine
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
