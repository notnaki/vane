import SQLite3
import VaneCore
import XCTest
@testable import vane
@testable import VaneBlocker
@testable import VaneSpaceTools
@testable import VaneSync

/// The quick ways through slow operations (timed by `SlowOperationsBenchmark`) must give what
/// the plain ways give.
@MainActor final class FasterPathsTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare() }

    // MARK: History search

    func testHistorySearchMissesNothingScoringFinds() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("search-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        withExtendedLifetime(Store(path: path)) {}
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let pages = [("https://www.github.com/", "GitHub"), ("https://g.example/i", "Grid"), ("https://a.example/", "Café Zoë"),
                     ("https://b.example/caf%C3%A9", "CAFE"), ("https://c.example/50%25_off", "50%_off\nToday"), ("https://d.example/", ""),
                     ("https://e.example/", "Straße \u{7f} \u{212A}elvin"), ("https://f.example/go/to", "Big\tIdea"),
                     ("https://h.example/?q=a\\b", "back\\slash"), ("https://münchen.example/", "The Zebra Quiz")]
        for (i, page) in pages.enumerated() {
            var st: OpaquePointer?
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_prepare_v2(db, "INSERT INTO visits(id,url,title,at) VALUES(?,?,?,?)", -1, &st, nil)
            sqlite3_bind_int64(st, 1, Int64(i)); sqlite3_bind_text(st, 2, page.0, -1, transient)
            sqlite3_bind_text(st, 3, page.1, -1, transient); sqlite3_bind_double(st, 4, Double(i))
            XCTAssertEqual(sqlite3_step(st), SQLITE_DONE); sqlite3_finalize(st)
        }
        for query in ["g", "gi", "GI", "zq", "%_", "_o", "\\", "a\\", "é", "ze", "ß", "kel", "k", "cafe", "café", "the", "tzq", "gthb", "50%", "big idea", "idea big", "github g", "quiz the zebra", "back a\\b", "to go", "xyzzy"] {
            let match = SearchMatch(query)
            let expected = pages.indices.compactMap { i in
                match.page(foldedTitle: SearchMatch.fold(pages[i].1), foldedURL: SearchMatch.fold(pages[i].0),
                           fuzzy: match.query.count >= 3).map { (i, $0) }
            }.sorted { ($0.1, $0.0) > ($1.1, $1.0) }.map { Int64($0.0) }
            XCTAssertEqual(LocalSuggestionReader.readHistory(db, query: query, limit: 50).map(\.id), expected, query)
        }
    }

    func testPlainPagesScoreAsTheUnicodePathDoes() {
        let words = ["", "a", "The Theatre", "www.the.example", "https://", "HTTPS://WWW.the.example/", "http://the.example/a/",
                     "https://e.example/t-h-e", "tothe", "x the", "t\rhe", "caf\u{E9}", String(repeating: "the ", count: 130), "a_t%h/e/"]
        for query in ["", "a", "the", "THE", "www.", "www.the", "https://", "https://www.the", "/", "e/", "example", "h e", "example the", "a_t the", "%", String(repeating: "t", count: 65)] {
            let match = SearchMatch(query)
            for title in words { for url in words { for fuzzy in [true, false] {
                XCTAssertEqual(match.page(title: title, url: url, fuzzy: fuzzy),
                               match.page(foldedTitle: SearchMatch.fold(title), foldedURL: SearchMatch.fold(url), fuzzy: fuzzy),
                               "\(query) in \(title.prefix(40)) at \(url.prefix(40))")
            } } }
        }
    }

    // MARK: Filter lists

    func testSiteExceptionAndBadfilterKeepTheirMeaning() throws {
        let text = "||ads.example^\n||keep.example^$third-party\n||keep.example^$third-party,BadFilter\nnews.example##.a[title='\"trigger\":']\n@@||good.example^"
        let json = Blocker.convert(text).json
        let rules = try JSONDecoder().decode([BlockRule].self, from: Data(json.utf8))
        XCTAssertEqual(rules.count, 3, "badfilter counts in any case, and takes its target out")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        for hosts in [["b.example", "a.example"], []] {
            for base in [json, "[]"] {
                let all = try JSONDecoder().decode([BlockRule].self, from: Data(base.utf8)) + Blocker.siteExceptionRules(hosts)
                XCTAssertEqual(try Blocker.excluding(hosts, from: base), String(decoding: try encoder.encode(all), as: UTF8.self),
                               "a different byte would compile every rule again")
            }
        }
        XCTAssertThrowsError(try Blocker.excluding(["a.example"], from: "{"))
        XCTAssertEqual(try Blocker.ruleChunks(json, ruleLimit: 3), [json])
        XCTAssertEqual(try Blocker.ruleChunks(json, ruleLimit: 2).count, 2)
    }

    // MARK: Bulk moves

    private func fixture(tabs count: Int) -> (store: TabStore, spaces: [Space]) {
        let profile = UUID()
        let spaces = [Space(name: "Here", profileID: profile),
                      Space(name: "There", profileID: profile, tabURLs: [URL(string: "https://t.example/3")!])]
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: profile))
        let store = TabStore(profileID: profile, space: spaces[0], session: [])
        store.tabs = []
        store.syncShapes()
        for i in 0..<count {
            let tab = Tab(profileID: profile)
            tab.park(url: URL(string: "https://t.example/\(i)")!, Parked(title: "Page \(i)"))
            store.tabs.append(tab)
        }
        store.syncShapes()
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            Store.forget(profile)
        }
        return (store, spaces)
    }
    private func saved(_ space: Space) -> Space { ProfileManager.shared.spaces(for: space.profileID).first { $0.id == space.id }! }
    private func paths(_ urls: [URL]?) -> [String] { (urls ?? []).map(\.lastPathComponent) }

    func testPinningARunWritesEveryRowDown() {
        let (store, spaces) = fixture(tabs: 6)
        for tab in store.tabs.prefix(4) { store.toggleSelection(tab.id) }
        store.moveSelection(to: .pinned)
        XCTAssertEqual(paths(saved(spaces[0]).pinnedTabURLs), ["0", "1", "2", "3"])
        let names = ProfileManager.defaultsKey(TidyTitles.pinnedKey, store.profileID)
        XCTAssertEqual(UserDefaults.vane.dictionary(forKey: names)?.count, 4, "a pinned row's name is written down too")
        store.moveSelection(to: .today)
        XCTAssertNil(UserDefaults.vane.dictionary(forKey: names), "and dropped when it is unpinned")
        XCTAssertEqual(paths(saved(spaces[0]).pinnedTabURLs), [], "the last save is not left waiting")
        XCTAssertEqual(store.tabs.map { $0.pinnedURL!.lastPathComponent }, ["0", "1", "2", "3", "4", "5"])
    }

    func testMovingARunToASavedSpaceKeepsOrderAndLeavesWhatCannotGo() async {
        let (store, spaces) = fixture(tabs: 5)
        let blank = Tab(profileID: store.profileID)
        store.tabs.insert(blank, at: 2)
        store.syncShapes()
        await SpaceToolsHooks.moveTabsAsync(store.tabs.map(\.id), spaces[1].id, .today, store)
        XCTAssertEqual(store.tabs.filter { $0.pinnedURL != nil }.count, 0)
        XCTAssertTrue(store.tabs.contains { $0 === blank }, "a tab with no page has nothing to write into a Space")
        XCTAssertEqual(paths(saved(spaces[1]).tabURLs), ["3", "0", "1", "2", "4"], "a page already there stays where it was")
        let parked = Suspension.SpaceState.load(space: spaces[1].id, profileID: store.profileID, in: Store.directory)
        XCTAssertEqual(parked["https://t.example/4"]?.title, "Page 4")
    }

    func testMovingARunToALoadedSpaceHandsThePagesOver() async {
        let (store, spaces) = fixture(tabs: 5)
        store.switchTo(space: spaces[1])
        store.switchTo(space: spaces[0])
        let moving = store.tabs.filter { $0.pinnedURL != nil && $0.kind == .today }
        XCTAssertEqual(moving.count, 5)
        await SpaceToolsHooks.moveTabsAsync(moving.map(\.id), spaces[1].id, .pinned, store)
        XCTAssertFalse(store.tabs.contains { tab in moving.contains { $0 === tab } })
        XCTAssertEqual(store.stashes[spaces[1].id]?.tabs.filter { $0.kind == .pinned }.map(\.id), moving.map(\.id),
                       "the same live tabs, in order")
        XCTAssertEqual(paths(saved(spaces[1]).pinnedTabURLs), ["0", "1", "2", "3", "4"])
        XCTAssertEqual(paths(saved(spaces[1]).tabURLs), ["3"])
    }

    func testMovingTheTabOnScreenWithOthersWakesNoneOfThem() async {
        for loaded in [true, false] {
            let (store, spaces) = fixture(tabs: 5)
            if loaded { store.switchTo(space: spaces[1]); store.switchTo(space: spaces[0]) }
            store.current = store.tabs[0].id
            let moving = Array(store.tabs[0...2]), next = store.tabs[3]
            XCTAssertTrue(moving.dropFirst().allSatisfy { $0.suspended })
            await SpaceToolsHooks.moveTabsAsync(moving.map(\.id), spaces[1].id, .today, store)
            XCTAssertFalse(store.tabs.contains { tab in moving.contains { $0 === tab } })
            XCTAssertEqual(store.current, next.id, "the first row that stays")
            XCTAssertTrue(moving.dropFirst().allSatisfy { $0.suspended }, "a sleeping tab is not loaded on its way out")
        }
    }

    func testMovingTwoPagesAtOneAddressAsksForTheOneThatCloses() {
        let (store, spaces) = fixture(tabs: 2)
        let twin = Tab(profileID: store.profileID)
        twin.park(url: URL(string: "https://t.example/0")!, Parked(title: "Page 0"))
        store.tabs.append(twin)
        store.syncShapes()
        store.switchTo(space: spaces[1]); store.switchTo(space: spaces[0])
        XCTAssertEqual(store.reloading(store.tabs.map(\.id), movedTo: spaces[1].id, as: .today), [twin.id])
        // Also when the first is a pinned tab that has gone elsewhere, and is sent home by the move.
        store.tabs[0].kind = .pinned
        store.tabs[0].replaceHome(with: URL(string: "https://t.example/0")!)
        store.tabs[0].park(url: URL(string: "https://t.example/away")!, Parked(title: "Away"))
        XCTAssertTrue(store.reloading([store.tabs[0].id, twin.id], movedTo: spaces[1].id, as: .today).contains(twin.id))
    }

    // MARK: Sync

    func testSyncedRowsAreFoundByIndexEvenWithADuplicateIdentity() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = Store(path: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            ALTER TABLE visits ADD COLUMN sync_id TEXT;
            INSERT INTO visits(url,title,at,sync_id) VALUES('https://a.example','A',1,'same'),('https://b.example','B',2,'same');
            """, nil, nil, nil), SQLITE_OK)
        let items = try await store.captureICloud([.history], profile: UUID())
        XCTAssertEqual(items.count, 2)
        // A new connection: this one read the tables before the index was made.
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &reader), SQLITE_OK)
        defer { sqlite3_close(reader) }
        var st: OpaquePointer?, plan = ""
        sqlite3_prepare_v2(reader, "EXPLAIN QUERY PLAN SELECT id FROM visits WHERE sync_id = 'same'", -1, &st, nil)
        while sqlite3_step(st) == SQLITE_ROW { plan += String(cString: sqlite3_column_text(st, 3)) }
        sqlite3_finalize(st)
        XCTAssertTrue(plan.contains("visits_sync_id"), plan)
    }
}
