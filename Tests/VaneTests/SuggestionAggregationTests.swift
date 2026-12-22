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

    func testIncrementalRankingHandlesMovesRetitlesDeletesAndRollback() async throws {
        let (store, db) = try fixture()
        let a = try XCTUnwrap(URL(string: "https://a.example/"))
        let b = try XCTUnwrap(URL(string: "https://b.example/"))
        _ = await store.frequentSites(limit: 2)
        XCTAssertEqual(store.record([(a, "A", Date(timeIntervalSince1970: 1)),
                                     (b, "B", Date(timeIntervalSince1970: 2)),
                                     (a, "Latest", Date(timeIntervalSince1970: 3))]), 3)
        let initial = await store.frequentSites(limit: 2)
        XCTAssertEqual(initial.map(\.title), ["Latest", "B"])
        XCTAssertTrue(store.retitle(a, title: "Renamed"))
        let renamed = await store.frequentSites(limit: 1)
        XCTAssertEqual(renamed.first?.title, "Renamed")
        XCTAssertEqual(sqlite3_exec(db, """
            BEGIN;
            DELETE FROM visits;
            ROLLBACK;
            UPDATE visits SET url='https://b.example/', at=4 WHERE title='Renamed';
            """, nil, nil, nil), SQLITE_OK)
        let moved = await store.frequentSites(limit: 2)
        XCTAssertEqual(moved.map(\.url), [b.absoluteString, a.absoluteString])
        XCTAssertEqual(moved.map(\.title), ["Renamed", "A"])
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM visits WHERE at=4", nil, nil, nil), SQLITE_OK)
        let remaining = await store.frequentSites(limit: 2)
        XCTAssertEqual(remaining.map(\.title), ["B", "A"])
        // Check the materialized rows, not just the fallback query.
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT SUM(hits), MAX(latest) FROM visit_rank",
                                          -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 2)
        XCTAssertEqual(sqlite3_column_int(statement, 1), 2)
    }

    func testDeletionNotifiesOnlyWhenLastMatchingVisitLeaves() throws {
        let connection = StoreConnection(path: ":memory:")
        let a = try XCTUnwrap(URL(string: "https://a.example/"))
        let b = try XCTUnwrap(URL(string: "https://b.example/"))
        XCTAssertEqual(connection.record([(a, "A", Date(timeIntervalSince1970: 1)),
                                          (a, "A", Date(timeIntervalSince1970: 3)),
                                          (b, "B", Date(timeIntervalSince1970: 2))]), 3)
        XCTAssertEqual(connection.urlsLeaving("v.at >= ?1 AND v.at < ?2", [1.0, 3.0]), [b.absoluteString])
        XCTAssertEqual(connection.urlsLeaving("v.at >= ?1", [2.0]), [b.absoluteString])
        XCTAssertTrue(connection.urlsLeaving("v.id = ?1", [Int64(1)]).isEmpty)
    }

    func testBulkChangesRebuildFullRankingOnDemand() async throws {
        let (store, db) = try fixture()
        func indexed() -> Bool {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT 1 FROM sqlite_schema WHERE name='visit_rank' AND type='table'"
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
            return sqlite3_step(statement) == SQLITE_ROW
        }
        let a = try XCTUnwrap(URL(string: "https://first.example/"))
        let b = try XCTUnwrap(URL(string: "https://later.example/"))
        XCTAssertTrue(store.record(a, title: "First"))
        _ = await store.frequentSites(limit: 1)
        XCTAssertTrue(indexed())
        let visits = (0..<10000).map { (b, "Later", Date(timeIntervalSince1970: Double($0))) }
        XCTAssertEqual(store.record(visits), 10000)
        XCTAssertFalse(indexed())
        let ranked = await store.frequentSites(limit: 2)
        XCTAssertEqual(ranked.map(\.url), [b.absoluteString, a.absoluteString])
        XCTAssertTrue(store.deleteVisits(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 10000)))
        XCTAssertFalse(indexed())
        let remaining = await store.frequentSites(limit: 2)
        XCTAssertEqual(remaining.map(\.url), [a.absoluteString])
    }

    func testColdRankingQueuesWritesWithoutLosingHistory() async throws {
        let (store, db) = try fixture()
        let removed = try XCTUnwrap(URL(string: "https://removed.example/"))
        let added = try XCTUnwrap(URL(string: "https://added.example/"))
        XCTAssertEqual(store.record([(removed, "Old", Date(timeIntervalSince1970: 1))]), 1)
        XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        let ranking = Task { await store.frequentSites(limit: 4) }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !store.hasPendingWrites, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertTrue(store.forget(url: removed.absoluteString))
        XCTAssertTrue(store.record(added, title: "Kept"))
        XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)

        let sites = await ranking.value
        XCTAssertEqual(sites.map(\.url), [added.absoluteString])
        XCTAssertEqual(store.history().map(\.url), [added.absoluteString])
        XCTAssertFalse(store.hasPendingWrites)
        // The forget cancelled the cold build rather than waiting for it; the next open builds.
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sqlite_schema WHERE name='visit_rank'",
                                          -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0)
    }

    func testDisablingFrequentlyVisitedDropsDerivedRankingAndKeepsVisits() async throws {
        TestEnvironment.prepare()
        let key = PaletteMode.frequentlyVisitedKey
        let previous = UserDefaults.vane.object(forKey: key)
        let profile = UUID()
        defer {
            UserDefaults.vane.set(previous, forKey: key)
            Store.forget(profile)
        }
        UserDefaults.vane.set(true, forKey: key)
        let store = Store.store(for: profile)
        let db = try StoreSQLiteFixture.writer(store)
        let page = try XCTUnwrap(URL(string: "https://kept.example/"))
        func rankingObjects() -> Int {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_prepare_v2(db,
                "SELECT COUNT(*) FROM sqlite_schema WHERE name GLOB 'visit_rank*'", -1, &statement, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }

        XCTAssertTrue(store.record(page, title: "Kept"))
        _ = await store.frequentSites(limit: 1)
        XCTAssertEqual(rankingObjects(), 5)
        UserDefaults.vane.set(false, forKey: key)
        await Store.discardFrequentSiteRankings()
        XCTAssertEqual(rankingObjects(), 0)
        XCTAssertEqual(store.history().map(\.url), [page.absoluteString])
        _ = await store.frequentSites(limit: 1)
        XCTAssertEqual(rankingObjects(), 0)
        UserDefaults.vane.set(true, forKey: key)
        let sites = await store.frequentSites(limit: 1)
        XCTAssertEqual(sites.map(\.url), [page.absoluteString])
        XCTAssertEqual(rankingObjects(), 5)
    }

    func testDateRangeClearKeepsMaterializedHitsAndLatestExact() async throws {
        let (store, db) = try fixture()
        let a = try XCTUnwrap(URL(string: "https://a.example/"))
        let b = try XCTUnwrap(URL(string: "https://b.example/"))
        let c = try XCTUnwrap(URL(string: "https://c.example/"))
        let at: (Double) -> Date = { Date(timeIntervalSince1970: $0) }
        XCTAssertEqual(store.record([(a, "A kept", at(1)), (a, "A removed", at(4)),
                                     (b, "B removed", at(3)), (c, "C kept", at(5))]), 4)
        _ = await store.frequentSites(limit: 3)
        XCTAssertTrue(store.deleteVisits(from: at(3), to: at(5)))

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let compare = """
            WITH fresh AS (
                SELECT url, COUNT(*) AS hits, MAX(at) AS latest FROM visits
                WHERE url LIKE 'https://%' OR url LIKE 'http://%' GROUP BY url
            )
            SELECT (SELECT COUNT(*) FROM (SELECT * FROM visit_rank EXCEPT SELECT * FROM fresh))
                 + (SELECT COUNT(*) FROM (SELECT * FROM fresh EXCEPT SELECT * FROM visit_rank))
            """
        XCTAssertEqual(sqlite3_prepare_v2(db, compare, -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0)
        let sites = await store.frequentSites(limit: 3)
        XCTAssertEqual(sites.map(\.title), ["C kept", "A kept"])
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
