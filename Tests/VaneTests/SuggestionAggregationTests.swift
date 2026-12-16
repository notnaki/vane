import XCTest
import SQLite3
@testable import vane

@MainActor final class SuggestionAggregationTests: XCTestCase {
    private func fixture() throws -> (Store, OpaquePointer) {
        TestEnvironment.prepare()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = Store(path: directory.appendingPathComponent("history.db").path)
        return (store, try StoreSQLiteFixture.writer(store))
    }

    func testToolbarSitesPreferVisitCountAndLatestTitle() async throws {
        let (store, _) = try fixture()
        let frequent = URL(string: "https://often.example")!
        XCTAssertEqual(store.record([
            (frequent, "Old", Date(timeIntervalSince1970: 1)),
            (frequent, "Recent", Date(timeIntervalSince1970: 2)),
            (URL(string: "https://once.example")!, "Once", Date(timeIntervalSince1970: 3))
        ]), 3)
        let sites = await store.frequentSites(limit: 1)
        XCTAssertEqual(sites.map(\.title), ["Recent"])
    }

    func testToolbarSitesRankAllHistoryAndInvalidateOnWrites() async throws {
        let (store, db) = try fixture()
        let sql = """
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 5000)
            INSERT INTO visits(url, title, at)
            SELECT CASE WHEN i <= 2952 THEN 'https://old.example/' ELSE 'https://recent.example/' END,
                   'Page', i FROM n
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let sites = await store.frequentSites(limit: 24)
        XCTAssertEqual(sites.map(\.url), ["https://old.example/", "https://recent.example/"])
        let first = await store.frequentSites(limit: 1)
        XCTAssertEqual(first.map(\.url), ["https://old.example/"])
        XCTAssertTrue(store.forget(url: "https://old.example/"))
        let remaining = await store.frequentSites(limit: 24)
        XCTAssertEqual(remaining.map(\.url), ["https://recent.example/"])
        XCTAssertTrue(store.clearHistory())
        let cleared = await store.frequentSites(limit: 24)
        XCTAssertTrue(cleared.isEmpty)
        let url = try XCTUnwrap(URL(string: "https://new.example/"))
        XCTAssertEqual(store.record([(url, "New", Date())]), 1)
        let added = await store.frequentSites(limit: 24)
        XCTAssertEqual(added.map(\.title), ["New"])
    }

    func testTitleUsesBestScoreThenNewestMatchingTimestampThenVisitIdentity() throws {
        let (store, _) = try fixture()
        let page = URL(string: "https://renamed.example")!
        let other = URL(string: "https://other.example")!
        XCTAssertEqual(store.record([
            (page, "Needle", Date(timeIntervalSince1970: 5)),
            (page, "NEEDLE", Date(timeIntervalSince1970: 5)),
            (page, "Needle resources", Date(timeIntervalSince1970: 20)),
            (page, "Unrelated", Date(timeIntervalSince1970: 30)),
            (other, "Needle", Date(timeIntervalSince1970: 21))
        ]), 5)
        XCTAssertEqual(store.suggest("needle").map(\.url), [page.absoluteString, other.absoluteString])
        XCTAssertEqual(store.suggest("needle").map(\.title), ["NEEDLE", "Needle"])
        XCTAssertEqual(store.record([(page, "Needle", Date(timeIntervalSince1970: 6))]), 1)
        XCTAssertEqual(store.suggest("needle", limit: 1).first?.title, "Needle")
        XCTAssertTrue(store.toggleBookmark(page, title: "Unrelated bookmark name"))
        let saved = try XCTUnwrap(store.suggest("needle", limit: 1).first)
        XCTAssertEqual(saved.title, "Needle")
        XCTAssertTrue(saved.bookmarked)
    }

    func testMatchingVisitCountAndRecencyExcludeRejectedTitles() throws {
        let (store, _) = try fixture()
        let older = URL(string: "https://older.example")!
        let newer = URL(string: "https://newer.example")!
        XCTAssertEqual(store.record([
            (older, "Café", Date(timeIntervalSince1970: 1)),
            (older, "Unrelated", Date(timeIntervalSince1970: 99)),
            (older, "Unrelated", Date(timeIntervalSince1970: 100)),
            (newer, "CAFÉ", Date(timeIntervalSince1970: 2))
        ]), 4)
        XCTAssertEqual(store.suggest("cafe").map(\.url), [newer.absoluteString, older.absoluteString])
        XCTAssertEqual(store.suggest("cafe").map(\.title), ["CAFÉ", "Café"])
    }

    func testWinningScoreOutsideRecentTitleProbeStillWins() throws {
        let (store, _) = try fixture()
        let page = URL(string: "https://renamed.example")!
        XCTAssertEqual(store.record((0..<80).map { index in
            (page, index == 0 ? "Needle" : "Needle resources",
             Date(timeIntervalSince1970: Double(index)))
        }), 80)
        XCTAssertEqual(store.record([(URL(string: "https://recent.example")!, "Needle",
                                      Date(timeIntervalSince1970: 100))]), 1)
        let winner = try XCTUnwrap(store.suggest("needle", limit: 1).first)
        XCTAssertEqual(winner.url, page.absoluteString, "Popularity still counts every matching visit")
        XCTAssertEqual(winner.title, "Needle", "The title probe must fall back to the full matching history")
    }
}
