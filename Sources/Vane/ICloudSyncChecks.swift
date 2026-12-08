import CloudKit
import Foundation
import Synchronization

/// Offline checks for the sync journal's bookkeeping: epochs of categories that are off,
/// forgetting History while it is off, rebinding after a backup restore, Easels too large
/// to sync, and batched server lookups. No CloudKit account, network or window.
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

        // History turned off, then cleared: the journal forgets it and sends nothing.
        let history = try ICloudJournal(directory: root.appendingPathComponent("history"), deviceID: "local")
        let visit = item(.history, "visit", "https://visited.example"), mark = item(.bookmarks, "mark", "https://kept.example")
        try await history.capture([visit, mark], enabled: [.history, .bookmarks])
        try await history.acknowledge(await history.pending(enabled: [.history, .bookmarks]))
        try await history.capture([visit, mark], enabled: [.history, .bookmarks])   // unsent edit stays pending
        try await history.forget([.history])
        let all = Set(ICloudCategory.allCases)
        let historyLeft = await history.items(enabled: [.history]) + history.deleted(enabled: [.history])
        let historyBase = await history.baseline(.history), historyPending = await history.pending(enabled: all)
        let bookmarks = await history.items(enabled: [.bookmarks])
        result.append(("forgetting History leaves no visit, pending upload or baseline behind",
            historyLeft.isEmpty && historyBase.isEmpty && !historyPending.contains { $0.category == .history }))
        result.append(("…and leaves other categories alone", bookmarks == [mark]))
        try await history.capture([mark], enabled: [.bookmarks])
        let afterwards = await history.deleted(enabled: all)
        result.append(("…and records no deletion for the visits", afterwards.isEmpty))
        let file = root.appendingPathComponent("history").appendingPathComponent("icloud-journal.json")
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(20))
        try await history.forget([.history])
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        result.append(("forgetting what is already gone writes nothing", before == after))

        // Restore: the library goes back to a backup older than the journal's baseline.
        let enabled: Set<ICloudCategory> = [.bookmarks]
        let local = try ICloudJournal(directory: root.appendingPathComponent("restore"), deviceID: "local")
        let other = try ICloudJournal(directory: root.appendingPathComponent("other"), deviceID: "other")
        let old = item(.bookmarks, "old", "v1"), newer = item(.bookmarks, "newer", "v1"), gone = item(.bookmarks, "gone", "v1")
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
        // Restored: the backup's `old` (v1) and `gone`, no `newer`.
        try await local.rebindAfterRestore()
        try await local.capture([old, gone], enabled: enabled)
        let quiet = await local.pending(enabled: enabled)
        result.append(("a restored older library records no deletion or edit", quiet.isEmpty))
        try await local.observeAncestorInventory([])
        let fences = await local.deletionFences()
        result.append(("…and a Space the backup lacks is not fenced", fences.isEmpty))
        // The apply brings iCloud's state in; `gone` stays (the controller skips its deletion).
        try await local.markApplied([edited, newer, gone], enabled: enabled)
        let sent = await local.pending(enabled: enabled)
        let live = await local.items(enabled: enabled).map(\.key).sorted()
        let rebinding = await local.rebinding
        result.append(("the merged library keeps everything, and only the restored deletion is undone",
            sent.map(\.key) == [gone.key] && sent.first?.deletion == nil && live == [edited, gone, newer].map(\.key).sorted()
                && !rebinding.contains(.bookmarks) && rebinding.contains(.history)))
        try await other.merge(sent)
        let elsewhere = await other.items(enabled: enabled).map(\.key).sorted(), lost = await other.deleted(enabled: enabled)
        result.append(("another Mac gets the restored entity back and loses nothing",
            elsewhere == [edited, gone, newer].map(\.key).sorted() && lost.isEmpty))
        try await local.capture([edited, newer], enabled: enabled)
        let deletion = await local.pending(enabled: enabled)
        result.append(("after rebinding, a real deletion is sent again", deletion.map(\.key) == [gone.key] && deletion.first?.deletion != nil))

        // A category that was off during the restore rebinds when it is turned on.
        let off = try ICloudJournal(directory: root.appendingPathComponent("off"), deviceID: "local")
        let saved = item(.readingQueue, "article", "v1")
        try await off.capture([saved], enabled: [.readingQueue])
        try await off.acknowledge(await off.pending(enabled: [.readingQueue]))
        try await off.rebindAfterRestore()
        try await off.markApplied([], enabled: [.bookmarks])
        try await off.capture([], enabled: [.readingQueue])
        let offPending = await off.pending(enabled: [.readingQueue]), offRebinding = await off.rebinding
        result.append(("a category off during the restore still rebinds later",
            offPending.isEmpty && offRebinding.contains(.readingQueue) && !offRebinding.contains(.bookmarks)))

        // An Easel too large to sync: capture stands the journal's copy in for it.
        let easels = try ICloudJournal(directory: root.appendingPathComponent("easels"), deviceID: "local")
        let board = item(.easels, profile.uuidString.lowercased() + "/" + UUID().uuidString.lowercased(), "small")
        try await easels.capture([board], enabled: [.easels])
        try await easels.acknowledge(await easels.pending(enabled: [.easels]))
        let standIn = await easels.baseline(.easels)[board.key]
        try await easels.capture(standIn.map { [$0] } ?? [], enabled: [.easels])
        let easelPending = await easels.pending(enabled: [.easels]), easelDeleted = await easels.deleted(enabled: [.easels])
        result.append(("an Easel grown too large is neither sent nor deleted", standIn == board && easelPending.isEmpty && easelDeleted.isEmpty))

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
