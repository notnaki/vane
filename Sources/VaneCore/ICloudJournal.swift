import CloudKit
import Foundation
import Synchronization

/// The journal is independent of MainActor and owns every disk operation. An atomic
/// checkpoint precedes acknowledgement or publication to callers.
public actor ICloudJournal {
    private struct State: Codable, Equatable {
        var schema = 3
        var deviceID: String
        var accountID: String?
        var counter: UInt64 = 0
        var records: [String: ICloudRecord] = [:]
        var baseline: [String: ICloudItem] = [:]
        var pending: Set<String> = []
        var engineState: Data?
        var epochs: [ICloudCategory: String] = [:]
        var ancestorInventory: [ICloudDeletionFence]?
        var observedAbsences: Set<String>?
        /// Bumped whenever the engine state is dropped to fetch every record again.
        var refetches: Int?
        /// Set by a Mac after a backup restore (`noteRestore`): every identity it restored,
        /// by category. Each category's next exchange consumes its entry
        /// (`reassertRestored`). iOS never sets it and reads it as absent.
        var restored: [ICloudCategory: Set<String>]?
        /// When that restore was made, by this Mac's clock: a change iCloud received after
        /// it (`merge`) was made since, and is not undone.
        var restoredAt: Date?
        /// Categories an exchange with this account has been applied here for. Until then this
        /// device is new to one, and gives way to what iCloud holds. Nil in the journal of a
        /// version from before this.
        var joinedCategories: Set<ICloudCategory>? = []
        /// Profiles this device had before it joined that another one had already deleted.
        /// Joining must not erase them, so they stay here and never sync.
        var kept: Set<UUID>?
        /// Exchanges that brought edits made under this device's identity that it never made.
        var clashes: Int?
    }
    /// The engine's token, which changes with every exchange. In a file of its own, or each
    /// exchange would write every record again.
    private struct Token: Codable, Equatable {
        var account: String?
        var refetches: Int
        var state: Data
        init?(_ from: State) {
            guard let state = from.engineState else { return nil }
            account = from.accountID; refetches = from.refetches ?? 0; self.state = state
        }
    }
    private let file: URL
    private let tokenFile: URL
    /// The journal on disk is from a version that kept the token in it.
    private var holdsToken = false
    private var state: State
    /// What this launch has captured. An update that reads new fields starts with a launch, so
    /// only the first capture can bring one an earlier version did not know.
    private var hasRead: Set<ICloudCategory> = []
    /// Changes with everything saved but the engine's token.
    public private(set) var revision = UUID()
    public var joined: Bool { state.joinedCategories?.isEmpty == false }
    public func joining(_ enabled: Set<ICloudCategory>) -> Set<ICloudCategory> {
        enabled.filter { !$0.isSecret }.subtracting(state.joinedCategories ?? [])
    }
    public var kept: Set<UUID> { state.kept ?? [] }
    /// Another device writes under this one's identity: a disk copied to a second Mac, both in
    /// use. Once could be this device's own past, after its disk was restored from a backup.
    public var sharesDevice: Bool { (state.clashes ?? 0) > 1 }
    public var deviceID: String { state.deviceID }
    public var accountID: String? { state.accountID }
    public var engineState: Data? { state.engineState }
    public var refetches: Int { state.refetches ?? 0 }
    public var epochs: [ICloudCategory: String] { state.epochs }
    public var restored: [ICloudCategory: Set<String>]? { state.restored }
    /// Leeway between this Mac's clock and iCloud's: a change iCloud received this long
    /// before the restore already counts as made after it.
    public static let restoreTolerance: TimeInterval = 5 * 60
    public static func file(in directory: URL) -> URL { directory.appendingPathComponent("icloud-journal.json") }

    /// Written empty by a committed backup restore; then holds the restored library's
    /// identities (`ICloudController.recordRestoredLibrary`), and goes once `noteRestore`
    /// has them.
    public static func restoreMarker(in directory: URL) -> URL { directory.appendingPathComponent("icloud-restored") }

    /// What this device lost without anyone deleting it: a profile a line and the categories whose
    /// file was gone or could not be read, its Spaces' when none is named. Until `noteLost` has them.
    public static func lostMarker(in directory: URL) -> URL { directory.appendingPathComponent("icloud-lost-spaces") }
    public static let inSpaces: Set<ICloudCategory> = [.spaces, .pinnedTabs, .sidebarFolders]
    public static func lost(in directory: URL) throws -> [UUID: Set<ICloudCategory>] {
        let marker = lostMarker(in: directory)
        guard FileManager.default.fileExists(atPath: marker.path) else { return [:] }
        var lost: [UUID: Set<ICloudCategory>] = [:]
        for line in try String(contentsOf: marker, encoding: .utf8).split(separator: "\n") {
            let words: [String] = line.split(separator: " ").map { String($0) }
            guard let first = words.first, let profile = UUID(uuidString: first) else { continue }
            let named = Set(words.dropFirst().compactMap { ICloudCategory(rawValue: $0) })
            lost[profile, default: []].formUnion(words.count == 1 ? inSpaces : named)
        }
        return lost
    }
    /// Without a journal iCloud was never on, and there is nothing to say.
    public static func markLost(_ more: [UUID: Set<ICloudCategory>], in directory: URL) throws {
        guard FileManager.default.fileExists(atPath: file(in: directory).path) else { return }
        let known = try lost(in: directory)
        let all = known.merging(more) { $0.union($1) }.filter { !$0.value.isEmpty }
        guard all != known else { return }
        let lines: [String] = all.map { profile, categories in
            ([profile.uuidString] + categories.map(\.rawValue).sorted()).joined(separator: " ")
        }
        try Data(lines.sorted().joined(separator: "\n").utf8).write(to: lostMarker(in: directory), options: .atomic)
    }

    public init(directory: URL, deviceID: String = UUID().uuidString) throws {
        file = Self.file(in: directory)
        tokenFile = directory.appendingPathComponent("icloud-journal-token.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard (attributes[.size] as? NSNumber)?.intValue ?? .max <= 512 * 1024 * 1024 else { throw ICloudFailure.limitExceeded }
            var saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            if saved.schema == 1 {
                let old = saved.records
                saved.records = Dictionary(old.values.map { ($0.key, $0) }, uniquingKeysWith: ICloudRecord.merged)
                saved.baseline = Dictionary(saved.baseline.values.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                saved.pending = Set(saved.pending.compactMap { old[$0]?.key })
                saved.schema = 2
            }
            if saved.schema == 2 { saved.schema = 3 }
            guard saved.schema == 3 else { throw ICloudFailure.unsupportedSchema }
            guard saved.counter <= ICloudVersion.maximumCounter else { throw ICloudFailure.clockExhausted }
            for record in saved.records.values { try record.validate() }
            // Journals from before tombstones dropped their content shed it on open.
            saved.records = saved.records.mapValues { $0.compacted() }
            holdsToken = saved.engineState != nil
            if !holdsToken, let data = try? Data(contentsOf: tokenFile), let token = try? JSONDecoder().decode(Token.self, from: data),
               token.account == saved.accountID, token.refetches == saved.refetches ?? 0 { saved.engineState = token.state }
            // An epoch is written at the end of a category's exchange.
            if saved.joinedCategories == nil {
                saved.joinedCategories = Set(saved.epochs.keys)
                // That version dropped History's records when it was turned off but kept the token
                // past them (`refetch`), so turned on again it never got them back.
                if saved.epochs[.history] != nil, !saved.records.values.contains(where: { $0.category == .history && $0.deletion == nil }) {
                    saved.engineState = nil; saved.refetches = (saved.refetches ?? 0) + 1
                    saved.joinedCategories?.remove(.history)
                }
            }
            state = saved
        } else { state = State(deviceID: deviceID) }
    }

    /// Only what changed is written: a sync with nothing new comes here ten times.
    private func save(_ next: State) throws {
        do {
            func write(_ data: Data, to file: URL) throws {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            var records = next, written = state
            records.engineState = nil; written.engineState = nil
            if records != written || holdsToken || !FileManager.default.fileExists(atPath: file.path) {
                let data = try JSONEncoder().encode(records)
                guard data.count <= 512 * 1024 * 1024 else { throw ICloudFailure.limitExceeded }
                try write(data, to: file)
                revision = UUID()
            }
            // After the records: a lost token only fetches again, one that is ahead of them loses changes.
            let token = Token(next)
            if token != Token(state) || holdsToken {
                if let token { try write(JSONEncoder().encode(token), to: tokenFile) }
                else if FileManager.default.fileExists(atPath: tokenFile.path) { try FileManager.default.removeItem(at: tokenFile) }
            }
            holdsToken = false
            state = next
        } catch let error as ICloudFailure { throw error }
        catch { throw ICloudFailure.storage("Vane could not save pending iCloud changes. Your local library has been kept.") }
    }

    private func advance(_ next: inout State) throws {
        let (counter, overflow) = next.counter.addingReportingOverflow(1)
        guard !overflow, counter <= ICloudVersion.maximumCounter else { throw ICloudFailure.clockExhausted }
        next.counter = counter
    }

    /// A new identity for this device. The rows only it writes are filed under the old one,
    /// which another device now has: they are no longer this one's to delete.
    public func adopt(device: String) throws {
        let own: Set<ICloudCategory> = [.openTabs, .recentlyClosedTabs, .downloadHistory]
        var next = state
        next.deviceID = device; next.clashes = nil
        next.baseline = next.baseline.filter { !own.contains($0.value.category) }
        next.pending = next.pending.filter { next.records[$0].map { !own.contains($0.category) } ?? false }
        try save(next)
    }

    public func checkpoint() throws { try save(state) }
    public func setEngineState(_ data: Data) throws { var next = state; next.engineState = data; try save(next) }
    /// `refetches` as read with the engine state the exchange began from: a newer drop wins.
    public func setEngineState(_ data: Data, expectedAccount: String, refetches: Int) throws {
        guard state.accountID == ICloudIdentity.digest(expectedAccount) else { throw ICloudFailure.accountChanged }
        guard self.refetches == refetches else { return }
        try setEngineState(data)
    }
    /// An exchange reports epochs only for the categories it synced. A disabled category
    /// keeps the one it last synced, so turning it back on still notices that another Mac
    /// removed its iCloud data in the meantime.
    public func setEpochs(_ epochs: [ICloudCategory: String]) throws {
        var next = state
        next.epochs.merge(epochs) { _, new in new }
        guard next.epochs != state.epochs else { return }
        try save(next)
    }

    /// Drops the live copies of `categories` from the journal: their records, pending
    /// uploads, baselines and observed absences. For a category that stopped syncing: no
    /// visited URL lingers after History is turned off and cleared, and nothing is recorded
    /// as deleted, so nothing new is sent. Tombstones stay, pending ones still pending, so a
    /// clear made just before turning History off reaches other Macs once it is back on.
    /// They keep no content: History's tombstones hold only their identity, a random sync id
    /// (`deletionNeedsOnlyIdentity`), and any other category's lose their fields here.
    /// A restore's claim on them (`restored`) stays: it holds only identities, for History
    /// random sync ids, and once the category is back on its first exchange puts the backup
    /// back over deletions made before the restore, while one made after it still wins.
    public func forget(_ categories: Set<ICloudCategory>) throws {
        // Runs before every sync while History is off: a cheap scan when there is nothing to drop.
        let records = state.records
        guard records.values.contains(where: { categories.contains($0.category) && ($0.deletion == nil || !$0.fields.isEmpty) })
            || state.baseline.values.contains(where: { categories.contains($0.category) })
            || state.observedAbsences?.contains(where: { records[$0].map { categories.contains($0.category) } ?? false }) == true
        else { return }
        var next = state
        Self.refetch(dropping: categories, in: &next)
        next.records = next.records.compactMapValues { record in
            guard categories.contains(record.category) else { return record }
            guard record.deletion != nil else { return nil }
            var tombstone = record
            tombstone.fields = [:]
            return tombstone
        }
        next.baseline = next.baseline.filter { !categories.contains($0.value.category) }
        next.pending = next.pending.filter { next.records[$0] != nil }
        next.observedAbsences = next.observedAbsences?.filter { records[$0].map { !categories.contains($0.category) } ?? true }
        // On again, it takes in what is there before it sends: what is here is mostly the same,
        // and all of it sent over itself is more than one exchange can move for a long history.
        next.joinedCategories?.subtract(categories)
        try save(next)
    }

    /// The change token is past the records about to go, so without this they would never
    /// come back once the category is on again: everything is fetched once more.
    private static func refetch(dropping categories: Set<ICloudCategory>, in next: inout State) {
        guard next.records.values.contains(where: { categories.contains($0.category) && $0.deletion == nil }) else { return }
        next.engineState = nil; next.refetches = (next.refetches ?? 0) + 1
    }

    /// Whether binding `account` would reset this journal for a different account.
    public func resets(for account: String) -> Bool {
        state.accountID != nil && state.accountID != ICloudIdentity.digest(account)
    }

    /// True when the journal reset for a different account.
    @discardableResult
    public func bindAccount(_ account: String, allowMerge: Bool) throws -> Bool {
        guard !account.isEmpty else { throw ICloudFailure.unavailable("Sign in to iCloud to start syncing.") }
        let identity = ICloudIdentity.digest(account)
        guard state.accountID != identity else { return false }
        if state.accountID != nil {
            guard allowMerge else { throw ICloudFailure.accountChanged }
            // Keep the previous account's unsent work recoverable, never replay it to
            // the new account. Fresh capture requires deliberate account consent.
            let archive = file.deletingLastPathComponent().appendingPathComponent("icloud-account-" + UUID().uuidString + ".json")
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.copyItem(at: file, to: archive) }
            var next = State(deviceID: state.deviceID)
            next.accountID = identity
            try save(next)
            return true
        } else { var next = state; next.accountID = identity; try save(next); return false }
    }

    /// A backup restore replaced the library under this journal, whose baseline still
    /// describes the newer one. For each of `categories`, `restored` holds every identity
    /// of the library as restored, read before anything could change it; a category
    /// missing from it could not be read. `kept` holds baseline identities whose local
    /// copy the restore left as it was, and `inventory` the restored profiles and Spaces,
    /// nil if unread.
    ///
    /// Any other baseline entry in those categories was made after the backup, or deleted
    /// by it, so it leaves the baseline now: its absence never uploads as a deletion, on or
    /// off, however late the category is turned on. Restored identities keep theirs, so an
    /// older restored version uploads as an edit, and edits and deletions made after the
    /// restore upload normally. In an unread category nothing keeps one: nothing is deleted
    /// elsewhere, at the cost of a deletion made here before the next sync. Each category's
    /// next exchange then puts back what iCloud changed or deleted before `at`, the time of
    /// the restore (`reassertRestored`).
    public func noteRestore(_ categories: Set<ICloudCategory>, restored: [ICloudCategory: Set<String>],
                     keeping kept: Set<String> = [], inventory: [ICloudDeletionFence]?, at: Date = Date()) throws {
        if let inventory { for item in inventory { try item.validate() } }
        var next = state
        next.baseline = next.baseline.filter { key, item in
            !categories.contains(item.category) || restored[item.category]?.contains(key) == true || kept.contains(key)
        }
        // An earlier restore's identities went with its library.
        let sets = restored.filter { categories.contains($0.key) && !$0.value.isEmpty }
        next.restored = sets.isEmpty ? nil : sets
        next.restoredAt = sets.isEmpty ? nil : at
        // The saved Space list is the newer library's too: a Space created after the backup
        // would read as deleted and fence everything inside it. The restored list takes its
        // place, so a restored Space deleted later is still fenced; with none, nothing is.
        next.ancestorInventory = inventory
        try save(next)
    }

    /// The file that held these categories of these profiles could not be read or is gone, so this
    /// device started it over. What it knew of them leaves the baseline: missing here is not
    /// deleted, and iCloud's copies come back. Everything else keeps its baseline, so nothing
    /// older here is sent again. `keep`: what the file never held, so that is not lost with it.
    public func noteLost(_ lost: [UUID: Set<ICloudCategory>], keeping keep: @Sendable (ICloudItem) -> Bool = { _ in false }) throws {
        func isLost(_ profile: UUID?, _ category: ICloudCategory) -> Bool { profile.flatMap { lost[$0] }?.contains(category) == true }
        var next = state
        next.baseline = next.baseline.filter { !isLost($0.value.profileID, $0.value.category) || keep($0.value) }
        next.ancestorInventory?.removeAll { isLost($0.profileID, $0.kind == .profile ? .profiles : .spaces) }
        guard next != state else { return }
        try save(next)
    }

    /// The list of profiles was made again: one it does not have is missing, not deleted. What
    /// this device had open or downloaded in it is gone for the others to know.
    public func noteLost(besides listed: Set<UUID>) throws {
        let known = Set((state.ancestorInventory ?? []).map(\.profileID)).union(state.baseline.values.compactMap(\.profileID))
        let shared = Set(ICloudCategory.allCases).subtracting([.openTabs, .recentlyClosedTabs, .downloadHistory])
        try noteLost(Dictionary(uniqueKeysWithValues: known.subtracting(listed).map { ($0, shared) }))
    }

    /// The first exchange of each category after a backup restore, once its records are
    /// merged: the backup wins over whatever iCloud holds from before the restore, received
    /// just now or earlier. Each restored identity still present here (`local`, captured
    /// before the merge) is written again over its record, newer than every version this Mac
    /// has seen, so a deletion or an edit another Mac made before the restore is undone
    /// everywhere. One the user deleted here since the restore is not here, and stays
    /// deleted; one changed elsewhere since left the restored set as it arrived (`merge`).
    /// Profiles and Spaces cannot come back, nor anything inside them: their deletion is
    /// permanent in iCloud (`ICloudDeletionFence`).
    /// `complete: false` after a part of iCloud: the rest of the exchange still comes, and the
    /// backup wins over that too.
    public func reassertRestored(_ local: [ICloudItem], enabled: Set<ICloudCategory>, complete: Bool = true) throws {
        guard let restored = state.restored, restored.keys.contains(where: enabled.contains) else { return }
        let present = Dictionary(local.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var next = state
        let removed = next.records.values.filter { $0.deletion != nil && ($0.category == .profiles || $0.category == .spaces) }
        for (category, keys) in restored where enabled.contains(category) {
            for key in keys.sorted() {
                guard let item = present[key], !item.isUnsyncable, var record = next.records[key] else { continue }
                let deleted = record.deletion != nil
                if deleted, category == .profiles || category == .spaces || Self.isInside(record, removed) { continue }
                let changed = item.fields.filter { deleted || record.fields[$0.key]?.value != $0.value }
                guard deleted || !changed.isEmpty || record.parentID != item.parentID else { continue }
                try advance(&next)
                var vector = record.vector; vector[next.deviceID] = next.counter
                let version = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
                if deleted { record.fields = [:]; record.deletion = nil; record.birthVersion = version }
                if deleted || record.parentID != item.parentID { record.parentID = item.parentID; record.parentVersion = version }
                for (name, value) in changed { record.fields[name] = ICloudField(value: value, version: version) }
                next.records[key] = record; next.pending.insert(key)
                next.baseline[key] = item; next.observedAbsences?.remove(key)
            }
        }
        if complete { Self.dropRestored(Set(restored.keys).intersection(enabled), in: &next) }
        try save(next)
    }
    private static func dropRestored(_ categories: Set<ICloudCategory>, in next: inout State) {
        guard next.restored != nil else { return }
        next.restored = next.restored?.filter { !categories.contains($0.key) && !$0.value.isEmpty }
        if next.restored?.isEmpty == true { next.restored = nil; next.restoredAt = nil }
    }

    private func synced(_ items: [ICloudItem]) -> [ICloudItem] {
        guard let kept = state.kept else { return items }
        return items.filter { item in item.profileID.map { !kept.contains($0) } ?? true }
    }
    public func capture(_ items: [ICloudItem], enabled: Set<ICloudCategory>) throws {
        let items = synced(items)
        var captured: [String: ICloudItem] = [:]
        for item in items {
            try item.validate()
            guard enabled.contains(item.category) else { throw ICloudFailure.invalid("A disabled category attempted to upload data.") }
            guard captured.updateValue(item, forKey: item.key) == nil else { throw ICloudFailure.invalid("An iCloud category produced duplicate identities.") }
        }
        var next = state
        for item in items {
            if item.isUnsyncable {
                // Present but too large to sync: no change and, being captured, no deletion.
                // A copy captured before the size check and never sent cannot upload; drop it
                // quietly. A copy iCloud already holds stays, and is not pending, so not resent.
                if next.pending.contains(item.key), let record = next.records[item.key],
                   !ICloudCloudRecordPayload.fits(record) {
                    next.records.removeValue(forKey: item.key); next.pending.remove(item.key)
                    next.baseline.removeValue(forKey: item.key)
                    // The change token is past any smaller copy already in iCloud; fetch
                    // everything again so that copy merges back in.
                    // A refetch larger than one exchange comes in over several (`ICloudFetchBudget`).
                    next.engineState = nil; next.refetches = (next.refetches ?? 0) + 1
                }
                continue
            }
            let old = next.baseline[item.key]
            let recreating = next.records[item.key]?.deletion != nil
            // Only a version from before the global Space order deletes it, and only by
            // not knowing it. A Mac that holds one writes it again, even unchanged.
            let reviving = recreating && item.isSpaceOrder
            guard old != item || reviving else { continue }
            if recreating, !reviving {
                // A received tombstone alone is not permission to revive stale
                // native state. Require successful, durable observed absence and
                // subsequent new presence. Ancestor identities stay permanent.
                guard old == nil, next.observedAbsences?.contains(item.key) == true,
                      item.category != .profiles, item.category != .spaces else { continue }
            }
            var record = next.records[item.key] ?? ICloudRecord(category: item.category, id: item.id,
                profileID: item.profileID, parentID: item.parentID, fields: [:], deletion: nil)
            try advance(&next)
            var vector = record.vector
            vector[next.deviceID] = next.counter
            let version = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
            if recreating {
                record.fields = [:]; record.deletion = nil; record.birthVersion = version
                next.observedAbsences?.remove(item.key)
            }
            if record.parentID != item.parentID || recreating || next.records[item.key] == nil {
                record.parentID = item.parentID; record.parentVersion = version
            }
            for key in Set(item.fields.keys).union(old?.fields.keys ?? Dictionary<String, Data>().keys) {
                // A new incarnation starts with no fields, so it takes every one it has.
                guard !recreating else { record.fields[key] = ICloudField(value: item.fields[key], version: version); continue }
                let known = record.fields[key]?.value
                // What iCloud holds already is no edit: it came from there, and this device quit
                // before the sync that brought it was over. Sent as one, it would undo a later edit.
                guard old?.fields[key] != item.fields[key], known != item.fields[key] else { continue }
                // Nor is the value a field starts with here, the first time this version reads one
                // an earlier version did not know. Another device has set it: that one is applied.
                if let old, old.fields[key] == nil, known != nil, !hasRead.contains(item.category) { continue }
                record.fields[key] = ICloudField(value: item.fields[key], version: version)
            }
            if next.records[item.key] != record {
                next.records[item.key] = record
                next.pending.insert(item.key)
            }
            next.baseline[item.key] = item
            next.observedAbsences?.remove(item.key)
        }
        for (key, old) in next.baseline where enabled.contains(old.category) && captured[key] == nil {
            // Absence never deletes the global Space order. See `ICloudItem.isSpaceOrder`.
            guard !old.isSpaceOrder, var record = next.records[key], record.deletion == nil else { continue }
            try advance(&next)
            var vector = record.vector; vector[next.deviceID] = next.counter
            record.deletion = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
            next.records[key] = record.compacted(); next.pending.insert(key)
            next.baseline.removeValue(forKey: key)
            if next.observedAbsences == nil { next.observedAbsences = [] }
            next.observedAbsences?.insert(key)
        }
        // A pinned tab can change identity: a Space with no layout, as in a backup from
        // before layouts, gets one and new tab identities the first time pinned tabs sync.
        // A live record no longer here, in a Space and at a url a pin here has, is that pin,
        // and is retired rather than show twice on every device. Only before pinned tabs'
        // first exchange after a restore, which dropped their baseline: otherwise the baseline
        // tells an identity change from a duplicate pin merged here but not yet applied.
        if enabled.contains(.pinnedTabs), next.restored?[.pinnedTabs] != nil {
            func pin(_ item: ICloudItem) -> String? {
                guard let url = item.fields["url"].flatMap({ try? JSONDecoder().decode(String.self, from: $0) }) else { return nil }
                return "\(item.profileID?.uuidString ?? "")|\(item.parentID?.lowercased() ?? "")|\(url)"
            }
            let pins = Set(items.filter { $0.category == .pinnedTabs }.compactMap(pin))
            for (key, record) in next.records where record.category == .pinnedTabs && record.deletion == nil && captured[key] == nil {
                guard let twin = pin(record.item), pins.contains(twin) else { continue }
                try retire(key, in: &next)
            }
        }
        try retireDescendants(in: &next)
        // Extension tombstones keep their fields, so one whose package never fit a record
        // could never upload either. Removing an extension reads only its identity, here
        // and in older releases, so send that deletion without its content.
        for key in next.pending {
            guard var record = next.records[key], record.category == .extensions, record.deletion != nil,
                  !record.fields.isEmpty, !ICloudCloudRecordPayload.fits(record) else { continue }
            record.fields = [:]; next.records[key] = record
        }
        try save(next)
        hasRead.formUnion(enabled)
    }

    /// `modified`: when iCloud received each record, by key, where known. A restored
    /// identity changed there since the restore is no longer the backup's to put back.
    ///
    /// `joining`: the categories in their first exchange here (`joining(_:)`). This device's own
    /// values are then a new install's defaults, or were set without knowing the others', so
    /// iCloud's win.
    @discardableResult public func merge(_ incoming: [ICloudRecord], modified: [String: Date] = [:], joining: Set<ICloudCategory> = []) throws -> [ICloudRecord] {
        var next = state
        if let restoredAt = next.restoredAt {
            let since = restoredAt.addingTimeInterval(-Self.restoreTolerance)
            for remote in incoming where modified[remote.key].map({ $0 >= since }) == true {
                next.restored?[remote.category]?.remove(remote.key)
            }
            Self.dropRestored([], in: &next)
        }
        var changed: [ICloudRecord] = []
        if incoming.contains(where: { !joining.contains($0.category) && ($0.vector[state.deviceID] ?? 0) > state.counter }) { next.clashes = (next.clashes ?? 0) + 1 }
        for remote in incoming {
            try remote.validate()
            // Merging raises the local counter to the remote's; keep room for local edits.
            guard remote.vector.values.allSatisfy({ $0 <= ICloudVersion.maximumRemoteCounter }) else {
                throw ICloudFailure.invalid("An iCloud entity has an edit clock too close to exhaustion.")
            }
            let merged: ICloudRecord
            if let old = next.records[remote.key] {
                guard old.profileID == remote.profileID else { throw ICloudFailure.invalid("An iCloud entity changed profile ownership.") }
                if let copy = try Self.conflictCopy(old, remote), next.records[copy.key] == nil {
                    next.records[copy.key] = copy; next.pending.insert(copy.key); changed.append(copy)
                }
                let mine = try joining.contains(remote.category) ? yielding(old, to: remote, in: &next) : old
                merged = ICloudRecord.merged(mine, remote)
            } else { merged = remote.compacted() }
            if next.records[remote.key] != merged { changed.append(merged) }
            next.records[remote.key] = merged
            // Compared with the remote's compacted form: a tombstone that only lost its
            // content here is not a change to upload. An older Vane keeps the fields it
            // merges back in, and uploading the stripped copy would ping-pong with it.
            if merged != remote.compacted() { next.pending.insert(remote.key) }
            else if joining.contains(remote.category) { next.pending.remove(remote.key) }
            next.counter = max(next.counter, merged.vector.values.max() ?? 0)
        }
        try retireDescendants(in: &next)
        try save(next)
        return changed
    }

    /// `record` without the values that only this device has written and `remote` has too. A
    /// value nobody chose (`isUntouched`) is no reason to give one up: iCloud was turned on
    /// first on a new Mac, and this is the one that has been in use. Here this device's wins.
    private func yielding(_ record: ICloudRecord, to remote: ICloudRecord, in next: inout State) throws -> ICloudRecord {
        guard record.deletion == nil else { return record }
        // A document stays whole, or `merged` could choose what is left of it: the newer one
        // goes on, and `conflictCopy` keeps the other board.
        guard ![.easels, .offlineArticles].contains(record.category) else { return record }
        let device = next.deviceID
        func own(_ version: ICloudVersion?) -> Bool { version.map { $0.vector.keys.allSatisfy { $0 == device } } ?? false }
        var out = record
        if remote.deletion != nil {
            // Deleted elsewhere before this device joined: a page, site or extension, not this
            // device's own copy, which no other had. It stays, as something added since.
            guard record.item.isNamedByContent || record.category == .extensionSyncData,
                  record.vector.keys.allSatisfy({ $0 == device }) else { return record }
            next.counter = max(next.counter, remote.vector.values.max() ?? 0)
            try advance(&next)
            var vector = remote.vector; vector[device] = next.counter
            let version = ICloudVersion(vector: vector, writer: device, counter: next.counter)
            out.birthVersion = version; out.parentVersion = version
            out.fields = out.fields.mapValues { ICloudField(value: $0.value, version: version) }
            return out
        }
        for key in remote.fields.keys where own(out.fields[key]?.version) {
            guard remote.isUntouched(key), !record.isUntouched(key) else { out.fields[key] = nil; continue }
            next.counter = max(next.counter, remote.vector.values.max() ?? 0)
            try advance(&next)
            var vector = remote.vector; vector[device] = next.counter
            out.fields[key]?.version = ICloudVersion(vector: vector, writer: device, counter: next.counter)
        }
        if remote.parentVersion != nil, own(out.parentVersion) { out.parentVersion = nil }
        return out
    }

    /// `joined: false` after a part of iCloud: the categories still only take in, next round too.
    public func markApplied(_ items: [ICloudItem], enabled: Set<ICloudCategory>, joined: Bool = true) throws {
        let items = synced(items)
        var next = state
        if joined { next.joinedCategories = (next.joinedCategories ?? []).union(enabled) }
        let observedBeforeApply = state.baseline
        next.baseline = next.baseline.filter { !enabled.contains($0.value.category) }
        for item in items where enabled.contains(item.category) {
            if item.isUnsyncable {
                if let record = next.records[item.key], record.deletion != nil {
                    // Deleted elsewhere while this Mac kept its large copy: no baseline, so a
                    // later small version is new presence that revives the record, and other
                    // Macs get it back (an extension disabled). Deliberate: the alternative
                    // deletes the only full copy here.
                    if next.observedAbsences == nil { next.observedAbsences = [] }
                    next.observedAbsences?.insert(item.key)
                // The baseline from before apply, not the merged record: a later change here
                // then writes only the fields this Mac changed, never reverting remote edits
                // it could not apply to its large copy.
                } else if let old = observedBeforeApply[item.key] { next.baseline[item.key] = old }
                // With no baseline, the live record stands in for it, whatever its size, so
                // removing the large copy here deletes the record rather than letting import
                // reinstall it.
                else if let record = next.records[item.key] { next.baseline[item.key] = record.item }
                continue
            }
            try item.validate()
            // Deleted, not here before the apply, and here after it: added again while it ran.
            // Without a baseline the next capture sends it, rather than the next apply delete it.
            if next.records[item.key]?.deletion != nil, observedBeforeApply[item.key] == nil,
               state.observedAbsences?.contains(item.key) == true { continue }
            // Readback may include genuine user edits/new entities made while an
            // asynchronous import was queued. They become local revisions rather
            // than being accepted as an unjournaled baseline.
            var record = next.records[item.key] ?? ICloudRecord(category: item.category, id: item.id,
                profileID: item.profileID, parentID: item.parentID, fields: [:], deletion: nil)
            let was = record.item
            // A field that was not here before the apply either is one this version does not
            // know, not one cleared here.
            let edited = was == item ? [] : Set(was.fields.keys).union(item.fields.keys).filter { key in
                was.fields[key] != item.fields[key] && (item.fields[key] != nil || observedBeforeApply[item.key]?.fields[key] != nil)
            }
            if record.deletion == nil && (!edited.isEmpty || record.parentID != item.parentID) {
                try advance(&next)
                var vector = record.vector; vector[next.deviceID] = next.counter
                let version = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
                for key in edited { record.fields[key] = ICloudField(value: item.fields[key], version: version) }
                if record.parentID != item.parentID { record.parentID = item.parentID; record.parentVersion = version }
                next.records[item.key] = record; next.pending.insert(item.key)
            }
            next.baseline[item.key] = item
            next.observedAbsences?.remove(item.key)
        }
        let readback = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for (key, original) in observedBeforeApply where enabled.contains(original.category) && readback[key] == nil
            && !original.isSpaceOrder {
            // Absence is a deletion only when this Mac actually observed the entity
            // immediately before apply. Unknown incoming/placeholder omissions are
            // never evidence of a local deletion.
            try retire(key, in: &next)
        }
        for (key, record) in next.records where enabled.contains(.bookmarks) && record.category == .bookmarks
            && record.deletion == nil && readback[key] == nil {
            guard let url = record.item.fields["url"], items.contains(where: {
                $0.category == .bookmarks && $0.profileID == record.profileID && $0.fields["url"] == url
            }) else { continue }
            try retire(key, in: &next)
        }
        // Likewise a visit whose twin, the same visit (url and time) under another identity,
        // took its place: the Mac's store keeps one row and settles on the lower identity, so
        // the other is retired rather than show twice on every device.
        let unread = !enabled.contains(.history) ? [:] : next.records.filter {
            $0.value.category == .history && $0.value.deletion == nil && readback[$0.key] == nil
        }
        if !unread.isEmpty {
            func visit(_ item: ICloudItem) -> String? {
                guard let url = item.fields["url"].flatMap({ try? JSONDecoder().decode(String.self, from: $0) }),
                      let at = item.fields["at"].flatMap({ try? JSONDecoder().decode(Double.self, from: $0) }) else { return nil }
                return "\(item.profileID?.uuidString ?? "")|\(at)|\(url)"
            }
            let visits = Set(items.filter { $0.category == .history }.compactMap(visit))
            for (key, record) in unread {
                guard let twin = visit(record.item), visits.contains(twin) else { continue }
                try retire(key, in: &next)
            }
        }
        try retireDescendants(in: &next)
        if next.observedAbsences == nil { next.observedAbsences = [] }
        for (key, record) in next.records where enabled.contains(record.category) && record.deletion != nil && readback[key] == nil {
            next.observedAbsences?.insert(key)
        }
        try save(next)
    }

    public func deletionFences() -> [ICloudDeletionFence] {
        state.records.values.compactMap { record in
            guard record.deletion != nil, let profile = record.profileID else { return nil }
            if record.category == .profiles { return ICloudDeletionFence(kind: .profile, profileID: profile, id: record.id) }
            if record.category == .spaces { return ICloudDeletionFence(kind: .space, profileID: profile, id: record.id) }
            return nil
        }.sorted { $0.key < $1.key }
    }
    public func mergeFences(_ fences: [ICloudDeletionFence], joining: Bool = false) throws {
        var next = state
        for fence in fences { try addFence(fence, to: &next) }
        // Every Mac's first profile has the same identity. One deleted elsewhere, long ago,
        // must not take a new Mac's with it: its history and passwords are nowhere else.
        let here = Set((next.ancestorInventory ?? []).filter { $0.kind == .profile }.map(\.profileID))
        let kept = here.intersection(fences.filter { $0.kind == .profile }.map(\.profileID))
        if joining, !kept.isEmpty {
            next.kept = (next.kept ?? []).union(kept)
            next.records = next.records.filter { key, record in
                record.category == .profiles || !(record.profileID.map(kept.contains) ?? false)
            }
            next.baseline = next.baseline.filter { key, item in !(item.profileID.map(kept.contains) ?? false) }
            next.pending = next.pending.filter { next.records[$0] != nil }
        }
        try retireDescendants(in: &next)
        try save(next)
    }
    public func observeAncestorInventory(_ inventory: [ICloudDeletionFence]) throws {
        for item in inventory { try item.validate() }
        var next = state
        if let previous = state.ancestorInventory {
            let present = Set(inventory.map(\.key))
            for missing in previous where !present.contains(missing.key) { try addFence(missing, to: &next) }
        }
        next.ancestorInventory = inventory
        try retireDescendants(in: &next)
        try save(next)
    }
    private func addFence(_ fence: ICloudDeletionFence, to next: inout State) throws {
        try fence.validate()
        let category: ICloudCategory = fence.kind == .profile ? .profiles : .spaces
        let id = UUID(uuidString: fence.id)!.uuidString
        let key = ICloudIdentity.recordKey(category: category, id: id, profileID: fence.profileID)
        if next.records[key]?.deletion != nil { return }
        var record = next.records[key] ?? ICloudRecord(category: category, id: id,
            profileID: fence.profileID, parentID: nil, fields: [:], deletion: nil)
        try advance(&next)
        var vector = record.vector; vector[next.deviceID] = next.counter
        record.deletion = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
        next.records[key] = record.compacted(); next.baseline.removeValue(forKey: key)
    }

    private func retire(_ key: String, in next: inout State) throws {
        guard var record = next.records[key], record.deletion == nil else { return }
        try advance(&next)
        var vector = record.vector; vector[next.deviceID] = next.counter
        record.deletion = ICloudVersion(vector: vector, writer: next.deviceID, counter: next.counter)
        next.records[key] = record.compacted(); next.pending.insert(key); next.baseline.removeValue(forKey: key)
    }
    private func retireDescendants(in next: inout State) throws {
        let parents = next.records.values.filter { $0.deletion != nil && ($0.category == .profiles || $0.category == .spaces) }
        for record in Array(next.records.values) where record.deletion == nil && Self.isInside(record, parents) {
            try retire(record.key, in: &next)
        }
    }
    /// Whether `record` belongs to one of the deleted profiles or Spaces in `parents`.
    private static func isInside(_ record: ICloudRecord, _ parents: [ICloudRecord]) -> Bool {
        parents.contains { parent in
            if parent.category == .profiles { return record.category != .profiles && record.profileID == parent.profileID }
            guard record.category != .spaces, record.profileID == parent.profileID else { return false }
            if record.parentID?.lowercased() == parent.id.lowercased() { return true }
            guard let field = record.item.fields["spaceID"], let space = try? JSONDecoder().decode(UUID.self, from: field) else { return false }
            return space.uuidString.lowercased() == parent.id.lowercased()
        }
    }
    private static func conflictCopy(_ left: ICloudRecord, _ right: ICloudRecord) throws -> ICloudRecord? {
        guard left.category == .easels, left.deletion == nil, right.deletion == nil else { return nil }
        let concurrent = left.fields.contains { key, field in
            guard let other = right.fields[key], field.value != other.value else { return false }
            return !field.version.dominates(other.version) && !other.version.dominates(field.version)
        }
        guard concurrent else { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let loser = ICloudRecord.goesOn(left, over: right) ? right : left
        let identity = ICloudIdentity.uuid("easel-conflict:" + ICloudIdentity.digest(String(decoding: try encoder.encode(loser), as: UTF8.self)))
        var copy = loser
        copy.id = loser.profileID.map { $0.uuidString.lowercased() + "/" } ?? ""
        copy.id += identity.uuidString.lowercased()
        if var id = copy.fields["id"] { id.value = try encoder.encode(identity); copy.fields["id"] = id }
        return copy
    }
    public func pending(enabled: Set<ICloudCategory>) -> [ICloudRecord] {
        state.pending.compactMap { state.records[$0] }.filter { enabled.contains($0.category) }.sorted { $0.key < $1.key }
    }
    /// What an exchange sends: `pending`, less what a restore brought back until its
    /// category's first exchange has put it back (`reassertRestored`). Sent sooner, its
    /// merge with a deletion made elsewhere before the restore would save a copy iCloud
    /// dates after the restore; if the exchange then failed, the retry would take that
    /// copy for a change made since, and the restored item would be deleted everywhere.
    /// Held back, it stays pending and goes with the next exchange.
    ///
    /// No more than half of what one exchange may move (`ICloudLimits.cycleBytes`): the rest
    /// stays pending for the next one, rather than a first sync of years of history failing whole.
    public func outgoing(enabled: Set<ICloudCategory>, bytes limit: Int = ICloudLimits.cycleBytes / 2) -> [ICloudRecord] {
        let held = state.restored.map { $0.values.reduce(into: Set<String>()) { $0.formUnion($1) } } ?? []
        var bytes = 0
        return Array(pending(enabled: enabled).filter { !held.contains($0.key) }.prefix { record in
            defer { bytes += record.fields.values.reduce(600) { $0 + ($1.value?.count ?? 0) * 4 / 3 + 200 } }
            return bytes < limit
        })
    }
    public func baseline(_ category: ICloudCategory) -> [String: ICloudItem] { baseline([category]) }
    public func baseline(_ categories: Set<ICloudCategory>) -> [String: ICloudItem] { state.baseline.filter { categories.contains($0.value.category) } }
    public func items(enabled: Set<ICloudCategory>) -> [ICloudItem] {
        synced(state.records.values.filter { enabled.contains($0.category) && $0.deletion == nil }.map(\.item)).sorted { $0.key < $1.key }
    }
    public func deleted(enabled: Set<ICloudCategory>) -> [ICloudItem] {
        synced(state.records.values.filter { enabled.contains($0.category) && $0.deletion != nil }.map(\.item)).sorted { $0.key < $1.key }
    }
    public func acknowledge(_ sent: [ICloudRecord]) throws {
        var next = state
        for record in sent where next.records[record.key] == record { next.pending.remove(record.key) }
        try save(next)
    }
    public func reset(_ categories: Set<ICloudCategory>) throws {
        var next = state
        Self.refetch(dropping: categories, in: &next)
        next.records = next.records.filter { !categories.contains($0.value.category) }
        next.baseline = next.baseline.filter { !categories.contains($0.value.category) }
        next.pending = next.pending.filter { next.records[$0] != nil }
        next.observedAbsences = next.observedAbsences?.filter { next.records[$0] != nil }
        // The data these epochs named is gone, by this Mac's hand or another's: turning the
        // category back on starts from iCloud's current epoch, not a false removal notice.
        next.epochs = next.epochs.filter { !categories.contains($0.key) }
        next.joinedCategories?.subtract(categories)
        Self.dropRestored(categories, in: &next)
        try save(next)
    }
}

extension ICloudJournal {
    /// Offline: an extension too large for one CloudKit record never becomes a deletion,
    /// and never blocks the records that can upload.
    public static func check() -> [(String, Bool)] {
        let results = Mutex<[(String, Bool)]>([]), done = DispatchSemaphore(value: 0)
        Task.detached {
            let found = await (try? checks()) ?? [("oversized extension checks ran", false)]
            let restored = await (try? restoreChecks()) ?? [("backup restore checks ran", false)]
            results.withLock { $0 = found + restored }
            done.signal()
        }
        done.wait()
        return results.withLock { $0 }
    }

    private static func checks() async throws -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-journal-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID(), enabled: Set<ICloudCategory> = [.extensions]
        func item(_ id: String, bytes: Int) -> ICloudItem {
            ICloudItem(category: .extensions, id: profile.uuidString.lowercased() + "/" + id, profileID: profile,
                       parentID: nil, fields: ["resources": Data(count: bytes)])
        }
        func placeholder(_ id: String) -> ICloudItem {
            .unsyncable(category: .extensions, id: profile.uuidString.lowercased() + "/" + id, profileID: profile)
        }
        let big = item("big", bytes: 25 * 1024 * 1024), other = item("other", bytes: 10)
        let staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        func uploads(_ journal: ICloudJournal) async -> Bool {
            await journal.pending(enabled: enabled).allSatisfy { record in
                (try? ICloudCloudRecordPayload.encode(record, id: CKRecord.ID(recordName: ICloudIdentity.digest(record.key)),
                    previous: nil, staging: staging)) != nil
            }
        }
        var result: [(String, Bool)] = []

        // A Mac that captured the oversized package before the size check existed.
        let stuck = try ICloudJournal(directory: root.appendingPathComponent("stuck"), deviceID: "local")
        try await stuck.bindAccount("account", allowMerge: false)
        try await stuck.setEngineState(Data([1]))
        try await stuck.capture([big, other], enabled: enabled)
        let blocked = await uploads(stuck)
        result.append(("an oversized extension record cannot upload", !ICloudCloudRecordPayload.fits(big) && !blocked))
        try await stuck.capture([placeholder("big"), other], enabled: enabled)
        // An exchange that began before the drop must not restore its change token.
        try await stuck.setEngineState(Data([2]), expectedAccount: "account", refetches: 0)
        let stuckState = await stuck.engineState, stuckRefetches = await stuck.refetches
        let refetch = stuckState == nil && stuckRefetches == 1
        result.append(("dropping a captured oversized extension fetches everything again", refetch))
        try await stuck.markApplied([placeholder("big"), other], enabled: enabled)
        try await stuck.capture([placeholder("big"), other], enabled: enabled)
        var deleted = await stuck.deleted(enabled: enabled)
        let pending = await stuck.pending(enabled: enabled).map(\.key), live = await stuck.items(enabled: enabled).map(\.key)
        result.append(("a captured oversized extension is dropped without a deletion",
            deleted.isEmpty && !pending.contains(big.key) && !live.contains(big.key)))
        let unblocked = await uploads(stuck)
        result.append(("the other extension still uploads", pending == [other.key] && unblocked))
        try await stuck.capture([other], enabled: enabled)
        deleted = await stuck.deleted(enabled: enabled)
        result.append(("a dropped oversized extension leaves no deletion behind", deleted.isEmpty))

        // A Mac that synced a small copy and then installed a larger one.
        let grown = try ICloudJournal(directory: root.appendingPathComponent("grown"), deviceID: "local")
        let small = item("big", bytes: 10)
        try await grown.capture([small], enabled: enabled)
        try await grown.acknowledge(await grown.pending(enabled: enabled))
        for _ in 0..<2 {
            try await grown.capture([placeholder("big")], enabled: enabled)
            try await grown.markApplied([placeholder("big")], enabled: enabled)
        }
        deleted = await grown.deleted(enabled: enabled)
        let grownPending = await grown.pending(enabled: enabled), grownItems = await grown.items(enabled: enabled)
        let grownBaseline = await grown.baseline(.extensions)
        result.append(("an extension that grew too large is kept, not deleted",
            deleted.isEmpty && grownPending.isEmpty && grownItems == [small] && grownBaseline == [small.key: small]))

        // A Mac whose older release uploaded a copy just under the record limit.
        let acked = try ICloudJournal(directory: root.appendingPathComponent("acked"), deviceID: "local")
        try await acked.bindAccount("account", allowMerge: false)
        try await acked.setEngineState(Data([1]))
        let large = item("big", bytes: 47 * 1024 * 1024 / 2)
        try await acked.capture([large], enabled: enabled)
        let ackedUploads = await uploads(acked)
        try await acked.acknowledge(await acked.pending(enabled: enabled))
        // It fits a record, so the adapter captures it as itself, never as a placeholder.
        try await acked.capture([large], enabled: enabled)
        try await acked.markApplied([large], enabled: enabled)
        let ackedState = await acked.engineState, ackedRefetches = await acked.refetches
        let ackedPending = await acked.pending(enabled: enabled), ackedBaseline = await acked.baseline(.extensions)
        result.append(("an uploaded extension near the record limit is kept, with no refetch",
            ICloudCloudRecordPayload.fits(large) && ackedUploads && ackedState == Data([1]) && ackedRefetches == 0
                && ackedPending.isEmpty && ackedBaseline == [large.key: large]))
        try await acked.capture([], enabled: enabled)
        deleted = await acked.deleted(enabled: enabled)
        let ackedItems = await acked.items(enabled: enabled), ackedSent = await acked.pending(enabled: enabled)
        let ackedDeletes = await uploads(acked)
        result.append(("removing an uploaded large extension deletes it, not reinstalls it",
            deleted.map(\.key) == [large.key] && ackedItems.isEmpty && ackedSent.map(\.key) == [large.key]
                && ackedSent.allSatisfy { $0.deletion != nil } && ackedDeletes))

        // A Mac whose older release captured an oversized package, never sent, then removed it.
        let gone = try ICloudJournal(directory: root.appendingPathComponent("gone"), deviceID: "local")
        try await gone.capture([big, other], enabled: enabled)
        try await gone.capture([other], enabled: enabled)
        let goneSent = await gone.pending(enabled: enabled), goneUploads = await uploads(gone)
        result.append(("removing a never-sent oversized extension uploads its deletion",
            goneSent.map(\.key).sorted() == [big.key, other.key].sorted() && goneUploads
                && goneSent.first { $0.key == big.key }.map { $0.deletion != nil && $0.fields.isEmpty } == true))

        // A Mac that kept its large copy after another Mac deleted the synced one, then shrank it.
        let kept = try ICloudJournal(directory: root.appendingPathComponent("kept"), deviceID: "local")
        try await kept.capture([small], enabled: enabled)
        let keptSent = await kept.pending(enabled: enabled)
        try await kept.acknowledge(keptSent)
        let deleter = try ICloudJournal(directory: root.appendingPathComponent("deleter"), deviceID: "other")
        try await deleter.merge(keptSent)
        try await deleter.markApplied([small], enabled: enabled)
        try await deleter.capture([], enabled: enabled)
        try await kept.capture([placeholder("big")], enabled: enabled)
        try await kept.markApplied([placeholder("big")], enabled: enabled)
        try await kept.merge(await deleter.pending(enabled: enabled))
        try await kept.capture([placeholder("big")], enabled: enabled)
        try await kept.markApplied([placeholder("big")], enabled: enabled)
        let shrunk = item("big", bytes: 20)
        try await kept.capture([shrunk], enabled: enabled)
        deleted = await kept.deleted(enabled: enabled)
        let keptItems = await kept.items(enabled: enabled), keptPending = await kept.pending(enabled: enabled)
        result.append(("a large copy kept over a deletion revives once small, not removed",
            deleted.isEmpty && keptItems == [shrunk] && keptPending.map(\.key) == [shrunk.key]))

        // A Mac that installed the large copy before syncing, while another Mac synced a small one.
        let elsewhere = try ICloudJournal(directory: root.appendingPathComponent("elsewhere"), deviceID: "other")
        try await elsewhere.capture([small], enabled: enabled)
        let late = try ICloudJournal(directory: root.appendingPathComponent("late"), deviceID: "local")
        try await late.merge(await elsewhere.pending(enabled: enabled))
        try await late.capture([placeholder("big")], enabled: enabled)
        try await late.markApplied([placeholder("big")], enabled: enabled)
        try await late.capture([], enabled: enabled)
        deleted = await late.deleted(enabled: enabled)
        let lateItems = await late.items(enabled: enabled), latePending = await late.pending(enabled: enabled)
        result.append(("removing a large copy with no baseline deletes the synced one, not reinstalls it",
            deleted.map(\.key) == [small.key] && lateItems.isEmpty && latePending.map(\.key) == [small.key]))

        // A Mac that removed an extension, then installed a copy too large to sync.
        let removed = try ICloudJournal(directory: root.appendingPathComponent("removed"), deviceID: "local")
        try await removed.capture([small], enabled: enabled)
        try await removed.acknowledge(await removed.pending(enabled: enabled))
        try await removed.capture([], enabled: enabled)
        try await removed.acknowledge(await removed.pending(enabled: enabled))
        for _ in 0..<2 {
            try await removed.capture([placeholder("big")], enabled: enabled)
            try await removed.markApplied([placeholder("big")], enabled: enabled)
        }
        // The adapter keeps the local package despite the tombstone; see `ICloudPreferencesAdapter.check`.
        let removedPending = await removed.pending(enabled: enabled), removedItems = await removed.items(enabled: enabled)
        deleted = await removed.deleted(enabled: enabled)
        result.append(("a large reinstall over a tombstone uploads nothing",
            removedPending.isEmpty && removedItems.isEmpty && deleted.map(\.key) == [small.key]))

        // A phone that synced history, turned history sync off, then cleared history on this
        // device only. Forgetting the category is what keeps the clear local: the next sync
        // with history back on must not read the cleared records' absence as deletions.
        let history: Set<ICloudCategory> = [.history]
        let visit = ICloudItem(category: .history, id: "other|" + UUID().uuidString, profileID: profile,
                               parentID: nil, fields: ["url": Data(#""https://example.com""#.utf8)])
        func synced(_ name: String) async throws -> ICloudJournal {
            let journal = try ICloudJournal(directory: root.appendingPathComponent(name), deviceID: "local")
            try await journal.capture([visit], enabled: history)
            try await journal.acknowledge(await journal.pending(enabled: history))
            try await journal.markApplied([visit], enabled: history)
            return journal
        }
        let cleared = try await synced("history-cleared")
        try await cleared.capture([], enabled: [.extensions])        // history sync off: untouched
        try await cleared.reset(history)
        try await cleared.capture([], enabled: history)             // history sync back on
        try await cleared.markApplied([], enabled: history)
        let clearedDeleted = await cleared.deleted(enabled: history), clearedPending = await cleared.pending(enabled: history)
        let unforgotten = try await synced("history-unforgotten")
        try await unforgotten.capture([], enabled: history)
        let unforgottenDeleted = await unforgotten.deleted(enabled: history)
        result.append(("history cleared on this device alone never syncs as deletions",
            clearedDeleted.isEmpty && clearedPending.isEmpty && unforgottenDeleted.map(\.key) == [visit.key]))
        return result
    }

    /// Offline: after a backup restore, what the backup lacks is never deleted from iCloud,
    /// and everything it holds wins on every Mac: older versions, and deletions and edits
    /// made elsewhere, whether or not this Mac had heard of them.
    private static func restoreChecks() async throws -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-restore-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID(), synced: Set<ICloudCategory> = [.bookmarks, .history]
        let corrected: Set<ICloudCategory> = [.bookmarks, .history, .spaces, .pinnedTabs, .extensions]
        func item(_ id: String, _ value: String, _ category: ICloudCategory = .bookmarks, parent: String? = nil) -> ICloudItem {
            ICloudItem(category: category, id: id, profileID: profile, parentID: parent, fields: ["url": Data(value.utf8)])
        }
        func journal(_ name: String, _ device: String = "local") throws -> ICloudJournal {
            try ICloudJournal(directory: root.appendingPathComponent(name), deviceID: device)
        }
        func sync(_ journal: ICloudJournal, _ items: [ICloudItem], enabled: Set<ICloudCategory>) async throws -> [ICloudRecord] {
            try await journal.capture(items, enabled: enabled)
            let sent = await journal.pending(enabled: enabled)
            try await journal.acknowledge(sent)
            return sent
        }
        /// What a sync does around the network: capture, merge what arrived, then put back
        /// what the restore brought (`ICloudController.performSync`).
        func exchange(_ journal: ICloudJournal, local: [ICloudItem], incoming: [ICloudRecord], enabled: Set<ICloudCategory>,
                      modified: Date? = nil) async throws {
            try await journal.capture(local, enabled: enabled)
            try await journal.merge(incoming, modified: Dictionary(modified.map { date in incoming.map { ($0.key, date) } } ?? [],
                                                                   uniquingKeysWith: { first, _ in first }))
            try await journal.reassertRestored(local, enabled: enabled)
        }
        func live(_ journal: ICloudJournal, _ enabled: Set<ICloudCategory> = [.bookmarks]) async -> [String: ICloudItem] {
            Dictionary(await journal.items(enabled: enabled).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
        func sent(_ journal: ICloudJournal, _ enabled: Set<ICloudCategory> = [.bookmarks]) async -> Set<String> {
            Set(await journal.pending(enabled: enabled).map(\.key))
        }
        // The backup holds a1, c, d and visit h1. After it: a edited to a2, b and h2 made,
        // a Space made, and c deleted on another Mac.
        let a1 = item("a", "a1"), a2 = item("a", "a2"), b = item("b", "b"), c = item("c", "c"), d = item("d", "d")
        let h1 = item("h1", "h1", .history), h2 = item("h2", "h2", .history)
        let space = ICloudDeletionFence(kind: .space, profileID: profile, id: UUID().uuidString)
        let laterSpace = ICloudDeletionFence(kind: .space, profileID: profile, id: UUID().uuidString)
        let backup: [ICloudCategory: Set<String>] = [.bookmarks: [a1.key, c.key, d.key], .history: [h1.key]]
        /// `kept`: this Mac applied c's deletion but its owner kept the entity, as when a
        /// local edit raced the apply. `read`: what the restore could read.
        func restored(_ name: String, kept: Bool = false, read: [ICloudCategory: Set<String>] = backup) async throws -> ICloudJournal {
            let local = try journal(name)
            try await local.observeAncestorInventory([space])
            let first = try await sync(local, [a1, c, d, h1], enabled: synced)
            let second = try await sync(local, [a2, b, c, d, h1, h2], enabled: synced)
            try await local.observeAncestorInventory([space, laterSpace])
            let other = try journal(name + "-other", "other")
            try await other.merge(first); try await other.merge(second)
            try await other.markApplied([a2, b, c, d], enabled: [.bookmarks])
            try await other.capture([a2, b, d], enabled: [.bookmarks])
            try await local.merge(await other.pending(enabled: [.bookmarks]))
            try await local.markApplied(kept ? [a2, b, c, d] : [a2, b, d], enabled: [.bookmarks])
            // The restore, then its first launch.
            try await local.noteRestore(corrected, restored: read, inventory: [space])
            return try journal(name)
        }
        var result: [(String, Bool)] = []

        // Turned back on with d edited while iCloud was off.
        let edited = try await restored("edited")
        let notedBookmarks = Set(await edited.baseline(.bookmarks).keys), notedHistory = Set(await edited.baseline(.history).keys)
        let noted = await edited.restored
        let d2 = item("d", "d2")
        try await edited.observeAncestorInventory([space])
        try await edited.capture([a1, c, d2], enabled: [.bookmarks])
        var deleted = await edited.deleted(enabled: [.bookmarks])
        var items = await live(edited)
        var uploads = await sent(edited)
        result.append(("a restore is recorded in a journal reopened at launch, on or off",
            notedBookmarks == [a1.key, d.key] && notedHistory == [h1.key] && noted == backup))
        result.append(("what was made after the backup is not deleted", deleted.isEmpty && items[b.key] == b && !uploads.contains(b.key)))
        result.append(("an older restored version uploads as an edit", items[a1.key] == a1 && uploads.contains(a1.key)))
        result.append(("an edit made after the restore with iCloud off uploads", items[d2.key] == d2 && uploads.contains(d2.key)))
        result.append(("a restored item whose deletion this Mac had applied comes back", items[c.key] == c && uploads.contains(c.key)))
        try await edited.merge([])
        try await edited.reassertRestored([a1, c, d2], enabled: [.bookmarks])
        let fences = await edited.deletionFences()
        result.append(("a Space made after the backup is not fenced", fences.isEmpty))
        let consumed = await edited.restored
        result.append(("the restore is used up by each category's exchange, and only by its own", consumed == [.history: [h1.key]]))
        try await edited.acknowledge(await edited.pending(enabled: [.bookmarks]))
        try await exchange(edited, local: [a1, c, d2], incoming: [], enabled: [.bookmarks])
        uploads = await sent(edited)
        result.append(("the next exchange uploads nothing again", uploads.isEmpty))

        // c's deletion reached this Mac, but its owner kept the entity.
        let kept = try await restored("kept", kept: true)
        let keptDeleted = await kept.deleted(enabled: [.bookmarks]).map(\.key)
        try await exchange(kept, local: [a1, c, d], incoming: [], enabled: [.bookmarks])
        items = await live(kept)
        uploads = await sent(kept)
        result.append(("a restored item whose deletion was applied but kept comes back",
            keptDeleted == [c.key] && items[c.key] == c && uploads.contains(c.key)))

        // A restored item deleted after the restore.
        let removed = try await restored("removed")
        try await removed.observeAncestorInventory([])
        let removedFences = await removed.deletionFences()
        result.append(("a restored Space deleted after the restore is still fenced", removedFences.map(\.key) == [space.key]))
        try await exchange(removed, local: [a1, c], incoming: [], enabled: [.bookmarks])
        deleted = await removed.deleted(enabled: [.bookmarks])
        items = await live(removed)
        uploads = await sent(removed)
        result.append(("deleting a restored item after the restore uploads the deletion",
            deleted.map(\.key) == [d.key] && items[d.key] == nil && uploads.contains(d.key)))

        // Another Mac deleted c and edited e, and this Mac had heard of neither: they arrive
        // with its first exchange after the restore, iCloud having received them at `changed`,
        // an hour before the restore or long after it. d is deleted here after the restore.
        // `read`: what the restore could read.
        let e = item("e", "e"), e2 = item("e", "e2"), e3 = item("e", "e3")
        let restoredAt = Date()
        func unheard(_ name: String, read: [ICloudCategory: Set<String>],
                     changed: Date = restoredAt.addingTimeInterval(-3600)) async throws -> (ICloudJournal, ICloudJournal) {
            let local = try journal(name), away = try journal(name + "-other", "other")
            try await away.merge(try await sync(local, [c, d, e], enabled: [.bookmarks]))
            try await away.markApplied([c, d, e], enabled: [.bookmarks])
            try await away.capture([d, e2], enabled: [.bookmarks])
            try await local.noteRestore(corrected, restored: read, inventory: nil, at: restoredAt)
            try await exchange(local, local: [c, e], incoming: await away.pending(enabled: [.bookmarks]), enabled: [.bookmarks],
                               modified: changed)
            try await away.merge(await local.pending(enabled: [.bookmarks]))
            return (local, away)
        }
        let (quiet, away) = try await unheard("quiet", read: [.bookmarks: [c.key, d.key, e.key]])
        items = await live(quiet)
        let there = await live(away)
        result.append(("a deletion from another Mac this one never received is undone on both",
            items[c.key] == c && there[c.key] == c))
        result.append(("…and an edit, the backup's version winning on both", items[e.key] == e && there[e.key] == e))
        result.append(("…while an item deleted here after the restore stays deleted on both", items[d.key] == nil && there[d.key] == nil))
        try await away.acknowledge(await away.pending(enabled: [.bookmarks]))
        try await away.capture([c, e3], enabled: [.bookmarks])
        try await exchange(quiet, local: [c, e], incoming: await away.pending(enabled: [.bookmarks]), enabled: [.bookmarks])
        items = await live(quiet)
        result.append(("…and only the first exchange: a later edit from another Mac applies", items[e.key] == e3))
        // The same, with iCloud off here for weeks after the restore while the other Mac
        // deleted c and edited e: those changes are newer than the restore, and stand.
        let (late, lateAway) = try await unheard("late", read: [.bookmarks: [c.key, d.key, e.key]],
                                                 changed: restoredAt.addingTimeInterval(21 * 86_400))
        items = await live(late)
        let lateThere = await live(lateAway)
        result.append(("a deletion and an edit made elsewhere after the restore win on both, however late they arrive",
            items[c.key] == nil && lateThere[c.key] == nil && items[e.key] == e2 && lateThere[e.key] == e2
                && items[d.key] == nil && lateThere[d.key] == nil))
        let lateLeft = await late.restored
        result.append(("…and leave nothing of the restore to put back", lateLeft == nil))
        // The same, with bookmarks unread at the restore: nothing deleted either way, not even
        // d, and nothing deleted elsewhere put back.
        let (unread, _) = try await unheard("unread", read: [:])
        items = await live(unread)
        result.append(("a category the restore could not read deletes nothing, and puts nothing back",
            items[c.key] == nil && items[d.key] == d))

        // A restored Space, with a pinned tab in it, deleted in iCloud: it cannot come back.
        let sid = UUID().uuidString
        let restoredSpace = ICloudItem(category: .spaces, id: sid, profileID: profile, parentID: nil, fields: ["name": Data("S".utf8)])
        let pin = item("pin", "pin", .pinnedTabs, parent: sid)
        let layout: Set<ICloudCategory> = [.spaces, .pinnedTabs]
        let fenced = try journal("fenced"), remover = try journal("fenced-other", "other")
        try await remover.merge(try await sync(fenced, [restoredSpace, pin], enabled: layout))
        try await remover.markApplied([restoredSpace, pin], enabled: layout)
        try await remover.capture([], enabled: layout)
        try await fenced.noteRestore(corrected, restored: [.spaces: [restoredSpace.key], .pinnedTabs: [pin.key]], inventory: nil)
        try await exchange(fenced, local: [restoredSpace, pin], incoming: await remover.pending(enabled: layout), enabled: layout)
        let gone = await fenced.deleted(enabled: layout).map(\.key)
        result.append(("a restored Space deleted in iCloud stays deleted, and so does what was in it",
            Set(gone) == [restoredSpace.key, pin.key]))

        // History synced, a visit deleted on another Mac, History turned off (which clears
        // its baseline), then the restore; History turned on later, with h3 made since. The
        // journal keeps the restored visits' identities while History is off, and the backup
        // wins over the clear made before the restore.
        let h3 = item("h3", "h3", .history)
        let off = try journal("off"), elsewhere = try journal("off-other", "other")
        try await elsewhere.merge(try await sync(off, [h1, h2], enabled: [.history]))
        try await elsewhere.markApplied([h1, h2], enabled: [.history])
        try await elsewhere.capture([h2], enabled: [.history])
        try await off.merge(await elsewhere.pending(enabled: [.history]))
        try await off.markApplied([h2], enabled: [.history])
        try await off.forget([.history])
        try await off.noteRestore(corrected, restored: [.history: [h1.key]], inventory: nil)
        try await off.forget([.history])
        let waiting = await off.restored
        try await exchange(off, local: [h1, h3], incoming: [], enabled: [.history])
        items = await live(off, [.history])
        deleted = await off.deleted(enabled: [.history])
        uploads = await sent(off, [.history])
        result.append(("History off keeps the restored visits", waiting == [.history: [h1.key]]))
        result.append(("…and once on, a restored visit cleared elsewhere before the restore comes back, with the new visit",
            items[h1.key] == h1 && uploads == [h1.key, h3.key] && deleted.isEmpty))
        // The same, but the other Mac clears the visit after the restore: that clear wins.
        let cleared = try journal("cleared"), clearer = try journal("cleared-other", "other")
        try await clearer.merge(try await sync(cleared, [h1, h2], enabled: [.history]))
        try await clearer.markApplied([h1, h2], enabled: [.history])
        try await cleared.forget([.history])
        try await cleared.noteRestore(corrected, restored: [.history: [h1.key]], inventory: nil, at: restoredAt)
        try await clearer.capture([h2], enabled: [.history])
        try await exchange(cleared, local: [h1], incoming: await clearer.pending(enabled: [.history]), enabled: [.history],
                           modified: restoredAt.addingTimeInterval(86_400))
        items = await live(cleared, [.history])
        result.append(("…while a visit cleared elsewhere after the restore stays cleared", items[h1.key] == nil))

        // Another Mac deleted x an hour before the restore, and this Mac had not heard. Its
        // first exchange after the restore stops after sending, before merging, and the retry
        // gets back what iCloud then holds, dated when iCloud saved it. Had the restored x
        // gone out, merged with that deletion, iCloud would date the deletion after the restore.
        let x1 = item("x", "x1"), x2 = item("x", "x2")
        var cloud: [String: (record: ICloudRecord, at: Date)] = [:]
        func upload(_ records: [ICloudRecord], at date: Date) throws {
            for record in records {
                let saved = try cloud[record.key].map { try ICloudTransportConflict.resolve(local: record, server: $0.record).publication }
                cloud[record.key] = (saved ?? record, date)
            }
        }
        let interrupted = try journal("interrupted"), deleter = try journal("interrupted-other", "other")
        try upload(try await sync(interrupted, [x1], enabled: [.bookmarks]), at: restoredAt.addingTimeInterval(-7200))
        try upload(try await sync(interrupted, [x2], enabled: [.bookmarks]), at: restoredAt.addingTimeInterval(-7200))
        try await deleter.merge(cloud.values.map(\.record))
        try await deleter.markApplied([x2], enabled: [.bookmarks])
        try await deleter.capture([], enabled: [.bookmarks])
        try upload(await deleter.pending(enabled: [.bookmarks]), at: restoredAt.addingTimeInterval(-3600))
        try await interrupted.noteRestore(corrected, restored: [.bookmarks: [x1.key]], inventory: nil, at: restoredAt)
        try await interrupted.capture([x1], enabled: [.bookmarks])
        let held = await interrupted.outgoing(enabled: [.bookmarks]).map(\.key)
        try upload(await interrupted.outgoing(enabled: [.bookmarks]), at: restoredAt.addingTimeInterval(60))
        try await interrupted.capture([x1], enabled: [.bookmarks])
        try await interrupted.merge(cloud.values.map(\.record), modified: cloud.mapValues(\.at))
        try await interrupted.reassertRestored([x1], enabled: [.bookmarks])
        items = await live(interrupted)
        let released = await interrupted.outgoing(enabled: [.bookmarks]).map(\.key)
        result.append(("a restored item is not sent before its category's first exchange puts it back", held.isEmpty))
        result.append(("…so a first exchange that stops after sending still undoes a deletion made before the restore",
            items[x1.key] == x1 && released == [x1.key]))


        // A backup from before Space layouts: its Space's pinned tab reads under a stand-in
        // identity, and the first sync after gives it a new one. The newer library's copy
        // of that pin, under a third, is retired rather than shown twice; another pin
        // missing here is left alone.
        let pinSpace = UUID().uuidString
        func pinned(_ id: String, _ url: String) throws -> ICloudItem {
            ICloudItem(category: .pinnedTabs, id: id, profileID: profile, parentID: pinSpace,
                       fields: ["url": try JSONEncoder().encode(url), "spaceID": try JSONEncoder().encode(pinSpace)])
        }
        let laterPin = try pinned("p1", "https://pin.example/"), otherPin = try pinned("p2", "https://other.example/")
        let standIn = try pinned("hash", "https://pin.example/"), relaid = try pinned("r1", "https://pin.example/")
        let layoutless = try journal("layoutless")
        _ = try await sync(layoutless, [laterPin, otherPin], enabled: [.pinnedTabs])
        try await layoutless.noteRestore(corrected, restored: [.pinnedTabs: [standIn.key]], inventory: nil)
        try await exchange(layoutless, local: [relaid], incoming: [], enabled: [.pinnedTabs])
        let pins = await layoutless.items(enabled: [.pinnedTabs]).map(\.key)
        deleted = await layoutless.deleted(enabled: [.pinnedTabs])
        result.append(("a pinned tab given a new identity after a restore shows once",
            Set(pins) == [relaid.key, otherPin.key] && deleted.map(\.key) == [laterPin.key]))
        // Outside a restore, a second pin at the same Space and url from another Mac, merged
        // here but not applied when the sync stopped, is a deliberate duplicate, and stays.
        let duplicated = try journal("duplicated"), duplicator = try journal("duplicated-other", "other")
        _ = try await sync(duplicated, [laterPin], enabled: [.pinnedTabs])
        try await duplicator.capture([relaid], enabled: [.pinnedTabs])
        try await duplicated.merge(await duplicator.pending(enabled: [.pinnedTabs]))
        try await duplicated.capture([laterPin], enabled: [.pinnedTabs])
        let duplicates = await duplicated.items(enabled: [.pinnedTabs]).map(\.key)
        deleted = await duplicated.deleted(enabled: [.pinnedTabs])
        result.append(("…while a duplicate pin merged in a normal sync is not retired",
            Set(duplicates) == [laterPin.key, relaid.key] && deleted.isEmpty))

        // An oversized extension captured before the size check, then a restore.
        let profileID = profile.uuidString.lowercased() + "/"
        let big = ICloudItem(category: .extensions, id: profileID + "big", profileID: profile, parentID: nil,
                             fields: ["resources": Data(count: 25 * 1024 * 1024)])
        let other = ICloudItem(category: .extensions, id: profileID + "other", profileID: profile, parentID: nil, fields: ["resources": Data(count: 10)])
        let placeholder = ICloudItem.unsyncable(category: .extensions, id: big.id, profileID: profile)
        let stuck = try journal("stuck")
        try await stuck.setEngineState(Data([1]))
        try await stuck.capture([big, other], enabled: [.extensions])
        try await stuck.noteRestore(corrected, restored: [.extensions: [placeholder.key, other.key]], inventory: nil)
        try await exchange(stuck, local: [placeholder, other], incoming: [], enabled: [.extensions])
        let stuckState = await stuck.engineState, stuckRefetches = await stuck.refetches
        deleted = await stuck.deleted(enabled: [.extensions])
        let stuckSent = await stuck.pending(enabled: [.extensions]).map(\.key)
        result.append(("an oversized extension is still dropped, and refetched, after a restore",
            stuckState == nil && stuckRefetches == 1 && deleted.isEmpty && stuckSent == [other.key]))

        // What the restore left alone keeps its baseline: x was removed before the restore,
        // and its deletion still uploads; y's profile went with the restore, and stays.
        let x = item("x", "x", .extensions), y = item("y", "y", .extensions)
        let untouched = try journal("untouched")
        _ = try await sync(untouched, [x, y], enabled: [.extensions])
        try await untouched.noteRestore(corrected, restored: [:], keeping: [x.key], inventory: nil)
        try await untouched.capture([], enabled: [.extensions])
        deleted = await untouched.deleted(enabled: [.extensions])
        result.append(("a deletion the restore left alone still uploads, and only that", deleted.map(\.key) == [x.key]))

        // One visit under two identities, as a restore gives a visit that had none a new one.
        // The Mac's store keeps the lower identity; the journal retires the other.
        let twinFields = ["url": try JSONEncoder().encode("https://twin.example/"), "at": try JSONEncoder().encode(1_700_000_000.5)]
        func twin(_ id: String) -> ICloudItem { ICloudItem(category: .history, id: id, profileID: profile, parentID: nil, fields: twinFields) }
        // This Mac holds the lower; the higher arrives from another Mac.
        let holds = try journal("twin-holds"), higher = try journal("twin-holds-other", "other")
        _ = try await sync(holds, [twin("u1")], enabled: [.history])
        try await higher.capture([twin("u2")], enabled: [.history])
        try await holds.merge(await higher.pending(enabled: [.history]))
        try await holds.markApplied([twin("u1")], enabled: [.history])
        let higherRetired = await holds.deleted(enabled: [.history]).map(\.key)
        // Both arrive from other Macs, the higher first; this Mac had neither.
        let fresh = try journal("twin-fresh")
        for (device, id) in [("first", "t2"), ("second", "t1")] {
            let sender = try journal("twin-fresh-" + device, device)
            try await sender.capture([twin(id)], enabled: [.history])
            try await fresh.merge(await sender.pending(enabled: [.history]))
        }
        try await fresh.markApplied([twin("t1")], enabled: [.history])
        let freshRetired = await fresh.deleted(enabled: [.history]).map(\.key)
        result.append(("a visit's twin identity is retired when this Mac keeps the lower", higherRetired == [twin("u2").key]))
        result.append(("…and when both arrive from other Macs", freshRetired == [twin("t2").key]))
        return result
    }
}
