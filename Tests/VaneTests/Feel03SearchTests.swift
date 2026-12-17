import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class Feel03SearchTests: XCTestCase {
    func testRecentTabsMatchStableFullSortAcrossLargeCountsAndCaps() {
        let tabs = (0..<10_000).map { i in
            (id: UUID(), lastActive: Date(timeIntervalSince1970: Double(i % 37)))
        }
        let current = tabs[777].id
        let sorted = tabs.enumerated().filter { $0.element.id != current }.sorted {
            $0.element.lastActive == $1.element.lastActive ? $0.offset < $1.offset
                : $0.element.lastActive > $1.element.lastActive
        }.map { $0.element.id }
        for cap in [0, 1, 5, 24, Int.max] {
            XCTAssertEqual(TabSwitcher.recent(tabs, current: current, limit: cap),
                           Array(([current] + sorted).prefix(cap)))
        }
    }

    func testAsyncInsertionsKeepSelectedResultPastTheDisplayCap() {
        let local = (0..<24).map { "tab:\($0)" }
        let updated = ["typed", "history", "completion"] + local
        let visible = Feel03PaletteLayout.visible(updated, limit: 24, retaining: "tab:23", id: { $0 })
        let index = Palette.selectedIndex(selectedID: "tab:23", rowIDs: visible, reset: false)
        XCTAssertEqual(visible[index], "tab:23")
        XCTAssertEqual(Feel03PaletteLayout.visible(updated, limit: 24, retaining: nil, id: { $0 }).count, 24)
    }

    func testSelectedCompletionSurvivesHistoryCappingAndDeduplication() throws {
        TestEnvironment.prepare()
        let completion = try XCTUnwrap(SearchSuggestions.merge("swift", local: [],
            remote: ["swift concurrency"]).first)
        for count in [1, 8] {
            let local = (0..<count).map {
                Suggestion(url: "https://saved.example/\($0)",
                           title: count == 1 ? "swift concurrency" : "Saved page \($0)", bookmarked: true)
            }
            // Eight saved pages: earlier completions take the free slots, pushing this one out.
            let merged = SearchSuggestions.merge("swift", local: local,
                remote: (count == 1 ? [] : ["swift a", "swift b", "swift c", "swift d"]) + ["swift concurrency"])
            XCTAssertFalse(merged.contains { $0.id == completion.id })
            let visible = Feel03PaletteLayout.visible(merged, limit: 24,
                retaining: completion.id, fallback: completion, id: \.id)
            let index = Palette.selectedIndex(selectedID: completion.id,
                rowIDs: visible.map(\.id), reset: false)
            XCTAssertEqual(visible[index].url, completion.url,
                           "Return must still open the completion selected before history arrived")
            let refreshed = Feel03PaletteLayout.visible(merged, limit: 24,
                retaining: visible[index].id, fallback: visible[index], id: \.id)
            let refreshedIndex = Palette.selectedIndex(selectedID: completion.id,
                rowIDs: refreshed.map(\.id), reset: false)
            XCTAssertEqual(refreshed[refreshedIndex].url, completion.url,
                           "Later tab-title or favicon refreshes must preserve the same destination")
            XCTAssertFalse(Feel03PaletteLayout.visible(merged, limit: 24,
                retaining: nil, fallback: completion, id: \.id).contains { $0.id == completion.id },
                "A new query must discard the retained completion")
        }
    }

    func testSharedTabRowsRetainTheirIntendedWindow() {
        let tab = UUID()
        let firstWindow = NSObject(), secondWindow = NSObject()
        let first = Feel03TabContent.rowID(tab, owner: firstWindow)
        let second = Feel03TabContent.rowID(tab, owner: secondWindow)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, Feel03TabContent.rowID(tab, owner: firstWindow))
        let rows = ["typed", "local", first, second]
        let kept = Palette.selectedIndex(selectedID: second, rowIDs: rows, reset: false)
        XCTAssertEqual(rows[kept], second)
    }

}
