import SQLite3
import VaneCore
import WebKit
import XCTest
@testable import vane
@testable import VaneBlocker
@testable import VaneImport
@testable import VaneMenu
@testable import VaneSpaceTools
@testable import VaneSync

/// Opt-in (VANE_SLOW_OPERATIONS=1): how long the operations people wait on take with a heavy
/// library. It prints and asserts nothing about time, because a shared machine would make any
/// limit flaky. Compare two builds back to back, a test at a time: background saves left by
/// one test slow the next.
///
///     VANE_SLOW_OPERATIONS=1 VANE_DATA_DIR=$(mktemp -d) swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --filter SlowOperationsBenchmark
@MainActor final class SlowOperationsBenchmark: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VANE_SLOW_OPERATIONS"] == "1")
        TestEnvironment.prepare()
        // Xctest's own settings hold what thousands of test runs left there, which makes every
        // settings write slower than a person's Vane is.
        try XCTSkipIf(UserDefaults.vane === UserDefaults.standard, "Give it a VANE_DATA_DIR of its own.")
        _ = NSApplication.shared
    }

    /// The wall is what a person waits. The work, in instructions, is what compares two builds:
    /// unlike either clock it does not grow while something else keeps the machine busy.
    private struct Mark {
        let wall = CACurrentMediaTime(), work = Mark.instructions()
        var elapsed: (wall: Double, work: Double) { ((CACurrentMediaTime() - wall) * 1000, Double(Mark.instructions() - work) / 1e6) }
        private static func instructions() -> UInt64 {
            var info = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return info.ri_instructions
        }
    }
    private func report(_ name: String, _ times: [(wall: Double, work: Double)]) {
        let wall = times.map(\.wall).sorted(), work = times.map(\.work).sorted()
        print(String(format: "BENCH %@: %.1f ms, %.0f million instructions (median of %d)",
                     name, wall[wall.count / 2], work[work.count / 2], times.count))
    }
    private func time(_ name: String, _ runs: Int = 5, before: () -> Void = {}, _ body: () throws -> Void) rethrows {
        var times: [(wall: Double, work: Double)] = []
        for _ in 0..<runs {
            before()
            let start = Mark()
            try body()
            times.append(start.elapsed)
        }
        report(name, times)
    }

    func testHistorySearch() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("bench-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = Store(path: path)
        _ = store
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let words = ["github", "pull", "request", "swift", "weather", "news", "recipe", "travel", "music", "review",
                     "guide", "issue", "docs", "video", "school", "market", "photo", "garden", "season", "update"]
        XCTAssertEqual(sqlite3_exec(db, "BEGIN", nil, nil, nil), SQLITE_OK)
        var insert: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO visits(url,title,at) VALUES(?,?,?)", -1, &insert, nil)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for i in 0..<200_000 {
            let page = (i &* 7919) % 60_000
            let a = words[page % 20], b = words[(page / 20) % 20], c = words[(page / 400) % 20]
            sqlite3_bind_text(insert, 1, "https://www.\(a)\(page % 900).example.com/\(b)/\(c)-\(page)?ref=\(page % 13)", -1, transient)
            let accent = page % 50 == 0 ? "Café " : ""
            sqlite3_bind_text(insert, 2, "\(accent)\(a.capitalized) \(b) for the \(c) number \(page) - Example Site", -1, transient)
            sqlite3_bind_double(insert, 3, 1_700_000_000 + Double(i))
            sqlite3_step(insert); sqlite3_reset(insert)
        }
        sqlite3_finalize(insert)
        XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)
        for query in ["gi", "zq", "the", "github", "zqxjkv", "weather news", "cafe"] {
            time("suggest \(query)") { _ = LocalSuggestionReader.read(db, query: query, limit: 8) }
            time("history \(query)") { _ = LocalSuggestionReader.readHistory(db, query: query, limit: 500) }
        }
    }

    func testCloudHistory() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("bench-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = Store(path: path), profile = UUID()
        _ = try await store.captureICloud([.history], profile: profile)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 50000)
            INSERT INTO visits(url,title,at,sync_id) SELECT 'https://old.example/'||i,'Old '||i,1600000000+i,'old-'||i FROM n
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let items = try (0..<200).map { i in
            ICloudItem(category: .history, id: "new-\(i)", profileID: profile, parentID: nil,
                       fields: try (["url": "https://new.example/\(i)", "title": "New", "at": 1_700_000_000.5 + Double(i),
                                     "kind": "page", "folderID": NSNull()] as [String: Any])
                .mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) })
        }
        let start = Mark()
        for item in items { try await store.applyICloud(item, deleting: false) }
        report("sync 200 visits into 50k", [start.elapsed])
    }

    func testFilterLists() throws {
        var lines = (0..<60_000).map { "||ads\($0).example^$third-party" }
        lines += (0..<20_000).map { "/banner\($0)/*$script,domain=site\($0 % 500).example" }
        lines += (0..<20_000).map { "site\($0 % 700).example##.ad-\($0)" }
        lines += (0..<200).map { "@@||good\($0).example^" } + ["||ads5.example^$third-party,badfilter"]
        let text = lines.joined(separator: "\n")
        let converted = try Blocker.convertBoundedSources([text])
        try time("filters convert 100k", 3) { _ = try Blocker.convertBoundedSources([text]) }
        try time("filters site exception", 3) { _ = try Blocker.excluding(["news.example"], from: converted.json) }
        try time("filters chunk", 3) { _ = try Blocker.ruleChunks(converted.json) }
    }

    func testCookies() {
        let rows = (0..<5_000).map { i in
            ChromiumCookies.Row(host: "site\(i).example", name: "sid", path: "/", value: Data(),
                                expires: 13_500_000_000_000_000 + Int64(i), secure: true, httpOnly: true, sameSite: 1,
                                plaintext: "v\(i)")
        }
        time("cookies 5k", 3) { _ = ChromiumCookies.open(.init(version: 24, rows: rows), key: nil) }
    }

    private func store(tabs count: Int, spaces: Int = 1) -> (TabStore, [Space]) {
        let profile = UUID()
        let all = (0..<spaces).map { n in
            Space(name: "S\(n)", profileID: profile, tabURLs: n == 0 ? [] : (0..<100).map { URL(string: "https://s\(n).example/\($0)")! })
        }
        XCTAssertTrue(ProfileManager.shared.saveSpaces(all, for: profile))
        let store = TabStore(profileID: profile, space: all[0], session: [])
        for i in 0..<count {
            store.newBlankTab(focus: false).park(url: URL(string: "https://t.example/\(i)")!, Parked(title: "Page \(i)"))
        }
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            Store.forget(profile)
        }
        return (store, all)
    }

    func testBulkTabMoves() {
        let (store, _) = store(tabs: 300, spaces: 10)
        let ids = store.tabs.prefix(100).map(\.id)
        func select() { ids.forEach { store.toggleSelection($0) } }
        time("pin 100 of 300 tabs", 3, before: {
            for id in ids where store.tabs.first(where: { $0.id == id })?.kind != .today { store.move(id, to: .today) }
            store.selection.clear(); select()
        }) { store.moveSelection(to: .pinned) }
        XCTAssertEqual(store.tabs.filter { $0.kind == .pinned }.count, 100)
    }

    func testMoveToSpace() async {
        let (store, spaces) = store(tabs: 100, spaces: 10)
        let ids = store.tabs.prefix(50).map(\.id)
        let start = Mark()
        let leave = await store.leaves(store.reloading(ids, movedTo: spaces[1].id, as: .today))
        XCTAssertTrue(leave)
        await SpaceToolsHooks.moveTabsAsync(ids, spaces[1].id, .today, store)
        report("move 50 tabs to a Space", [start.elapsed])
        XCTAssertEqual(store.tabs.count, 50)
    }

    func testLockedTitles() {
        let (store, _) = store(tabs: 1_000)
        let folder = Folder(name: "Locked", requiresAuthentication: true)
        var shape = store.todayShape
        shape.entries.insert(.init(row: .folder(folder), parent: nil), at: 0)
        shape.entries[1].parent = folder.id
        store.todayShape = shape
        XCTAssertTrue(store.hasLockedRows)
        time("titles of 1000 tabs, one locked", 3) { _ = store.tabs.map(TidyTitles.title(for:)) }
    }

    func testMoveToLoadedSpace() async {
        let (store, spaces) = store(tabs: 100, spaces: 10)
        store.switchTo(space: spaces[1])
        store.switchTo(space: spaces[0])
        XCTAssertNotNil(store.stashes[spaces[1].id])
        let ids = store.tabs.filter { $0.kind == .today }.prefix(50).map(\.id), before = store.tabs.count
        let start = Mark()
        let leave = await store.leaves(store.reloading(ids, movedTo: spaces[1].id, as: .today))
        XCTAssertTrue(leave)
        await SpaceToolsHooks.moveTabsAsync(ids, spaces[1].id, .today, store)
        report("move 50 tabs to a loaded Space", [start.elapsed])
        XCTAssertEqual(store.tabs.count, before - 50)
        XCTAssertEqual(store.stashes[spaces[1].id]?.tabs.count, 150)
    }

    func testOrganizeTabsArchive() async {
        let (store, _) = store(tabs: 600)
        let archive = Archive.shared(for: store.profileID)
        archive.add((0..<2_000).map { Archive.Entry(url: "https://old.example/\($0)", title: "Old \($0)", at: .now, space: nil, littleArc: nil) })
        let model = TabOrganization(store: store)
        model.selection = Set(model.rows.prefix(300).map(\.id))
        let start = Mark()
        let done = await model.archiveSelectedAsync()
        report("Organize Tabs archives 300", [start.elapsed])
        XCTAssertTrue(done)
        XCTAssertEqual(store.tabs.count, 300)
        archive.clear()
    }
}
