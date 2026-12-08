import CloudKit
import Foundation
import Synchronization

/// Offline checks for the sync journal's bookkeeping: epochs of categories that are off,
/// forgetting History while it is off, Easels too large to sync, and batched server lookups. No CloudKit account, network or window.
enum ICloudSyncChecks {
    /// Spins the run loop rather than blocking: the lookup hops to the main actor.
    static func check() -> [(String, Bool)] {
        let results = Mutex<[(String, Bool)]?>(nil)
        Task.detached {
            let found: [(String, Bool)]
            do { found = try await checks() } catch { found = [("icloud journal checks ran (\(error))", false)] }
            let restored: [(String, Bool)]
            do { restored = try await restoreChecks() } catch { restored = [("backup restore snapshot checks ran (\(error))", false)] }
            results.withLock { $0 = found + restored }
        }
        let deadline = Date.now.addingTimeInterval(60)
        while results.withLock({ $0 }) == nil, Date.now < deadline {
            RunLoop.current.run(mode: .default, before: Date.now.addingTimeInterval(0.01))
        }
        return (results.withLock { $0 } ?? [("icloud journal checks finished", false)]) + boardChecks()
    }

    private static func checks() async throws -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-sync-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var result: [(String, Bool)] = []
        let profile = UUID()
        func item(_ category: ICloudCategory, _ id: String, _ value: String) -> ICloudItem {
            ICloudItem(category: category, id: id, profileID: profile, parentID: nil, fields: ["value": Data(value.utf8)])
        }

        // Epochs: an exchange reports only the categories it synced.
        let epochs = try ICloudJournal(directory: root.appendingPathComponent("epochs"), deviceID: "local")
        try await epochs.setEpochs([.bookmarks: "a", .history: "b"])
        try await epochs.setEpochs([.bookmarks: "c"])
        let kept = await epochs.epochs
        result.append(("a category that is off keeps its epoch", kept == [.bookmarks: "c", .history: "b"]))

        try await epochs.reset([.history])
        let removed = await epochs.epochs
        result.append(("removing a category's iCloud data forgets its epoch", removed == [.bookmarks: "c"]))

        // History cleared, then turned off: the journal forgets the visits, keeps the deletion.
        let history = try ICloudJournal(directory: root.appendingPathComponent("history"), deviceID: "local")
        let visit = item(.history, "visit", "https://visited.example"), cleared = item(.history, "cleared", "https://cleared.example")
        let mark = item(.bookmarks, "mark", "https://kept.example")
        let all = Set(ICloudCategory.allCases), both: Set<ICloudCategory> = [.history, .bookmarks]
        try await history.capture([visit, cleared, mark], enabled: both)
        try await history.acknowledge(await history.pending(enabled: both))
        // `cleared` is cleared and `visit` revisited, neither sent before History goes off.
        try await history.capture([item(.history, "visit", "https://visited.example/again"), mark], enabled: both)
        try await history.forget([.history])
        let historyLive = await history.items(enabled: [.history]), historyBase = await history.baseline(.history)
        let historySent = await history.pending(enabled: all).filter { $0.category == .history }
        let bookmarks = await history.items(enabled: [.bookmarks])
        result.append(("forgetting History leaves no visit, edit or baseline behind", historyLive.isEmpty && historyBase.isEmpty))
        result.append(("…but keeps a pending clear, with no URL in it",
            historySent.map(\.key) == [cleared.key] && historySent.allSatisfy { $0.deletion != nil && $0.fields.isEmpty }))
        result.append(("…and leaves other categories alone", bookmarks == [mark]))
        try await history.capture([mark], enabled: [.bookmarks])
        let afterwards = await history.deleted(enabled: all)
        result.append(("…and records no new deletion for the visits", afterwards.map(\.key) == [cleared.key]))
        let file = root.appendingPathComponent("history").appendingPathComponent("icloud-journal.json")
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(20))
        try await history.forget([.history])
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        result.append(("forgetting what is already gone writes nothing", before == after))
        // History back on: the visit still here uploads as new, and the clear goes with it.
        try await history.capture([visit, mark], enabled: both)
        let resumed = await history.pending(enabled: [.history])
        result.append(("turning History back on sends the kept clear",
            resumed.map(\.key).sorted() == [cleared.key, visit.key].sorted()
                && resumed.first { $0.key == cleared.key }?.deletion != nil && resumed.first { $0.key == visit.key }?.deletion == nil))

        // An Easel too large to sync, edited on another Mac, then shrunk here.
        let easels = try ICloudJournal(directory: root.appendingPathComponent("easels"), deviceID: "local")
        let remote = try ICloudJournal(directory: root.appendingPathComponent("easels-remote"), deviceID: "other")
        let boardID = profile.uuidString.lowercased() + "/" + UUID().uuidString.lowercased()
        func board(title: String, items: String, image: Data?) -> ICloudItem {
            var fields = ["title": Data(title.utf8), "itemsDigest": Data(items.utf8)]
            fields["asset.image"] = image
            return ICloudItem(category: .easels, id: boardID, profileID: profile, parentID: profile.uuidString.lowercased(), fields: fields)
        }
        let small = board(title: "Plan", items: "one", image: Data([1]))
        let large = ICloudItem.unsyncable(category: .easels, id: boardID, profileID: profile)
        try await easels.capture([small], enabled: [.easels])
        let boardSent = await easels.pending(enabled: [.easels])
        try await easels.acknowledge(boardSent)
        try await remote.merge(boardSent)
        try await remote.markApplied([small], enabled: [.easels])
        try await easels.capture([large], enabled: [.easels])
        try await easels.markApplied([large], enabled: [.easels])
        let grownPending = await easels.pending(enabled: [.easels]), grownDeleted = await easels.deleted(enabled: [.easels])
        result.append(("an Easel grown too large is neither sent nor deleted", grownPending.isEmpty && grownDeleted.isEmpty))
        try await remote.capture([board(title: "Renamed", items: "one", image: Data([1]))], enabled: [.easels])
        try await easels.capture([large], enabled: [.easels])
        try await easels.merge(await remote.pending(enabled: [.easels]))
        try await easels.markApplied([large], enabled: [.easels])   // apply leaves the large board alone
        try await easels.capture([board(title: "Plan", items: "two", image: nil)], enabled: [.easels])
        let shrunk = await easels.items(enabled: [.easels]).first
        result.append(("an oversized Easel edited elsewhere, then shrunk here, keeps the remote edit",
            shrunk?.fields["title"] == Data("Renamed".utf8) && shrunk?.fields["itemsDigest"] == Data("two".utf8)
                && shrunk?.fields["asset.image"] == nil))

        // Server lookups: one fetch per batch, unknown ids answered as absent.
        let zone = CKRecordZone.ID(zoneName: "check", ownerName: CKCurrentUserDefaultName)
        let ids = (0..<5).map { CKRecord.ID(recordName: "r\($0)", zoneID: zone) }
        let cached = CKRecord(recordType: "VaneEntity", recordID: ids[0])
        let calls = Mutex<[[CKRecord.ID]]>([])
        let loaded = try await ICloudServerRecordLookup.loadAll(ids, cached: [ids[0]: cached], batch: 2) { batch in
            calls.withLock { $0.append(batch) }
            return Dictionary(uniqueKeysWithValues: batch.map { id in
                (id, id == ids[4] ? .failure(CKError(.unknownItem)) : .success(CKRecord(recordType: "VaneEntity", recordID: id)))
            })
        }
        let batches = calls.withLock { $0 }
        result.append(("server lookups batch, skipping records already fetched",
            batches.map(\.count) == [2, 2] && !batches.joined().contains(ids[0])))
        result.append(("…and an unknown record is absent, not an error",
            loaded.count == 5 && loaded[ids[4]] == .some(nil) && loaded[ids[0]]??.recordID == ids[0] && loaded[ids[2]]??.recordID == ids[2]))
        var failed = false
        do {
            _ = try await ICloudServerRecordLookup.loadAll([ids[1]], cached: [:]) { batch in
                Dictionary(uniqueKeysWithValues: batch.map { ($0, .failure(CKError(.networkFailure))) })
            }
        } catch { failed = true }
        result.append(("…while any other lookup failure stops the send", failed))
        return result
    }

    /// The first launch after a backup restore, through the controller and a scratch
    /// library: what the restored library holds keeps its baseline, what it lacks leaves it,
    /// what the restore left alone is untouched, and the library itself is not written.
    @MainActor private static func restoreChecks() async throws -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-restore-controller-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "vane.restore-check.\(UUID())"
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.dropScratchSuite(suite) }
        guard let defaults = UserDefaults(suiteName: suite) else { return [("a scratch preferences suite opens", false)] }
        let manager = ProfileManager(directory: root, sandboxed: true)
        guard let profile = manager.profiles.first(where: { $0.id != Profile.incognito.id })?.id else { return [("a scratch profile exists", false)] }
        let store = Store(path: ProfileManager.dbURL(for: profile, in: root).path, profileID: profile)
        // In the backup: a visit synced before it, and one recorded while History sync was off.
        store.record([(URL(string: "https://synced.example/")!, "Synced", Date(timeIntervalSince1970: 1_700_000_000))])
        let synced = try await store.captureICloud([.history], profile: profile)
        store.record([(URL(string: "https://unsynced.example/")!, "Unsynced", Date(timeIntervalSince1970: 1_700_000_100))])

        // The journal's baseline, from the newer library the backup replaced: a visit made
        // after the backup, an extension removed before the restore, one in a profile the
        // backup lacks, this Mac's open tab, and an Easel.
        func item(_ category: ICloudCategory, _ id: String, profile owner: UUID = profile) -> ICloudItem {
            ICloudItem(category: category, id: id, profileID: owner, parentID: nil, fields: ["value": Data(id.utf8)])
        }
        let later = item(.history, "later"), removed = item(.extensions, "removed"), gone = item(.extensions, "gone", profile: UUID())
        let tab = item(.openTabs, "local|tab"), board = item(.easels, "board")
        let enabled: Set<ICloudCategory> = [.history, .extensions, .openTabs, .easels]
        let seed = try ICloudJournal(directory: root, deviceID: "local")
        try await seed.capture(synced + [later, removed, gone, tab, board], enabled: enabled)
        try await seed.acknowledge(await seed.pending(enabled: enabled))
        let marker = ICloudJournal.restoreMarker(in: root)
        try BackupIO.write(Data(), marker)

        let library = ICloudLibraryAdapter(directory: root, defaults: defaults, deviceID: "local", profiles: manager, storeProvider: { _ in store })
        let easels = RestoreCheckAdapter()
        let controller = ICloudController(directory: root, defaults: defaults, transport: RestoreCheckTransport(),
                                          adapters: [library, easels], recovery: {})
        func baseline() async throws -> Set<String> {
            let journal = try ICloudJournal(directory: root, deviceID: "local")
            var keys = Set<String>()
            for category in enabled { keys.formUnion(await journal.baseline(category).keys) }
            return keys
        }
        var result: [(String, Bool)] = []

        // Asked by a sync whose admission was revoked, with the Easel unreadable for now.
        let revoked = ICloudAdmission(); revoked.revoke()
        easels.fails = true
        let unread = try await ICloudApplyContext.$admission.withValue(revoked) { try await controller.recordRestoredLibrary().value }
        let left = try? JSONDecoder().decode([String].self, from: Data(contentsOf: marker))
        let first = try await baseline()
        let identities = try await store.captureICloud([.history], profile: profile, assignIdentities: false)
        result.append(("the restore snapshot reads through a revoked sync's admission", unread == [.easels]))
        result.append(("…keeps the baseline of what the restored library holds, and drops what it lacks",
            synced.allSatisfy { first.contains($0.key) } && !first.contains(later.key)))
        result.append(("…leaves what the backup does not hold, but for a profile the restore removed",
            first.contains(removed.key) && !first.contains(gone.key)))
        result.append(("…leaves this Mac's own device rows, so their capture deletes them as usual", first.contains(tab.key)))
        result.append(("…keeps the marker and the baseline of a category it could not read", left == ["easels"] && first.contains(board.key)))
        result.append(("…and gives no visit a sync identity", identities.map(\.key) == synced.map(\.key)))

        easels.fails = false
        let retried = try await controller.recordRestoredLibrary().value
        let second = try await baseline()
        result.append(("an unreadable category is read on the next try, and the marker goes",
            retried.isEmpty && !FileManager.default.fileExists(atPath: marker.path) && !second.contains(board.key)
                && second.contains(removed.key)))
        return result
    }

    private static func boardChecks() -> [(String, Bool)] {
        func board(_ bytes: Int, fields: Int = 1) -> ICloudItem {
            var values: [String: Data] = [:]
            for index in 0..<fields { values["asset.\(index)"] = Data(count: index == 0 ? bytes : 1) }
            return ICloudItem(category: .easels, id: "b", profileID: UUID(), parentID: nil, fields: values)
        }
        return [
            ("an Easel within a record's size syncs", ICloudContentAdapter.boardFits(board(20 * 1024 * 1024))),
            ("an Easel whose record would pass 32 MiB is left out", !ICloudContentAdapter.boardFits(board(24 * 1024 * 1024))),
            ("an Easel with more fields than a record allows is left out", !ICloudContentAdapter.boardFits(board(10, fields: 513))),
        ]
    }
}

/// Never reached: the restore snapshot reads only local state.
@MainActor private final class RestoreCheckTransport: ICloudTransport {
    func account() async throws -> String { throw ICloudFailure.unavailable("offline check") }
    func exchange(pending: [ICloudRecord], enabled: Set<ICloudCategory>, state: Data?, epochs: [ICloudCategory: String],
                  persistState: @escaping @Sendable (Data) async throws -> Void) async throws -> ICloudExchange {
        throw ICloudFailure.unavailable("offline check")
    }
    func remove(_ categories: Set<ICloudCategory>) async throws { throw ICloudFailure.unavailable("offline check") }
}

/// Easels, unreadable while `fails`, then empty.
@MainActor private final class RestoreCheckAdapter: ICloudAdapter {
    let categories: Set<ICloudCategory> = [.easels]
    var fails = false
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        if fails { throw ICloudFailure.storage("unreadable for the check") }
        return []
    }
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {}
}
