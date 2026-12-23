import SQLite3
import XCTest
@testable import vane
@testable import VaneBlocker
@testable import VaneExtensions
@testable import VaneImport
@testable import VaneReader
@testable import VaneSync
@testable import VaneCore

/// Regression checks for the December 2026 bug hunt: sync, imports and backups. Windowless.
@MainActor final class ICloudBugHuntTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("icloud-hunt-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func scratchDefaults() throws -> UserDefaults {
        let suite = "icloud-hunt-\(UUID())"
        addTeardownBlock { UserDefaults.dropScratchSuite(suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }
    private func setting(_ value: String, extra: [String: String] = [:]) -> ICloudItem {
        ICloudItem(category: .search, id: "searchEngine", profileID: nil, parentID: nil,
                   fields: extra.merging(["value": value]) { $1 }.mapValues { Data($0.utf8) })
    }

    // MARK: Journal

    func testASyncWithNothingNewLeavesTheJournalFileAlone() async throws {
        let directory = try root(), journal = try ICloudJournal(directory: directory, deviceID: "a")
        try await journal.capture([setting("google")], enabled: [.search])
        try await journal.markApplied([setting("google")], enabled: [.search])
        func file() throws -> NSNumber? {
            try FileManager.default.attributesOfItem(atPath: ICloudJournal.file(in: directory).path)[.systemFileNumber] as? NSNumber
        }
        let before = try file()
        try await journal.capture([setting("google")], enabled: [.search])
        try await journal.setEngineState(Data("token".utf8))
        try await journal.markApplied([setting("google")], enabled: [.search])
        XCTAssertEqual(try file(), before, "only the change token was new, and it has its own file")
        let reopened = try await ICloudJournal(directory: directory, deviceID: "a").engineState
        XCTAssertEqual(reopened, Data("token".utf8))
    }

    /// A new Mac's defaults must not replace what years of use put in iCloud.
    func testAMacNewToTheAccountTakesWhatIsThere() async throws {
        let used = try ICloudJournal(directory: root(), deviceID: "used"), new = try ICloudJournal(directory: root(), deviceID: "new")
        try await used.capture([setting("kagi")], enabled: [.search])
        try await new.capture([setting("google"), ICloudItem(category: .search, id: "homepage", fields: ["value": Data("x".utf8)])], enabled: [.search])
        let joined = await new.joined
        XCTAssertFalse(joined)
        try await new.merge(await used.outgoing(enabled: [.search]), joining: await new.joining([.search]))
        let items = await new.items(enabled: [.search])
        XCTAssertEqual(items.first { $0.id == "searchEngine" }, setting("kagi"))
        XCTAssertEqual(items.count, 2, "what only this Mac has stays")
        let pending = await new.pending(enabled: [.search])
        XCTAssertEqual(pending.map(\.id), ["homepage"])
        try await new.markApplied(items, enabled: [.search])
        let after = await new.joined
        XCTAssertTrue(after)
    }

    /// Quit before the first sync was over (a tab closed, a token saved), or a category first
    /// turned on later: this Mac is still new to it.
    func testAMacStaysNewUntilASyncWasApplied() async throws {
        let directory = try root(), journal = try ICloudJournal(directory: directory, deviceID: "new")
        try await journal.capture([setting("google")], enabled: [.search])
        try await journal.setEngineState(Data("token".utf8))
        try await journal.capture([], enabled: [.search])
        let reopened = try ICloudJournal(directory: directory, deviceID: "new")
        let early = await reopened.joined
        XCTAssertFalse(early)
        try await reopened.markApplied([], enabled: [.search])
        let later = await reopened.joining([.search, .keyboardShortcuts, .passwords]), joined = await reopened.joined
        XCTAssertTrue(joined)
        XCTAssertEqual(later, [.keyboardShortcuts])
        // A journal of an earlier version says only which categories finished a sync.
        try await reopened.setEpochs([.search: "a"])
        let file = ICloudJournal.file(in: directory)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        old["joinedCategories"] = nil
        try JSONSerialization.data(withJSONObject: old).write(to: file)
        let migrated = try await ICloudJournal(directory: directory, deviceID: "new").joining([.search, .profiles])
        XCTAssertEqual(migrated, [.profiles])
    }

    /// iCloud was turned on first on the new Mac, so all it holds is what every Mac starts with.
    func testAUsedMacKeepsItsShortcutsOverAnEmptyTable() async throws {
        func shortcuts(_ bindings: [String: Any]) throws -> ICloudItem {
            let table = try JSONSerialization.data(withJSONObject: ["bindings": bindings, "priorities": [:], "migrated": 3])
            return ICloudItem(category: .keyboardShortcuts, id: "keybindings.v1",
                fields: ["value": try PropertyListSerialization.data(fromPropertyList: table, format: .binary, options: 0)])
        }
        func profile(_ name: String, _ color: String) throws -> ICloudItem {
            let id = ProfileManager.defaultID
            return ICloudItem(category: .profiles, id: id.uuidString, profileID: id,
                              fields: try ICloudItem.encodedFields(Profile(id: id, name: name, colorHex: color)))
        }
        let categories: Set<ICloudCategory> = [.keyboardShortcuts, .profiles]
        for (usedID, newID) in [("a", "b"), ("b", "a")] {
            let used = try ICloudJournal(directory: root(), deviceID: usedID), new = try ICloudJournal(directory: root(), deviceID: newID)
            for _ in 0..<5 { try await new.capture([shortcuts([:]), profile("Personal", ProfileManager.palette[0])], enabled: categories); try await new.checkpoint() }
            let mine = [try shortcuts(["newTab": ["key": "t"]]), try profile("Nuh", ProfileManager.palette[2])]
            try await used.capture(mine, enabled: categories)
            try await used.merge(await new.outgoing(enabled: categories), joining: categories)
            let kept = await used.items(enabled: categories), back = await used.pending(enabled: categories)
            XCTAssertEqual(Set(kept.map(\.key)), Set(mine.map(\.key)))
            XCTAssertTrue(mine.allSatisfy(kept.contains), "the used Mac's are kept")
            try await new.merge(back)
            let there = await new.items(enabled: categories)
            XCTAssertTrue(mine.allSatisfy(there.contains), "and the new Mac gets them")
        }
    }

    /// Spaces this Mac could not read are lost here, not deleted; nothing else is sent again.
    func testLostSpacesComeBackAndNothingElseIsSent() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a"), profile = UUID(), space = UUID()
        let items = [ICloudItem(category: .spaces, id: space.uuidString, profileID: profile, fields: ["name": Data("1".utf8)]),
                     ICloudItem(category: .bookmarks, id: "b", profileID: profile, fields: ["title": Data("1".utf8)])]
        let categories: Set<ICloudCategory> = [.spaces, .bookmarks]
        try await journal.observeAncestorInventory([ICloudDeletionFence(kind: .space, profileID: profile, id: space.uuidString)])
        try await journal.capture(items, enabled: categories)
        try await journal.markApplied(items, enabled: categories)
        try await journal.acknowledge(await journal.pending(enabled: categories))
        try await journal.noteLostSpaces(of: [profile])
        try await journal.observeAncestorInventory([])
        try await journal.capture([items[1]], enabled: categories)
        let left = await journal.items(enabled: categories), pending = await journal.pending(enabled: categories)
        XCTAssertEqual(left.count, 2)
        XCTAssertTrue(pending.isEmpty)
    }

    func testAProfileDeletedElsewhereBeforeThisMacJoinedStaysHere() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "new"), profile = UUID()
        let fence = ICloudDeletionFence(kind: .profile, profileID: profile, id: profile.uuidString)
        let item = ICloudItem(category: .bookmarks, id: "b", profileID: profile, fields: ["title": Data("mine".utf8)])
        try await journal.observeAncestorInventory([fence])
        try await journal.capture([item], enabled: [.bookmarks])
        try await journal.mergeFences([fence], joining: true)
        let kept = await journal.kept, deleted = await journal.deleted(enabled: [.bookmarks]), pending = await journal.pending(enabled: [.bookmarks])
        XCTAssertEqual(kept, [profile])
        XCTAssertTrue(deleted.isEmpty, "an apply would erase them")
        XCTAssertTrue(pending.isEmpty)
        try await journal.capture([item], enabled: [.bookmarks])
        let later = await journal.pending(enabled: [.bookmarks])
        XCTAssertTrue(later.isEmpty, "and they never sync")
    }

    /// An older Vane does not know every field a newer one writes.
    func testAFieldThisVersionDoesNotKnowIsNotCleared() async throws {
        let newer = try ICloudJournal(directory: root(), deviceID: "newer"), older = try ICloudJournal(directory: root(), deviceID: "older")
        try await newer.capture([setting("kagi", extra: ["future": "1"])], enabled: [.search])
        try await older.merge(await newer.outgoing(enabled: [.search]))
        try await older.markApplied([setting("kagi")], enabled: [.search])
        let items = await older.items(enabled: [.search]), pending = await older.pending(enabled: [.search])
        XCTAssertEqual(items, [setting("kagi", extra: ["future": "1"])])
        XCTAssertTrue(pending.isEmpty)
    }

    func testACategoryForgottenHereIsFetchedAgain() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a")
        try await journal.capture([setting("google")], enabled: [.search])
        try await journal.setEngineState(Data("past it all".utf8))
        try await journal.reset([.search])
        let state = await journal.engineState
        XCTAssertNil(state, "the token is past those records, so they would never come back")
    }

    // MARK: Library

    private func library() throws -> (UserDefaults, ProfileManager, ICloudLibraryAdapter) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let directory = try root(), defaults = try scratchDefaults()
        let manager = ProfileManager(directory: directory, sandboxed: true)
        return (defaults, manager, ICloudLibraryAdapter(directory: directory, defaults: defaults, deviceID: "a", profiles: manager))
    }

    func testAPageKeptTwiceInFavouritesSyncsOnceAndStaysTwice() async throws {
        let (defaults, manager, adapter) = try library()
        let key = TabStore.defaultsKey(.favourite, manager.profiles[0].id)
        let urls = ["https://a.example/", "https://b.example/", "https://a.example/"]
        defaults.set(urls, forKey: key)
        let items = try await adapter.capture([.favourites])
        XCTAssertEqual(Set(items.map(\.key)).count, items.count, "the journal refuses a duplicate, and with it the whole sync")
        XCTAssertEqual(items.count, 2)
        try await adapter.apply(items, deleted: [], enabled: [.favourites])
        XCTAssertEqual(defaults.stringArray(forKey: key), urls)
    }

    func testAnEaselAmongPinsDoesNotMoveThem() async throws {
        let (_, manager, adapter) = try library()
        let pid = manager.profiles[0].id
        var space = manager.createSpace(name: "Pins", in: pid)
        let pages = ["vane://easel/\(UUID())", "https://a.example/", "https://b.example/"].map {
            SpaceLayout.Page(id: UUID(), url: URL(string: $0)!, kind: .pinned, title: $0, home: URL(string: $0)!)
        }
        let folder = Folder(name: "Last")
        space.pinnedTabURLs = pages.map(\.savedURL)
        space.layout = SpaceLayout(tabs: pages, pins: Pins(entries: pages.map { .init(row: .tab($0.id.uuidString), parent: nil) } + [.init(row: .folder(folder))]),
                                   today: Pins(), splits: [])
        XCTAssertTrue(manager.updateSpace(space))
        let enabled: Set<ICloudCategory> = [.profiles, .spaces, .pinnedTabs, .sidebarFolders]
        let before = manager.spaces(for: pid).first { $0.id == space.id }?.layout?.pins.entries.map(\.id)
        for _ in 0..<2 {
            let items = try await adapter.capture(enabled)
            XCTAssertEqual(items.filter { $0.category == .pinnedTabs }.compactMap { $0.fields["position"] }, [Data("0".utf8), Data("1".utf8)])
            try await adapter.apply(items, deleted: [], enabled: enabled)
        }
        XCTAssertEqual(manager.spaces(for: pid).first { $0.id == space.id }?.layout?.pins.entries.map(\.id), before)
    }

    func testBrokenFolderNestingIsHealed() {
        let a = Folder(name: "A"), b = Folder(name: "B")
        // Each inside the other, as two Macs' moves can leave them, and a row in a folder that is gone.
        var pins = Pins(entries: [.init(row: .folder(a), parent: b.id), .init(row: .folder(b), parent: a.id), .init(row: .tab("t"), parent: UUID())])
        pins.nest()
        XCTAssertEqual(pins.entries.count, 3)
        XCTAssertTrue(pins.isNested)
    }

    // MARK: Saved content

    /// `JSONEncoder`'s own key order differs from launch to launch.
    func testAnEaselInOtherBytesIsNotAnEdit() async throws {
        let directory = try root(), defaults = try scratchDefaults()
        let easels = EaselStore(profileID: ProfileManager.defaultID, directory: directory, background: true)
        let queue = try ReadingQueueStore(profileID: ProfileManager.defaultID, directory: directory)
        let adapter = ICloudContentAdapter(directory: directory, defaults: defaults, profileIDs: { [ProfileManager.defaultID] },
            easelStore: { _ in easels }, readingStore: { _ in queue }, boosts: SiteBoostStore(defaults: defaults),
            subscriptions: FilterSubscriptions(directory: directory.appendingPathComponent("FilterSubscriptions"), fetch: { _ in .init(status: 500) }, validate: { _ in }))
        let board = try await easels.createAsync(title: "Sketch")
        _ = try await easels.mutateAsync(board.id) { $0.items = [.init(kind: .note, text: "Note"), .init(kind: .link, source: "https://example.com/")] }
        let captured = try await adapter.capture([.easels])
        let own = try XCTUnwrap(captured.first)
        let digest = try JSONDecoder().decode(String.self, from: XCTUnwrap(own.fields["itemsDigest"]))
        let bytes = try XCTUnwrap(own.fields["asset." + digest]), object = try JSONSerialization.jsonObject(with: bytes)
        let other = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
        var shared = own
        shared.fields["asset." + digest] = nil
        shared.fields["asset." + ReadingArticleCodec.digest(other)] = other
        shared.fields["itemsDigest"] = try JSONEncoder().encode(ReadingArticleCodec.digest(other))
        let settled = try await ICloudPreferencesAdapter.$extensionBaseline.withValue([shared.key: shared]) { try await adapter.capture([.easels]) }
        XCTAssertEqual(settled, [shared])
        _ = try await easels.mutateAsync(board.id) { $0.items.removeLast() }
        let edited = try await ICloudPreferencesAdapter.$extensionBaseline.withValue([shared.key: shared]) { try await adapter.capture([.easels]) }
        XCTAssertNotEqual(edited, [shared])
    }

    /// Mac A answers a feature with its own ChatGPT account, which never syncs.
    func testALocalAccountsRouteDoesNotTurnTheSharedOneOff() throws {
        let api = AIConnection(provider: .groq), chat = AIConnection(provider: .chatGPT)
        var shared = AIConnections(); shared.connections = [api]; shared.route(.tabTitles, to: api.id)
        var local = AIConnections(); local.connections = [api, chat]; local.route(.tabTitles, to: chat.id)
        XCTAssertEqual(try ICloudAIConnections.portable(local, shared: shared), shared)
        local.route(.tabTitles, to: nil)
        XCTAssertNil(try ICloudAIConnections.portable(local, shared: shared).connection(for: .tabTitles), "turned off here is a choice")
    }

    // MARK: Imports

    /// Chrome and Firefox keep their databases locked for as long as they run.
    func testHistoryIsReadWhileItsBrowserHoldsTheDatabase() throws {
        for mode in ["DELETE", "WAL"] {
            let folder = try root(), file = folder.appendingPathComponent("History")
            var browser: OpaquePointer?
            XCTAssertEqual(sqlite3_open(file.path, &browser), SQLITE_OK)
            defer { sqlite3_close(browser) }
            XCTAssertEqual(sqlite3_exec(browser, """
                PRAGMA journal_mode=\(mode); PRAGMA locking_mode=EXCLUSIVE;
                CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT, title TEXT, last_visit_time INTEGER);
                CREATE TABLE visits(id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
                INSERT INTO urls VALUES(1, 'https://example.com/', 'Example', 13400000000000000);
                INSERT INTO visits VALUES(1, 1, 13400000000000000);
                """, nil, nil, nil), SQLITE_OK)
            XCTAssertThrowsError(try BrowserImport.snapshot(file) { _ in }, "a database of passwords is never copied") {
                XCTAssertEqual(($0 as? BrowserImport.Failure)?.kind, .busy)
            }
            let source = try BrowserImport.readSource(from: .init(browser: "Chrome", profile: "Default", path: folder, hasHistory: true, hasBookmarks: false))
            XCTAssertEqual(source.visits.map(\.title), ["Example"], mode)
        }
    }

    func testBookmarksComeAcrossWhenHistoryCannotBeRead() throws {
        let folder = try root()
        try Data("not a database, whatever its name says".utf8).write(to: folder.appendingPathComponent("History"))
        try Data(#"{"roots":{"bookmark_bar":{"type":"folder","name":"Bar","children":[{"type":"url","name":"Example","url":"https://example.test/"}]}}}"#.utf8)
            .write(to: folder.appendingPathComponent("Bookmarks"))
        let source = try BrowserImport.readSource(from: .init(browser: "Chrome", profile: "Default", path: folder, hasHistory: true, hasBookmarks: true))
        XCTAssertEqual(source.bookmarks.map(\.title), ["Example"])
        XCTAssertNotNil(source.issue)
    }
}
