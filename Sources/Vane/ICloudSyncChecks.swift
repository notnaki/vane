import CloudKit
import Foundation
import Synchronization

/// Offline checks for the sync journal's bookkeeping: epochs of categories that are off,
/// forgetting History while it is off, re-baselining after a backup restore, Easels too
/// large to sync, and batched server lookups. No CloudKit account, network or window.
enum ICloudSyncChecks {
    /// Spins the run loop rather than blocking: the lookup hops to the main actor.
    static func check() -> [(String, Bool)] {
        let results = Mutex<[(String, Bool)]?>(nil)
        Task.detached {
            let found: [(String, Bool)]
            do { found = try await checks() } catch { found = [("icloud journal checks ran (\(error))", false)] }
            results.withLock { $0 = found }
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

        // Restore: the library goes back to a backup older than the journal's baseline.
        let enabled: Set<ICloudCategory> = [.bookmarks]
        let local = try ICloudJournal(directory: root.appendingPathComponent("restore"), deviceID: "local")
        let other = try ICloudJournal(directory: root.appendingPathComponent("other"), deviceID: "other")
        let old = item(.bookmarks, "old", "v1"), newer = item(.bookmarks, "newer", "v1"), gone = item(.bookmarks, "gone", "v1")
        let fresh = item(.bookmarks, "fresh", "v1")
        let space = ICloudDeletionFence(kind: .space, profileID: profile, id: UUID().uuidString)
        try await local.observeAncestorInventory([space])
        try await local.capture([old, gone], enabled: enabled)
        let first = await local.pending(enabled: enabled)
        try await local.acknowledge(first)
        // The backup is taken here. Afterwards: `old` edited, `newer` added, `gone` deleted.
        let edited = item(.bookmarks, "old", "v2")
        try await local.capture([edited, newer], enabled: enabled)
        let second = await local.pending(enabled: enabled)
        try await local.acknowledge(second)
        try await other.merge(first + second)
        // Restored: the backup's `old` (v1) and `gone`, no `newer`, and `fresh`, never synced.
        try await local.markRestored()
        try await local.observeAncestorInventory([])
        let fences = await local.deletionFences()
        result.append(("a Space the restored backup lacks is not fenced", fences.isEmpty))
        try await local.capture([old, gone, fresh], enabled: enabled)
        let restoredSent = await local.pending(enabled: enabled), restoredDeleted = await local.deleted(enabled: enabled)
        let restorePending = await local.rebaselinePending
        result.append(("restoring an older library records no deletion or edit",
            restoredDeleted.isEmpty && restoredSent.allSatisfy { $0.deletion == nil }
                && !restoredSent.contains { $0.key == old.key || $0.key == newer.key }))
        result.append(("…uploads what the backup has and iCloud lacks",
            restoredSent.map(\.key).sorted() == [fresh.key, gone.key].sorted()))
        result.append(("…and re-baselines once, at that capture",
            !restorePending.contains(.bookmarks) && restorePending.contains(.history)))
        // The apply brings iCloud's state in: `old` v2 and `newer`.
        try await local.markApplied([edited, newer, gone, fresh], enabled: enabled)
        let merged = await local.items(enabled: enabled), stillSent = await local.pending(enabled: enabled)
        result.append(("iCloud's newer versions merge in and are not reverted",
            merged.map(\.key).sorted() == [edited, newer, gone, fresh].map(\.key).sorted() && merged.contains(edited)
                && stillSent.map(\.key).sorted() == [fresh.key, gone.key].sorted()))
        try await local.acknowledge(stillSent)
        try await other.merge(stillSent)
        let elsewhere = await other.items(enabled: enabled).map(\.key).sorted(), lost = await other.deleted(enabled: enabled)
        result.append(("another Mac gets the restored entities and loses nothing",
            elsewhere == [edited, newer, gone, fresh].map(\.key).sorted() && lost.isEmpty))
        let edit = item(.bookmarks, "old", "v3")
        try await local.capture([edit, newer, gone, fresh], enabled: enabled)
        let editSent = await local.pending(enabled: enabled)
        result.append(("an edit after the restore is sent",
            editSent.map(\.key) == [old.key] && editSent.first?.deletion == nil && editSent.first?.item == edit))
        try await local.acknowledge(editSent)
        try await local.capture([edit, gone, fresh], enabled: enabled)
        let deleteSent = await local.pending(enabled: enabled)
        result.append(("a deletion after the restore is sent", deleteSent.map(\.key) == [newer.key] && deleteSent.first?.deletion != nil))
        try await local.acknowledge(deleteSent)
        try await other.merge(editSent + deleteSent)
        try await other.markApplied(await other.items(enabled: enabled), enabled: enabled)
        try await other.capture([edit, gone], enabled: enabled)
        try await local.merge(await other.pending(enabled: enabled))
        let remoteDeleted = await local.deleted(enabled: enabled).map(\.key)
        try await local.markApplied([edit, gone], enabled: enabled)   // the adapter removed `fresh`
        try await local.capture([edit, gone], enabled: enabled)
        let afterRemote = await local.items(enabled: enabled).map(\.key).sorted(), remoteSent = await local.pending(enabled: enabled)
        result.append(("a deletion from another Mac after the restore applies",
            remoteDeleted.contains(fresh.key) && afterRemote == [edit, gone].map(\.key).sorted()
                && !remoteSent.contains { $0.key == fresh.key && $0.deletion == nil }))

        // A category that was off during the restore is re-baselined when it is turned on.
        let off = try ICloudJournal(directory: root.appendingPathComponent("off"), deviceID: "local")
        let saved = item(.readingQueue, "article", "v1")
        try await off.capture([saved], enabled: [.readingQueue])
        try await off.acknowledge(await off.pending(enabled: [.readingQueue]))
        try await off.markRestored()
        try await off.capture([], enabled: [.bookmarks])
        let waiting = await off.rebaselinePending
        try await off.capture([], enabled: [.readingQueue])
        let offPending = await off.pending(enabled: [.readingQueue]), offRestore = await off.rebaselinePending
        result.append(("a category off during the restore is re-baselined when turned on",
            waiting.contains(.readingQueue) && !waiting.contains(.bookmarks) && offPending.isEmpty && !offRestore.contains(.readingQueue)))
        try await off.markApplied([saved], enabled: [.readingQueue])   // iCloud's copy came back
        try await off.capture([], enabled: [.readingQueue])
        let offDeletion = await off.pending(enabled: [.readingQueue])
        result.append(("…once: a later deletion there is sent", offDeletion.map(\.key) == [saved.key] && offDeletion.first?.deletion != nil))

        // A restore over an oversized extension captured before the size check: it still drops.
        let stuck = try ICloudJournal(directory: root.appendingPathComponent("stuck"), deviceID: "local")
        let extensionID = profile.uuidString.lowercased() + "/big"
        let big = ICloudItem(category: .extensions, id: extensionID, profileID: profile, parentID: nil,
                             fields: ["resources": Data(count: 25 * 1024 * 1024)])
        try await stuck.bindAccount("account", allowMerge: false)
        try await stuck.setEngineState(Data([1]))
        try await stuck.capture([big], enabled: [.extensions])
        try await stuck.markRestored()
        try await stuck.capture([.unsyncable(category: .extensions, id: extensionID, profileID: profile)], enabled: [.extensions])
        let stuckPending = await stuck.pending(enabled: [.extensions]), stuckDeleted = await stuck.deleted(enabled: [.extensions])
        let stuckState = await stuck.engineState, stuckRefetches = await stuck.refetches
        result.append(("after a restore, an oversized pending extension still drops",
            stuckPending.isEmpty && stuckDeleted.isEmpty && stuckState == nil && stuckRefetches == 1))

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
