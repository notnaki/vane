import vane
import VaneBlocker
import VaneAI
import VaneCore
import VaneDevices
import VaneEasel
import VaneImport
import VanePasswords
import VaneSync
import VaneUpdater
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

    /// The first launch after a backup restore, through the controller, a scratch library
    /// and an offline transport: the restored library is read once and nothing is written
    /// to it; what it holds wins at the first exchange, what it lacks is neither deleted
    /// elsewhere nor lost here, and what the restore left alone is untouched.
    @MainActor private static func restoreChecks() async throws -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-restore-controller-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "vane.restore-check.\(UUID())"
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.dropScratchSuite(suite) }
        guard let defaults = UserDefaults(suiteName: suite) else { return [("a scratch preferences suite opens", false)] }
        // Sync on, for History and Easels only.
        defaults.set(true, forKey: "icloud.enabled")
        defaults.set("local", forKey: "icloud.deviceID")   // the seeded journal's
        for category in ICloudCategory.allCases { defaults.set([.history, .easels].contains(category), forKey: "icloud.category." + category.rawValue) }
        var result: [(String, Bool)] = []
        let manager = ProfileManager(directory: root, sandboxed: true)
        guard let profile = manager.profiles.first(where: { $0.id != Profile.incognito.id })?.id else { return [("a scratch profile exists", false)] }
        let store = Store(path: ProfileManager.dbURL(for: profile, in: root).path, profileID: profile)
        // In the backup: a visit synced before it, one recorded while History sync was off,
        // and a Space with no layout yet, as an older library has.
        store.record([(URL(string: "https://synced.example/")!, "Synced", Date(timeIntervalSince1970: 1_700_000_000))])
        let synced = try await store.captureICloud([.history], profile: profile)
        store.record([(URL(string: "https://unsynced.example/")!, "Unsynced", Date(timeIntervalSince1970: 1_700_000_100))])
        let space = Space(name: "Restored", profileID: profile, pinnedTabURLs: [URL(string: "https://pinned.example/")!])
        try JSONEncoder().encode([space]).write(to: ProfileManager.spacesURL(for: profile, in: root))

        // The journal, from the newer library the backup replaced: a visit made after the
        // backup, an extension removed before the restore, one in a profile the backup lacks,
        // this Mac's open tab, Easels c, d and e from the backup and f made after it, and a
        // Space made after the backup.
        func item(_ category: ICloudCategory, _ id: String, _ value: String? = nil, profile owner: UUID = profile) -> ICloudItem {
            ICloudItem(category: category, id: id, profileID: owner, parentID: nil, fields: ["value": Data((value ?? id).utf8)])
        }
        let laterFields: [String: Any] = ["url": "https://later.example/", "title": "Later", "at": 1_700_000_200.0, "kind": "page", "folderID": NSNull()]
        let later = ICloudItem(category: .history, id: UUID().uuidString, profileID: profile, parentID: nil,
            fields: try laterFields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) })
        let removed = item(.extensions, "removed"), gone = item(.extensions, "gone", profile: UUID())
        let tab = item(.openTabs, "local|tab")
        let c = item(.easels, "c"), d = item(.easels, "d"), e = item(.easels, "e"), e2 = item(.easels, "e", "e2"), f = item(.easels, "f")
        let laterSpace = ICloudDeletionFence(kind: .space, profileID: profile, id: UUID().uuidString)
        let seeded: Set<ICloudCategory> = [.history, .extensions, .openTabs, .easels]
        let seed = try ICloudJournal(directory: root, deviceID: "local")
        try await seed.observeAncestorInventory([ICloudDeletionFence(kind: .profile, profileID: profile, id: profile.uuidString),
            ICloudDeletionFence(kind: .space, profileID: profile, id: space.id.uuidString), laterSpace])
        try await seed.capture(synced + [later, removed, gone, tab, c, d, e, f], enabled: seeded)
        let shared = await seed.pending(enabled: seeded)
        try await seed.acknowledge(shared)
        try await seed.markApplied(synced + [later, removed, gone, tab, c, d, e, f], enabled: seeded)
        // After the backup, another Mac deleted c and edited e; this Mac never heard.
        let other = try ICloudJournal(directory: root.appendingPathComponent("other"), deviceID: "other")
        try await other.merge(shared)
        try await other.markApplied([c, d, e, f], enabled: [.easels])
        try await other.capture([d, e2, f], enabled: [.easels])
        let unheard = await other.pending(enabled: [.easels])
        try await other.acknowledge(unheard)
        let marker = ICloudJournal.restoreMarker(in: root)
        // The restore marks only a library with an iCloud journal.
        let fresh = root.appendingPathComponent("fresh")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try BackupRestore.markICloudRestore(in: fresh)
        try BackupRestore.markICloudRestore(in: root)
        result.append(("a restore with no iCloud journal leaves no mark, and one with a journal does",
            !FileManager.default.fileExists(atPath: ICloudJournal.restoreMarker(in: fresh).path)
                && (try? Data(contentsOf: marker)) == Data()))

        let library = ICloudLibraryAdapter(directory: root, defaults: defaults, deviceID: "local", profiles: manager, storeProvider: { _ in store })
        let easels = RestoreCheckAdapter(categories: [.easels], items: [c, d, e])
        let transport = RestoreCheckTransport()
        let controller = ICloudController(directory: root, defaults: defaults, transport: transport,
                                          adapters: [library, easels], recovery: {})
        func files() -> [String: Data] {
            let names = FileManager.default.subpaths(atPath: root.path) ?? []
            return Dictionary(uniqueKeysWithValues: names.compactMap { name in
                // The database, by its rows below; the journal and marker are iCloud's own.
                guard !name.contains(".db"), !name.hasPrefix("icloud-"), !name.hasPrefix("other"),
                      let data = FileManager.default.contents(atPath: root.appendingPathComponent(name).path) else { return nil }
                return (name, data)
            })
        }
        func baseline() async throws -> Set<String> {
            let journal = try ICloudJournal(directory: root, deviceID: "local")
            var keys = Set<String>()
            for category in seeded { keys.formUnion(await journal.baseline(category).keys) }
            return keys
        }

        // The restore's launch, with a sync whose admission was revoked still around.
        _ = try await store.captureICloud([.history], profile: profile, identitiesOnly: true)
        let before = files(), untouched = try await baseline()
        let revoked = ICloudAdmission(); revoked.revoke()
        await ICloudApplyContext.$admission.withValue(revoked) { await controller.recordRestoredLibrary() }
        let snapshot = try? JSONDecoder().decode(ICloudController.RestoreSnapshot.self, from: Data(contentsOf: marker))
        let identities = try await store.captureICloud([.history], profile: profile, identitiesOnly: true)
        let spaceKey = ICloudIdentity.recordKey(category: .spaces, id: space.id.uuidString, profileID: profile)
        result.append(("the restore read takes each category's identities, through a revoked sync's admission",
            snapshot?.restored[.easels] == Set([c, d, e].map(\.key)) && snapshot?.restored[.history] == Set(synced.map(\.key))
                && snapshot?.restored[.spaces] == [spaceKey] && snapshot?.inventory?.contains { $0.id == space.id.uuidString } == true))
        result.append(("…writes nothing to the library: no Space layout, Space list or profile file", files() == before))
        result.append(("…gives no visit a sync identity", identities.map(\.key) == synced.map(\.key)))
        result.append(("…and leaves the journal for the next sync", try await baseline() == untouched))

        // d deleted after the restore; asking again reads nothing new.
        easels.items[d.key] = nil
        await controller.recordRestoredLibrary()
        let again = try? JSONDecoder().decode(ICloudController.RestoreSnapshot.self, from: Data(contentsOf: marker))
        result.append(("…and only once: asked again, it keeps its first answer", again != nil && again == snapshot))

        // Then the first sync, which brings the other Mac's news: c's deletion, which iCloud
        // had before the restore, and e's edit, which it received after.
        transport.incoming = unheard
        transport.modified = [c.key: Date().addingTimeInterval(-3600), e.key: Date().addingTimeInterval(3600)]
        await controller.syncNow()
        let firstSent = Set((transport.exchanges.first ?? []).map(\.key))
        let first = try await baseline()
        let journal = try ICloudJournal(directory: root, deviceID: "local")
        let fences = await journal.deletionFences()
        let visits = Set(try await store.captureICloud([.history], profile: profile).map(\.key))
        result.append(("the first sync after a restore succeeds, and the marker goes",
            controller.lastError == nil && !FileManager.default.fileExists(atPath: marker.path)))
        result.append(("…keeps what the restore left alone, but for a profile it removed",
            first.contains(removed.key) && !first.contains(gone.key) && first.contains(tab.key)))
        result.append(("…does not fence a Space made after the backup", !fences.contains { $0.id == laterSpace.id }))
        result.append(("…and brings back what was made after the backup", visits.contains(later.key) && easels.items[f.key] == f))
        result.append(("an Easel another Mac deleted after the backup comes back here", easels.items[c.key] == c))
        result.append(("…while one it edited after the restore keeps that edit", easels.items[e.key] == e2))
        result.append(("…and one deleted after the restore stays deleted", easels.items[d.key] == nil))
        result.append(("…and nothing restored is sent before the exchange puts it back", firstSent.isDisjoint(with: [c.key, d.key, e.key])))

        // What the first exchange put back goes with the next one; the other Mac takes it.
        transport.incoming = []; transport.modified = [:]
        await controller.syncNow()
        try await other.merge(transport.sent)
        let there = Dictionary(await other.items(enabled: [.easels]).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        result.append(("…and so do the other Macs", controller.lastError == nil && there[c.key] == c && there[e.key] == e2
            && there[d.key] == nil && there[f.key] == f))

        // A marker this build cannot read, as after going back to an older Vane, counts as
        // nothing restored rather than stop every sync.
        let unusable = root.appendingPathComponent("unusable")
        try FileManager.default.createDirectory(at: unusable, withIntermediateDirectories: true)
        try await ICloudJournal(directory: unusable, deviceID: "local").checkpoint()
        try BackupIO.write(Data(#"{"restored":["aCategoryFromLater",["x"]]}"#.utf8), ICloudJournal.restoreMarker(in: unusable))
        let unusableController = ICloudController(directory: unusable, defaults: defaults, transport: RestoreCheckTransport(),
            adapters: [RestoreCheckAdapter(categories: [.easels], items: [c])], recovery: {})
        await unusableController.syncNow()
        result.append(("an unreadable restore record is dropped and sync goes on",
            unusableController.lastError == nil && !FileManager.default.fileExists(atPath: ICloudJournal.restoreMarker(in: unusable).path)))

        // With no iCloud journal there is nothing to correct, and nothing is read.
        let unsynced = root.appendingPathComponent("unsynced")
        try FileManager.default.createDirectory(at: unsynced, withIntermediateDirectories: true)
        try BackupIO.write(Data(), ICloudJournal.restoreMarker(in: unsynced))
        let unsyncedAdapter = RestoreCheckAdapter(categories: [.readingQueue], items: [:]); unsyncedAdapter.hangs = true
        let unsyncedStarted = ContinuousClock.now
        await ICloudController(directory: unsynced, defaults: defaults, transport: RestoreCheckTransport(),
            adapters: [unsyncedAdapter], recovery: {}).recordRestoredLibrary(within: .seconds(3))
        result.append(("a library that never synced skips the restore read",
            ContinuousClock.now - unsyncedStarted < .seconds(1)
                && !FileManager.default.fileExists(atPath: ICloudJournal.restoreMarker(in: unsynced).path)))

        // A read that does not finish in time keeps what it had and opens the window. History
        // is read on its own, so a long one costs only itself.
        let slow = root.appendingPathComponent("slow")
        try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
        try await ICloudJournal(directory: slow, deviceID: "local").checkpoint()
        try BackupIO.write(Data(), ICloudJournal.restoreMarker(in: slow))
        let hanging = RestoreCheckAdapter(categories: [.easels, .history], items: [c]); hanging.hangsOn = .history
        let stuck = ICloudController(directory: slow, defaults: defaults, transport: RestoreCheckTransport(),
            adapters: [hanging], recovery: {})
        let started = ContinuousClock.now
        await stuck.recordRestoredLibrary(within: .milliseconds(300))
        let waited = ContinuousClock.now - started
        let partial = try? JSONDecoder().decode(ICloudController.RestoreSnapshot.self, from: Data(contentsOf: ICloudJournal.restoreMarker(in: slow)))
        result.append(("the restore read gives up in time, keeping what it had read",
            waited < .seconds(3) && partial?.restored == [.easels: [c.key]]))

        // Content blocking's identities while a subscription download holds its store.
        let subscriptions = FilterSubscriptions(directory: root.appendingPathComponent("FilterSubscriptions"),
            fetch: { _ in try await Task.sleep(for: .seconds(20)); return .init(status: 304) }, validate: { _ in }, persist: { _ in })
        let downloading = Task { try? await subscriptions.add(URL(string: "https://filters.example/list.txt")!) }
        defer { downloading.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        let content = ICloudContentAdapter(directory: root, defaults: defaults, profileIDs: { [profile] },
            easelStore: { EaselStore(profileID: $0, directory: root) }, readingStore: { try ReadingQueueStore(profileID: $0, directory: root) },
            boosts: SiteBoostStore(defaults: defaults), subscriptions: subscriptions)
        let reading = ContinuousClock.now
        let blocking = try? await ICloudApplyContext.$identitiesOnly.withValue(true) { try await content.capture([.contentBlocking]) }
        result.append(("the restore read does not wait on a filter subscription's download",
            !subscriptions.updating.isEmpty && blocking != nil && ContinuousClock.now - reading < .seconds(5)))

        // With History off, the restore still reads its visits' identities, and the journal
        // keeps them until History's first exchange.
        defaults.set(false, forKey: "icloud.category.history")
        let historyOff = root.appendingPathComponent("history-off")
        try FileManager.default.createDirectory(at: historyOff, withIntermediateDirectories: true)
        try await ICloudJournal(directory: historyOff, deviceID: "local").checkpoint()
        try BackupIO.write(Data(), ICloudJournal.restoreMarker(in: historyOff))
        let visit = item(.history, "visit")
        let offController = ICloudController(directory: historyOff, defaults: defaults, transport: RestoreCheckTransport(),
            adapters: [RestoreCheckAdapter(categories: [.easels, .history], items: [c, visit])], recovery: {})
        await offController.recordRestoredLibrary()
        await offController.syncNow()
        let offRestored = await (try ICloudJournal(directory: historyOff, deviceID: "local")).restored
        result.append(("History off keeps the restored visits", offController.lastError == nil && offRestored == [.history: [visit.key]]))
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

/// An offline iCloud: hands over `incoming` at each exchange and keeps what was sent.
@MainActor private final class RestoreCheckTransport: ICloudTransport {
    var incoming: [ICloudRecord] = []
    var modified: [String: Date] = [:]
    private(set) var exchanges: [[ICloudRecord]] = []
    var sent: [ICloudRecord] { exchanges.flatMap { $0 } }
    func account() async throws -> String { "restore-check" }
    func exchange(pending: [ICloudRecord], enabled: Set<ICloudCategory>, state: Data?, epochs: [ICloudCategory: String],
                  persistState: @escaping @Sendable (Data) async throws -> Void) async throws -> ICloudExchange {
        exchanges.append(pending)
        return ICloudExchange(received: incoming, acknowledged: pending, state: Data([1]), modified: modified)
    }
    func remove(_ categories: Set<ICloudCategory>) async throws { throw ICloudFailure.unavailable("offline check") }
}

/// A local owner holding `items` by key; one that `hangs` never finishes a capture, nor
/// one that includes `hangsOn`.
@MainActor private final class RestoreCheckAdapter: ICloudAdapter {
    let categories: Set<ICloudCategory>
    var items: [String: ICloudItem]
    var hangs = false
    var hangsOn: ICloudCategory?
    init(categories: Set<ICloudCategory>, items: [ICloudItem]) {
        self.categories = categories
        self.items = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })
    }
    convenience init(categories: Set<ICloudCategory>, items: [String: ICloudItem]) {
        self.init(categories: categories, items: Array(items.values))
    }
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        if hangs || hangsOn.map(enabled.contains) == true { try await Task.sleep(for: .seconds(30)) }
        return items.values.filter { enabled.contains($0.category) }.sorted { $0.key < $1.key }
    }
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        for item in deleted where enabled.contains(item.category) { self.items[item.key] = nil }
        for item in items where enabled.contains(item.category) { self.items[item.key] = item }
    }
}
