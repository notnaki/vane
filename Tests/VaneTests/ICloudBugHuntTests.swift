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

    /// Quit between the two files: the old token is past the records just dropped, and used
    /// again it would leave them out for good.
    func testATokenFromBeforeRecordsWereDroppedIsNotUsed() async throws {
        let directory = try root(), journal = try ICloudJournal(directory: directory, deviceID: "a")
        try await journal.capture([setting("google")], enabled: [.search])
        try await journal.setEngineState(Data("token".utf8))
        let file = directory.appendingPathComponent("icloud-journal-token.json"), token = try Data(contentsOf: file)
        try await journal.reset([.search])
        try token.write(to: file)
        let reopened = try await ICloudJournal(directory: directory, deviceID: "a").engineState
        XCTAssertNil(reopened)
    }

    /// Years of history do not fit one exchange. Each takes a part, however large its first record.
    func testALongFirstSyncIsSentInParts() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a")
        let items: [ICloudItem] = ["a", "b", "c"].map { ICloudItem(category: .search, id: $0, fields: ["value": Data(count: 1000)]) }
        try await journal.capture(items, enabled: [.search])
        var sent: [String] = []
        for _ in items {
            let part = await journal.outgoing(enabled: [.search], bytes: 1)
            sent += part.map { $0.id }
            try await journal.acknowledge(part)
        }
        XCTAssertEqual(sent, ["a", "b", "c"])
        let left = await journal.pending(enabled: [.search])
        XCTAssertTrue(left.isEmpty)
    }

    /// A disk copied to a second Mac, both in use. The tabs filed under the shared identity stay
    /// with the Mac that keeps it: not having them here is not closing them.
    func testACopiedMacTakesItsOwnIdentityAndLeavesTheOthersTabsOpen() async throws {
        let here = try ICloudJournal(directory: root(), deviceID: "copied"), there = try ICloudJournal(directory: root(), deviceID: "copied")
        let tabs = ICloudItem(category: .openTabs, id: "copied", fields: ["tabs": Data("x".utf8)]), both: Set<ICloudCategory> = [.openTabs, .search]
        try await here.capture([tabs, setting("google")], enabled: both)
        try await here.acknowledge(await here.pending(enabled: both))
        for name in ["a", "b", "c"] { try await there.capture([setting(name)], enabled: [.search]) }
        try await here.merge(await there.pending(enabled: [.search]))
        let once = await here.sharesDevice
        XCTAssertFalse(once, "once can be this Mac's own past, from before its disk was restored")
        try await there.capture([setting("d")], enabled: [.search])
        try await here.merge(await there.pending(enabled: [.search]))
        let twice = await here.sharesDevice
        XCTAssertTrue(twice)
        try await here.adopt(device: "own")
        try await here.capture([setting("d")], enabled: both)
        let deleted = await here.deleted(enabled: [.openTabs]), device = await here.deviceID
        XCTAssertEqual(deleted, [])
        XCTAssertEqual(device, "own")
    }

    /// 0.3.1 dropped History from the journal when it was turned off, but kept the token past it.
    func testHistoryTurnedOffBeforeTheUpdateIsFetchedAgain() async throws {
        for (epochs, token) in [([.search: "s", .history: "h"], nil), ([.search: "s"], Data("token".utf8))] as [([ICloudCategory: String], Data?)] {
            let directory = try root(), file = ICloudJournal.file(in: directory)
            let journal = try ICloudJournal(directory: directory, deviceID: "a")
            try await journal.capture([setting("google")], enabled: [.search])
            try await journal.setEpochs(epochs)
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            old["joinedCategories"] = nil
            old["engineState"] = Data("token".utf8).base64EncodedString()
            try JSONSerialization.data(withJSONObject: old).write(to: file)
            let updated = try ICloudJournal(directory: directory, deviceID: "a")
            let kept = await updated.engineState, pending = await updated.pending(enabled: [.search])
            XCTAssertEqual(kept, token)
            XCTAssertEqual(pending.map(\.id), ["searchEngine"], "nothing waiting to be sent is lost")
            let joining = await updated.joining([.search, .history])
            XCTAssertEqual(joining, [.history], "on again, it takes in what is there before it sends")
        }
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
        try await journal.noteLost([profile: ICloudJournal.inSpaces])
        try await journal.observeAncestorInventory([])
        try await journal.capture([items[1]], enabled: categories)
        let left = await journal.items(enabled: categories), pending = await journal.pending(enabled: categories)
        XCTAssertEqual(left.count, 2)
        XCTAssertTrue(pending.isEmpty)
    }

    /// A file gone at launch is lost, not emptied: the first sync must not repeat it everywhere.
    func testFilesMissingAtLaunchAreLostNotDeleted() throws {
        let directory = try root(), profile = ProfileManager.defaultID
        ICloudController.markMissingFiles(of: [profile], in: directory)
        XCTAssertTrue(try ICloudJournal.lost(in: directory).isEmpty, "iCloud was never on")
        try Data("{}".utf8).write(to: ICloudJournal.file(in: directory))
        try Data("[]".utf8).write(to: ProfileManager.spacesURL(for: profile, in: directory))
        try Data("{}".utf8).write(to: EaselStore.file(profileID: profile, directory: directory))
        try Data().write(to: ProfileManager.dbURL(for: profile, in: directory))
        ICloudController.markMissingFiles(of: [profile], in: directory)
        let expected: Set<ICloudCategory> = [.bookmarks, .history, .readingQueue, .offlineArticles, .spaceTemplates, .extensions, .extensionSyncData]
        XCTAssertEqual(try ICloudJournal.lost(in: directory), [profile: expected])
        try ICloudJournal.markLost([profile: ICloudJournal.inSpaces], in: directory)
        XCTAssertEqual(try ICloudJournal.lost(in: directory), [profile: expected.union(ICloudJournal.inSpaces)])
        // As the nightlies before this wrote it: Spaces alone.
        try Data((profile.uuidString + "\n").utf8).write(to: ICloudJournal.lostMarker(in: directory))
        XCTAssertEqual(try ICloudJournal.lost(in: directory), [profile: ICloudJournal.inSpaces])
    }

    /// A profile an older profile list leaves out is lost here, not deleted.
    func testAProfileMissingFromTheListIsNotDeletedElsewhere() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a"), lost = UUID(), other = UUID()
        func fence(_ id: UUID) -> ICloudDeletionFence { ICloudDeletionFence(kind: .profile, profileID: id, id: id.uuidString) }
        func bookmark(_ id: UUID) -> ICloudItem { ICloudItem(category: .bookmarks, id: "b", profileID: id, fields: ["title": Data("1".utf8)]) }
        try await journal.observeAncestorInventory([fence(lost), fence(other)])
        try await journal.capture([bookmark(lost), bookmark(other)], enabled: [.bookmarks])
        try await journal.acknowledge(await journal.pending(enabled: [.bookmarks]))
        try await journal.noteLost([lost: Set(ICloudCategory.allCases)])
        try await journal.observeAncestorInventory([fence(other)])
        try await journal.capture([], enabled: [.bookmarks])
        let fences = await journal.deletionFences(), left = await journal.items(enabled: [.bookmarks])
        XCTAssertTrue(fences.isEmpty)
        XCTAssertEqual(left.compactMap(\.profileID), [lost], "a deletion in another profile still goes out")
    }

    /// Nor is one with no file left here, when the list itself was made again.
    func testNoProfileIsDeletedElsewhereByAListMadeAgain() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a"), lost = UUID(), first = ProfileManager.defaultID
        func fence(_ id: UUID) -> ICloudDeletionFence { ICloudDeletionFence(kind: .profile, profileID: id, id: id.uuidString) }
        let item = ICloudItem(category: .bookmarks, id: "b", profileID: lost, fields: ["title": Data("1".utf8)])
        try await journal.observeAncestorInventory([fence(lost), fence(first)])
        try await journal.capture([item], enabled: [.bookmarks])
        try await journal.acknowledge(await journal.pending(enabled: [.bookmarks]))
        try await journal.noteLost(besides: [first])
        try await journal.observeAncestorInventory([fence(first)])
        try await journal.capture([], enabled: [.bookmarks])
        let fences = await journal.deletionFences(), left = await journal.items(enabled: [.bookmarks])
        XCTAssertTrue(fences.isEmpty)
        XCTAssertEqual(left, [item])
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

    /// A Boost has the same identity on every Mac. One deleted elsewhere is not the one made here.
    func testWhatWasDeletedElsewhereBeforeThisMacJoinedStaysIfItIsItsOwn() async throws {
        let used = try ICloudJournal(directory: root(), deviceID: "used"), new = try ICloudJournal(directory: root(), deviceID: "new")
        let profile = UUID(), categories: Set<ICloudCategory> = [.boosts, .bookmarks]
        func boost(_ css: String) -> ICloudItem { ICloudItem(category: .boosts, id: "site", profileID: profile, fields: ["css": Data(css.utf8)]) }
        let bookmark = ICloudItem(category: .bookmarks, id: "b", profileID: profile, fields: ["title": Data("1".utf8)])
        for _ in 0..<5 {
            try await used.capture([boost("old"), bookmark], enabled: categories)
            try await used.capture([boost("older"), bookmark], enabled: categories)
        }
        try await used.capture([], enabled: categories)
        try await new.capture([boost("mine"), bookmark], enabled: categories)
        try await new.merge(await used.outgoing(enabled: categories), joining: await new.joining(categories))
        let kept = await new.items(enabled: categories)
        XCTAssertEqual(kept, [boost("mine")], "a bookmark's identity is random, so that one is the one deleted")
        try await used.merge(await new.outgoing(enabled: categories))
        let there = await used.items(enabled: categories)
        XCTAssertEqual(there, [boost("mine")], "and the other Mac gets it")
    }

    /// One Mac adds a picture to a board while the other moves something on it. The objects of one
    /// with the pictures of the other cannot be read, and that stopped every later sync.
    func testABoardChangedOnTwoMacsStaysWholeOnBoth() async throws {
        let profile = UUID(), id = profile.uuidString.lowercased() + "/" + UUID().uuidString.lowercased()
        func board(_ title: String, _ objects: String, picture: Bool) -> ICloudItem {
            var fields = ["title": Data(title.utf8), "itemsDigest": Data(objects.utf8), "imageDigests": Data((picture ? "p" : "").utf8)]
            if picture { fields["asset.p"] = Data([1]) }
            return ICloudItem(category: .easels, id: id, profileID: profile, fields: fields)
        }
        func document(_ item: ICloudItem) -> [String: Data] { item.fields.filter { $0.key != "title" } }
        for (first, second) in [("a", "b"), ("b", "a")] {
            for renames in [false, true] {
                let x = try ICloudJournal(directory: root(), deviceID: first), y = try ICloudJournal(directory: root(), deviceID: second)
                try await x.capture([board("Plan", "one", picture: false)], enabled: [.easels])
                try await y.merge(await x.pending(enabled: [.easels]))
                try await y.markApplied([board("Plan", "one", picture: false)], enabled: [.easels])
                let pictured = board("Plan", "two", picture: true), moved = board("Plan", "three", picture: false)
                try await x.capture([pictured], enabled: [.easels])
                if renames { try await x.capture([board("Trip", "two", picture: true)], enabled: [.easels]) }
                try await y.capture([moved], enabled: [.easels])
                let left = await x.pending(enabled: [.easels]), right = await y.pending(enabled: [.easels])
                try await x.merge(right); try await y.merge(left)
                let here = await x.items(enabled: [.easels]), there = await y.items(enabled: [.easels])
                XCTAssertEqual(here, there)
                XCTAssertEqual(here.count, 2, "one goes on and the other is kept as a copy")
                XCTAssertEqual(Set(here.map(document)), [document(pictured), document(moved)])
                // As iCloud hands both back: nothing more to settle.
                try await x.merge(left + right)
                let settled = await x.items(enabled: [.easels])
                XCTAssertEqual(settled, here)
            }
            // The same when one Mac joins with its own version of the board, or deleted it and brought it back.
            for restores in [false, true] {
                let x = try ICloudJournal(directory: root(), deviceID: first), y = try ICloudJournal(directory: root(), deviceID: second)
                let start = board("Plan", "one", picture: false), pictured = board("Plan", "two", picture: true), moved = board("Plan", "three", picture: false)
                try await x.capture([restores ? start : moved], enabled: [.easels])
                if restores {
                    try await y.merge(await x.pending(enabled: [.easels]))
                    try await y.markApplied([start], enabled: [.easels])
                    try await x.capture([], enabled: [.easels])
                    try await x.capture([moved], enabled: [.easels])
                }
                for objects in ["3", "4", "5", "6"] { try await y.capture([board("Plan", objects, picture: true)], enabled: [.easels]) }
                try await y.capture([pictured], enabled: [.easels])
                let left = await x.pending(enabled: [.easels]), right = await y.pending(enabled: [.easels])
                try await y.merge(left, joining: restores ? [] : [.easels]); try await x.merge(right)
                let here = await x.items(enabled: [.easels]), there = await y.items(enabled: [.easels])
                XCTAssertEqual(here, there)
                XCTAssertEqual(Set(here.map(document)), [document(pictured), document(moved)], "restored: \(restores)")
            }
            // Both had the same later rename from a third Mac when they met: they still agree.
            let named = try ICloudJournal(directory: root(), deviceID: "c"), start = board("Plan", "one", picture: false)
            let x = try ICloudJournal(directory: root(), deviceID: first), y = try ICloudJournal(directory: root(), deviceID: second)
            try await named.capture([start], enabled: [.easels])
            for (journal, objects) in [(x, "two"), (y, "three")] {
                try await journal.merge(await named.pending(enabled: [.easels]))
                try await journal.markApplied([start], enabled: [.easels])
                try await journal.capture([board("Plan", objects, picture: objects == "two")], enabled: [.easels])
            }
            for title in ["A", "B", "C", "Trip"] { try await named.capture([board(title, "one", picture: false)], enabled: [.easels]) }
            for journal in [x, y] { try await journal.merge(await named.pending(enabled: [.easels])) }
            let left = await x.pending(enabled: [.easels]), right = await y.pending(enabled: [.easels])
            try await x.merge(right); try await y.merge(left)
            let here = await x.items(enabled: [.easels]), there = await y.items(enabled: [.easels])
            XCTAssertEqual(here, there)
            XCTAssertTrue(Set(here.map(document)).isSuperset(of: [document(board("", "two", picture: true)), document(board("", "three", picture: false))]))
        }
    }

    /// Vane 0.3.1 keeps the newer of every field, and sends that each time it gets anything else.
    func testABoardAnOlderVersionMergedIsNotSentBackToIt() {
        func field(_ value: String, _ writer: String, _ counter: UInt64) -> ICloudField {
            ICloudField(value: Data(value.utf8), version: ICloudVersion(vector: [writer: counter], writer: writer, counter: counter))
        }
        // This Mac added a picture and then moved something; the other added one in between.
        for pictures in ["p", "zz"] {
            let mine = ICloudRecord(category: .easels, id: "b", fields: ["itemsDigest": field("mine", "a", 14), "imageDigests": field(pictures, "a", 10)])
            var mixed = mine
            mixed.fields["imageDigests"] = field("q", "b", 12)
            XCTAssertEqual(ICloudRecord.merged(mine, mixed), mixed)
            XCTAssertEqual(ICloudRecord.merged(mixed, mine), mixed)
        }
    }

    /// History off and on again: iCloud still holds this Mac's visits, so they are not all sent again.
    func testHistoryTurnedBackOnSendsOnlyWhatIsNew() async throws {
        let journal = try ICloudJournal(directory: root(), deviceID: "a"), profile = UUID()
        func visit(_ id: String) -> ICloudItem { ICloudItem(category: .history, id: id, profileID: profile, fields: ["title": Data(id.utf8)]) }
        try await journal.capture([visit("1"), visit("2")], enabled: [.history])
        let sent = await journal.pending(enabled: [.history])
        try await journal.acknowledge(sent)
        try await journal.markApplied([visit("1"), visit("2")], enabled: [.history])
        try await journal.forget([.history])
        let joining = await journal.joining([.history])
        XCTAssertEqual(joining, [.history])
        try await journal.capture([visit("1"), visit("2"), visit("3")], enabled: [.history])
        try await journal.merge(sent, joining: joining)
        let pending = await journal.pending(enabled: [.history]), items = await journal.items(enabled: [.history])
        XCTAssertEqual(pending.map(\.id), ["3"])
        XCTAssertEqual(items.count, 3)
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

    /// Quit while a sync was still writing what came in: read again, that is no edit made here.
    func testWhatASyncWroteBeforeAQuitIsNotSentAsAnEdit() async throws {
        let there = try ICloudJournal(directory: root(), deviceID: "there"), here = try ICloudJournal(directory: root(), deviceID: "here")
        try await there.capture([setting("kagi")], enabled: [.search])
        try await here.markApplied([], enabled: [.search])
        try await here.merge(await there.outgoing(enabled: [.search]))
        try await here.capture([setting("kagi")], enabled: [.search])
        let echoed = await here.pending(enabled: [.search])
        XCTAssertTrue(echoed.isEmpty)
        try await here.capture([setting("google")], enabled: [.search])
        let edited = await here.items(enabled: [.search]), pending = await here.pending(enabled: [.search])
        XCTAssertEqual(edited, [setting("google")])
        XCTAssertEqual(pending.count, 1)
    }

    /// Updated, this Mac knows a field that a newer one has already set.
    func testAFieldReadForTheFirstTimeDoesNotReplaceTheOneInICloud() async throws {
        let newer = try ICloudJournal(directory: root(), deviceID: "newer"), updated = try ICloudJournal(directory: root(), deviceID: "updated")
        try await newer.capture([setting("kagi", extra: ["future": "1"])], enabled: [.search])
        try await updated.merge(await newer.outgoing(enabled: [.search]))
        try await updated.markApplied([setting("kagi")], enabled: [.search])
        try await updated.capture([setting("kagi", extra: ["future": "0"])], enabled: [.search])
        let items = await updated.items(enabled: [.search]), pending = await updated.pending(enabled: [.search])
        XCTAssertEqual(items, [setting("kagi", extra: ["future": "1"])])
        XCTAssertTrue(pending.isEmpty)
        try await updated.capture([setting("kagi", extra: ["future": "2"])], enabled: [.search])
        let edited = await updated.items(enabled: [.search])
        XCTAssertEqual(edited, [setting("kagi", extra: ["future": "2"])])
        // Came in, but Vane quit or failed before it was applied: then set here, that is an edit.
        let behind = try ICloudJournal(directory: root(), deviceID: "z")
        try await behind.capture([setting("kagi")], enabled: [.search])
        try await behind.merge(await newer.outgoing(enabled: [.search]))
        try await behind.capture([setting("kagi", extra: ["future": "2"])], enabled: [.search])
        let set = await behind.items(enabled: [.search])
        XCTAssertEqual(set, edited)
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
