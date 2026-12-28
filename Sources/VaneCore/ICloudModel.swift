import Foundation
import CryptoKit

/// The private-browsing profile's fixed id. It never syncs; the Mac's `Profile.incognito`
/// and the iOS app's stand-in both use this value.
public enum ProfileIdentity {
    public static let incognito = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
}

public enum ICloudCategory: String, Codable, CaseIterable, Sendable {
    case profiles, spaces, favourites, pinnedTabs, sidebarFolders, bookmarks, history
    case openTabs, recentlyClosedTabs, easels, readingQueue, offlineArticles, spaceTemplates, boosts
    case appearance, readerPreferences, search, keyboardShortcuts, portablePreferences, siteSettings
    case contentBlocking, extensions, extensionSyncData, passwords, aiKeys, downloadHistory

    public var isSecret: Bool { self == .passwords || self == .aiKeys }
    /// Applying a deletion in these categories reads only the record's identity (its id,
    /// profile and parent), never its fields, so a tombstone keeps no content: no URL,
    /// title or body lingers once the entity is gone (`ICloudRecord.compacted`). The rest
    /// read fields when they delete: favourites the url, sidebar folders the section, site
    /// settings the host, preferences, extensions and extension sync data their payloads.
    public var deletionNeedsOnlyIdentity: Bool {
        switch self {
        case .history, .bookmarks, .openTabs, .recentlyClosedTabs, .downloadHistory, .easels, .readingQueue,
             .offlineArticles, .spaceTemplates, .boosts, .contentBlocking, .profiles, .spaces: true
        default: false
        }
    }
    public var defaultEnabled: Bool { !isSecret && self != .history && self != .extensionSyncData }
    public var title: String {
        switch self {
        case .profiles: "Profiles"
        case .spaces: "Spaces"
        case .favourites: "Favourites"
        case .pinnedTabs: "Pinned tabs"
        case .sidebarFolders: "Sidebar folders"
        case .bookmarks: "Bookmarks"
        case .history: "Browsing history"
        case .openTabs: "Open tabs"
        case .recentlyClosedTabs: "Recently closed tabs"
        case .easels: "Easels"
        case .readingQueue: "Reading queue"
        case .offlineArticles: "Offline article content"
        case .spaceTemplates: "Space templates"
        case .boosts: "Boosts"
        case .appearance: "Appearance"
        case .readerPreferences: "Reader preferences"
        case .search: "Search and homepage"
        case .keyboardShortcuts: "Keyboard shortcuts"
        case .portablePreferences: "Other preferences"
        case .siteSettings: "Site settings"
        case .contentBlocking: "Content blocking"
        case .extensions: "Extensions"
        case .extensionSyncData: "Extension sync data"
        case .passwords: "Passwords"
        case .aiKeys: "AI API keys"
        case .downloadHistory: "Download history"
        }
    }
}

public enum ICloudFailure: LocalizedError, Equatable {
    case unavailable(String), accountChanged, invalid(String), storage(String), unsupportedSchema, limitExceeded, clockExhausted
    public var errorDescription: String? {
        switch self {
        case .unavailable(let message), .invalid(let message), .storage(let message): message
        case .accountChanged: "Your Apple Account changed. Review which local data to merge before resuming iCloud sync."
        case .unsupportedSchema: "This iCloud data needs a newer version of Vane. Update Vane to continue syncing."
        case .clockExhausted: "The iCloud edit clock is exhausted. Sync is paused; your local data and pending changes have been kept."
        case .limitExceeded: "This sync contains an item larger than the supported limit. Your local data and pending changes have been kept."
        }
    }
}

public struct ICloudItem: Codable, Equatable, Sendable {
    public var category: ICloudCategory
    public var id: String
    public var profileID: UUID?
    public var parentID: String?
    public var fields: [String: Data]
    public init(category: ICloudCategory, id: String, profileID: UUID? = nil, parentID: String? = nil, fields: [String: Data]) {
        self.category = category; self.id = id; self.profileID = profileID; self.parentID = parentID; self.fields = fields
    }
    public var key: String { ICloudIdentity.recordKey(category: category, id: id, profileID: profileID) }

    public static func encodedFields<T: Encodable>(_ value: T) throws -> [String: Data] {
        let data = try JSONEncoder().encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ICloudFailure.invalid("An iCloud entity must have named fields.")
        }
        return try object.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
    }
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let object = try fields.mapValues { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object, options: .sortedKeys))
    }
    public func validate() throws {
        guard !category.isSecret, profileID != ProfileIdentity.incognito,
              !id.isEmpty, id.utf8.count <= 2048, (parentID?.utf8.count ?? 0) <= 2048,
              fields.count <= 512, fields.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) else {
            throw ICloudFailure.invalid("An iCloud entity has an invalid identity or category.")
        }
        guard fields.values.allSatisfy({ $0.count <= ICloudLimits.assetBytes }),
              fields.values.reduce(0, { $0 + $1.count }) <= ICloudLimits.cycleBytes else { throw ICloudFailure.limitExceeded }
    }
}

extension ICloudItem {
    /// Stands in for a local entity too large for one CloudKit record. The journal treats it
    /// as present and unchanged: it never uploads, and it never turns into a deletion.
    public static func unsyncable(category: ICloudCategory, id: String, profileID: UUID?) -> ICloudItem {
        ICloudItem(category: category, id: id, profileID: profileID, parentID: nil, fields: [unsyncableField: Data()])
    }
    private static let unsyncableField = "vane.unsyncable"
    public var isUnsyncable: Bool { fields == [Self.unsyncableField: Data()] }
}

extension ICloudItem {
    /// `ProfileManager.spaceOrder`, as `ids`: one record that no profile owns. It syncs
    /// while both `spaceOrderCategories` are on.
    ///
    /// It is filed under Sidebar folders, not Spaces, because of what a version from
    /// before it existed does with a record that has no profile. In every library
    /// category but Profiles and Spaces that version skips the record, live or deleted.
    /// A deleted *Spaces* record with no profile it rejects as corrupt, on every sync,
    /// and a deleted *Profiles* one retires every record that has no profile.
    ///
    /// Such a version does delete the record: run on a data directory where a newer
    /// build has synced an order, it finds the record in the journal's baseline, captures
    /// no order, and reads that as a deletion. So the tombstone has to be harmless to
    /// older versions, which here it is, and a Mac that holds an order writes the record
    /// again (`ICloudJournal.capture`). This version never deletes it: a Mac that no
    /// longer holds an order (an older build rewrote profiles.json, or a backup from
    /// before was restored) just stops capturing it, and takes it back on the next apply.
    public static let spaceOrderID = "spaceOrder"
    public static let spaceOrderCategories: Set<ICloudCategory> = [.spaces, .sidebarFolders]
    public var isSpaceOrder: Bool { category == .sidebarFolders && profileID == nil && id == Self.spaceOrderID }
}

extension ICloudItem {
    /// Whether the identity comes from what the item is about, a page, site or extension, and so
    /// is the same each time one is made for it, on any device. Any other is random.
    public var isNamedByContent: Bool {
        switch category {
        case .favourites, .siteSettings, .boosts, .extensions: true
        case .contentBlocking: id.hasPrefix("exception/")
        default: false
        }
    }
}

public enum ICloudLimits {
    public static let inlineBytes = 256 * 1024
    public static let assetBytes = 32 * 1024 * 1024
    public static let cycleBytes = 256 * 1024 * 1024
    public static let batchCount = 200
}

public enum ICloudIdentity {
    public static func recordKey(category: ICloudCategory, id: String, profileID: UUID?) -> String {
        category.rawValue + ":" + (profileID?.uuidString.lowercased() ?? "global") + ":" + id
    }
    public static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    public static func uuid(_ text: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

public struct ICloudVersion: Codable, Equatable, Sendable {
    public var vector: [String: UInt64]
    public var writer: String
    public var counter: UInt64
    public init(vector: [String: UInt64], writer: String, counter: UInt64) {
        self.vector = vector; self.writer = writer; self.counter = counter
    }
    // Reject remote clocks in the final million ticks as well as guarding every
    // local advance. A corrupt writer must not bring a journal near overflow.
    public static let maximumCounter = UInt64.max - 1_000_000
    /// The highest clock a merge accepts from another device. Merging raises the local
    /// counter to the largest one seen, so a remote clock at `maximumCounter` would pass
    /// `isValid` and leave no tick for the next local edit. Leave room for 2^32 of them.
    public static let maximumRemoteCounter = maximumCounter - (1 << 32)
    public var isValid: Bool {
        !writer.isEmpty && writer.utf8.count <= 128 && counter > 0 && counter <= Self.maximumCounter
            && vector.count <= 1000 && vector[writer] == counter
            && vector.allSatisfy { !$0.key.isEmpty && $0.key.utf8.count <= 128 && $0.value > 0 && $0.value <= Self.maximumCounter }
    }
    public func dominates(_ other: Self) -> Bool { other.vector.allSatisfy { vector[$0.key, default: 0] >= $0.value } }
    public static func preferred(_ a: Self, _ b: Self) -> Self {
        if a.dominates(b), !b.dominates(a) { return a }
        if b.dominates(a), !a.dominates(b) { return b }
        return a.counter == b.counter ? (a.writer >= b.writer ? a : b) : (a.counter >= b.counter ? a : b)
    }
}

public struct ICloudField: Codable, Equatable, Sendable {
    public var value: Data?
    public var version: ICloudVersion
    public init(value: Data? = nil, version: ICloudVersion) {
        self.value = value; self.version = version
    }
}

public struct ICloudRecord: Codable, Equatable, Sendable {
    public var category: ICloudCategory
    public var id: String
    public var profileID: UUID?
    public var parentID: String?
    public var fields: [String: ICloudField]
    public var deletion: ICloudVersion?
    public var parentVersion: ICloudVersion? = nil
    public var birthVersion: ICloudVersion? = nil
    public init(category: ICloudCategory, id: String, profileID: UUID? = nil, parentID: String? = nil, fields: [String: ICloudField], deletion: ICloudVersion? = nil, parentVersion: ICloudVersion? = nil, birthVersion: ICloudVersion? = nil) {
        self.category = category; self.id = id; self.profileID = profileID; self.parentID = parentID; self.fields = fields; self.deletion = deletion; self.parentVersion = parentVersion; self.birthVersion = birthVersion
    }
    public var key: String { ICloudIdentity.recordKey(category: category, id: id, profileID: profileID) }
    public var item: ICloudItem {
        ICloudItem(category: category, id: id, profileID: profileID, parentID: parentID, fields: fields.compactMapValues(\.value))
    }
    public var vector: [String: UInt64] {
        var result: [String: UInt64] = [:]
        for version in fields.values.map(\.version) + [deletion, parentVersion, birthVersion].compactMap({ $0 }) {
            for (writer, counter) in version.vector { result[writer] = max(result[writer, default: 0], counter) }
        }
        return result
    }
    public static func merged(_ lhs: Self, _ rhs: Self) -> Self {
        precondition(lhs.key == rhs.key)
        let whole = (lhs, rhs)
        let (lhs, rhs) = sinceBirth(lhs, rhs)
        var result = lhs
        for (key, field) in rhs.fields {
            if let old = result.fields[key] {
                if old.version == field.version {
                    // Corrupt or duplicated writers must still converge independently
                    // of delivery order; empty Data and a removed field are distinct.
                    if old.value == nil || field.value == nil { result.fields[key] = old.value == nil ? old : field }
                    else { result.fields[key] = old.value!.lexicographicallyPrecedes(field.value!) ? field : old }
                } else { result.fields[key] = ICloudVersion.preferred(old.version, field.version) == field.version ? field : old }
            } else { result.fields[key] = field }
        }
        // Changed on two devices, a document comes whole from the one that `conflictCopy` does
        // not set aside: one's pictures with the other's objects are neither's, and unreadable.
        if lhs.isAhead(of: rhs), rhs.isAhead(of: lhs) {
            let side = goesOn(whole.0, over: whole.1) ? lhs : rhs
            result.fields = result.fields.filter { !side.isDocument($0.key) }
            for (key, field) in side.fields where side.isDocument(key) { result.fields[key] = field }
        }
        if let right = rhs.deletion {
            if let left = lhs.deletion {
                // A delete is a causal barrier, not a last-writer value. Retain
                // every observed delete clock so a birth that saw only one
                // cannot clear another concurrent deletion on stale delivery.
                var vector = left.vector
                for (writer, counter) in right.vector { vector[writer] = max(vector[writer, default: 0], counter) }
                let writer = max(left.writer, right.writer)
                result.deletion = ICloudVersion(vector: vector, writer: writer, counter: vector[writer]!)
            } else { result.deletion = right }
        }
        if let birth = result.birthVersion, let deletion = result.deletion,
           birth.dominates(deletion), !deletion.dominates(birth) { result.deletion = nil }
        if let right = rhs.parentVersion {
            let winner = lhs.parentVersion.map { ICloudVersion.preferred($0, right) } ?? right
            if winner == right { result.parentID = rhs.parentID; result.parentVersion = right }
        } else if lhs.parentVersion == nil {
            result.parentID = [lhs.parentID, rhs.parentID].compactMap { $0 }.max()
        }
        return result.compacted()
    }
    /// Both with the newer birth, and without the fields from before it. A re-created fixed-key
    /// entity must not inherit fields from its deleted incarnation, and its birth includes the
    /// observed deletion in its vector.
    static func sinceBirth(_ lhs: Self, _ rhs: Self) -> (Self, Self) {
        let births = [lhs.birthVersion, rhs.birthVersion].compactMap { $0 }
        guard let last = births.last else { return (lhs, rhs) }
        let birth = ICloudVersion.preferred(births[0], last)
        func trimmed(_ side: Self) -> Self {
            var side = side
            side.birthVersion = birth
            side.fields = side.fields.filter { $0.value.version.dominates(birth) }
            return side
        }
        return (trimmed(lhs), trimmed(rhs))
    }
    /// Whether a field is a part of the one document the record holds: a board's objects and
    /// pictures, or an article's text and pictures.
    private func isDocument(_ key: String) -> Bool {
        switch category {
        case .easels: !["id", "title", "modified"].contains(key)
        case .offlineArticles: true
        default: false
        }
    }
    /// Whether the document here has a change that `other` has not seen.
    private func isAhead(of other: Self) -> Bool {
        fields.contains { key, field in
            isDocument(key) && !(other.fields[key]?.version.dominates(field.version) ?? false)
        }
    }
    /// Of a document changed on two devices, whether `lhs` goes on and `rhs` is set aside: the one
    /// with the newest edit, never one from before it was deleted and brought back. Every device
    /// has to say the same, whichever of the two is its own.
    static func goesOn(_ lhs: Self, over rhs: Self) -> Bool {
        let (left, right) = sinceBirth(lhs, rhs)
        guard let l = left.latest, let r = right.latest else { return left.latest != nil }
        if l != r { return ICloudVersion.preferred(l, r) == l }
        // Both have the newest edit when one is Vane 0.3.1's mix of two boards, the newer of every
        // field. It makes that again whenever it gets another, so with any other choice the two
        // versions would send theirs back and forth for good.
        func isNewest(_ side: Self, _ other: Self) -> Bool {
            side.fields.allSatisfy { key, field in
                other.fields[key].map { ICloudVersion.preferred(field.version, $0.version) == field.version } ?? true
            }
        }
        let leads = isNewest(left, right)
        if leads != isNewest(right, left) { return leads }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let l = try? encoder.encode(lhs), let r = try? encoder.encode(rhs) else { return true }
        return !l.lexicographicallyPrecedes(r)
    }
    /// The newest version of any field.
    private var latest: ICloudVersion? {
        fields.values.map(\.version).reduce(nil) { current, version in current.map { ICloudVersion.preferred($0, version) } ?? version }
    }
    /// A deleted record without its content. Merging never needs a tombstone's fields:
    /// the deletion stays until a birth that dominates it, and `sinceBirth` then drops
    /// every field older than that birth. A field that outlived it would have to dominate
    /// the birth and so the deletion too, and nothing writes a field over a deletion
    /// without a birth. Only `deletionNeedsOnlyIdentity` categories, whose adapters
    /// delete by identity alone, lose them.
    public func compacted() -> Self {
        guard deletion != nil, !fields.isEmpty, category.deletionNeedsOnlyIdentity else { return self }
        var copy = self
        copy.fields = [:]
        return copy
    }
    /// Whether a field holds what every new Vane starts with, chosen by no one: the first
    /// profile's name and colour (it has the same identity on every Mac; `ProfileManager`), and
    /// a shortcut table with nothing in it, which is written when the menus are first built.
    func isUntouched(_ key: String) -> Bool {
        guard let value = fields[key]?.value else { return false }
        switch (category, key) {
        case (.profiles, "name"): return value == Data(#""Personal""#.utf8)
        case (.profiles, "colorHex"): return value == Data(##""#6E7DD2""##.utf8)
        case (.keyboardShortcuts, "value"):
            guard let table = try? PropertyListSerialization.propertyList(from: value, format: nil) as? Data,
                  let object = try? JSONSerialization.jsonObject(with: table) as? [String: Any] else { return false }
            return ["bindings", "priorities"].allSatisfy { (object[$0] as? [String: Any])?.isEmpty ?? true }
        default: return false
        }
    }
    public func validate() throws {
        try item.validate()
        guard fields.values.allSatisfy({ $0.version.isValid }), deletion?.isValid ?? true,
              parentVersion?.isValid ?? true, birthVersion?.isValid ?? true else {
            throw ICloudFailure.invalid("An iCloud entity has invalid edit versions.")
        }
    }
}

@MainActor public protocol ICloudAdapter {
    var categories: Set<ICloudCategory> { get }
    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem]
    func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws
}

public struct ICloudExchange: Sendable {
    public var received: [ICloudRecord] = []
    public var acknowledged: [ICloudRecord] = []
    public var state: Data?
    public var reset: Set<ICloudCategory> = []
    public var epochs: [ICloudCategory: String] = [:]
    /// When iCloud last received each record in `received`, by key, where known.
    public var modified: [String: Date] = [:]
    /// False when iCloud holds more than one exchange brings in: `received` is only part of
    /// it, nothing was sent, and the caller applies it without joining and syncs again.
    public var complete = true
    /// Why nothing was sent, though what was received is whole. The caller applies that, then reports this.
    public var unsent: ICloudFailure?
    public init(received: [ICloudRecord] = [], acknowledged: [ICloudRecord] = [], state: Data? = nil, reset: Set<ICloudCategory> = [], epochs: [ICloudCategory: String] = [:], modified: [String: Date] = [:]) {
        self.received = received; self.acknowledged = acknowledged; self.state = state; self.reset = reset; self.epochs = epochs; self.modified = modified
    }
}

@MainActor public protocol ICloudTransport {
    func revoke()
    func account() async throws -> String
    func exchange(pending: [ICloudRecord], enabled: Set<ICloudCategory>, state: Data?,
                  epochs: [ICloudCategory: String], persistState: @escaping @Sendable (Data) async throws -> Void) async throws -> ICloudExchange
    func remove(_ categories: Set<ICloudCategory>) async throws
    func rebindAccount() async throws -> String
    func exchangeFences(_ outgoing: [ICloudDeletionFence]) async throws -> [ICloudDeletionFence]
    func hasPendingRemovals() async throws -> Bool
    /// The categories whose confirmed removal has not finished yet.
    func pendingRemovalCategories() async throws -> Set<ICloudCategory>
    func resumeRemovals() async throws
}

extension ICloudTransport {
    public func revoke() {}
    public func rebindAccount() async throws -> String { try await account() }
    public func exchangeFences(_ outgoing: [ICloudDeletionFence]) async throws -> [ICloudDeletionFence] { [] }
    public func hasPendingRemovals() async throws -> Bool { false }
    public func pendingRemovalCategories() async throws -> Set<ICloudCategory> { [] }
    public func resumeRemovals() async throws {}
}

public struct ICloudDeletionFence: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case profile, space }
    public var kind: Kind
    public var profileID: UUID
    public var id: String
    public init(kind: Kind, profileID: UUID, id: String) {
        self.kind = kind; self.profileID = profileID; self.id = id
    }
    public var key: String { kind.rawValue + ":" + profileID.uuidString.lowercased() + ":" + id.lowercased() }
    public func validate() throws {
        guard profileID != ProfileIdentity.incognito, let identity = UUID(uuidString: id),
              kind != .profile || identity == profileID else { throw ICloudFailure.invalid("An iCloud deletion fence has an invalid identity.") }
    }
}
