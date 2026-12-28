import Foundation
import UIKit
import CryptoKit

/// The two names the shared Mac sync files expect from the app around them.
enum Store {
    static let directory = URL.applicationSupportDirectory.appending(path: "Vane", directoryHint: .isDirectory)

    /// Files that are there but could not be read at launch (the phone not unlocked since it
    /// started). Never written over by this run, which began without what they hold.
    nonisolated(unsafe) private static var unread: Set<URL> = []
    private static let lock = NSLock()

    /// A file's bytes; nil when there is none, or it can't be read now.
    static func read(_ file: URL) -> Data? {
        do { return try Data(contentsOf: file) }
        catch {
            if FileManager.default.fileExists(atPath: file.path) { lock.withLock { _ = unread.insert(file) } }
            return nil
        }
    }
    /// A saved list. An entry this version can't read is left out rather than taking the rest
    /// with it, and the file as it was is kept beside it, since the next save replaces it.
    static func list<T: Decodable>(_ type: T.Type, in file: URL) -> [T] {
        guard let data = read(file) else { return [] }
        let entries = try? JSONDecoder().decode([Entry<T>].self, from: data)
        if entries?.contains(where: { $0.value == nil }) ?? true { keepUnreadable(file) }
        return entries?.compactMap(\.value) ?? []
    }
    private struct Entry<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }
    static func keepUnreadable(_ file: URL) {
        let copy = file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
        do { try FileManager.default.copyItem(at: file, to: copy) }
        catch CocoaError.fileWriteFileExists {}
        catch { lock.withLock { _ = unread.insert(file) } }
    }
    /// Clearing a list clears the copies kept of it too.
    static func forgetUnreadable(_ file: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(file.lastPathComponent + ".unreadable-") {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }
    static func write(_ data: Data, to file: URL) throws {
        guard !lock.withLock({ unread.contains(file) }) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
struct Profile {
    let id: UUID
    static let incognito = Profile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
}

/// The library before any Mac is connected. Its items never leave the phone.
enum Local {
    static let profile = UUID(uuidString: "00000000-0000-0000-0000-00000000AB1E")!
    static let space = UUID(uuidString: "00000000-0000-0000-0000-00000000AB1F")!
}

struct SpaceRow: Identifiable, Hashable {
    let id: UUID, profileID: UUID
    var name: String, icon: String?, colorHex: String?
    /// The Mac's theme: up to three colours, how strongly they tint the ground (0…1, default
    /// 0.8), film grain (0…1), and "light"/"dark" or nil to follow the system.
    var colors: [String]? = nil, tint: Double? = nil, grain: Double? = nil, appearance: String? = nil
    var isLocal: Bool { profileID == Local.profile }
    var isIncognito: Bool { id == Self.incognito.id }
    /// Incognito, as on the Mac: black, never saved, never synced.
    static let incognito = SpaceRow(id: Profile.incognito.id, profileID: Profile.incognito.id, name: "Incognito",
                                    icon: "eyeglasses", colorHex: "#000000", appearance: "dark")
    /// What a Space without a colour of its own shows.
    static let plainHex = "#6E7DD2"
    var palette: [String] { colors ?? colorHex.map { [$0] } ?? [] }
}
struct LinkRow: Identifiable, Hashable {
    let id: String
    var url: URL, title: String
}
/// A sidebar folder in a Space's Pinned or Today section, with what's filed inside it.
/// Today folders arrive without tabs: on the Mac those are open tabs, not pinned ones.
struct FolderRow: Identifiable, Hashable {
    let id: UUID
    var name: String, locked: Bool, today = false
    var links: [LinkRow], folders: [FolderRow]
    /// The Mac's SF Symbol for it, and for a live folder the GitHub filter its Mac fills it
    /// from. The phone mirrors a live folder's rows as they sync; it never fetches them.
    var icon = "folder", live: String? = nil
}
/// Same shape as the Mac's `ICloudRemoteTab`, so open tabs read both ways.
struct RemoteTab: Codable, Equatable, Identifiable {
    var id: String
    var deviceID: String
    var deviceName: String
    var profileID: UUID
    var spaceID: UUID?
    var url: URL
    var title: String
    var position: Int
    var at: Date?
}

/// Every synced record, kept verbatim. Fields this app doesn't show go back to iCloud
/// byte for byte, so the Mac never sees them as deleted. Identities and field encodings
/// match `ICloudLibraryAdapter` on the Mac, which is what lets each side read the other.
@MainActor @Observable final class Library: ICloudAdapter {
    /// History is off by default, as on the Mac, because it is the largest category.
    var syncHistory = UserDefaults.standard.bool(forKey: "icloud.history") {
        didSet { UserDefaults.standard.set(syncHistory, forKey: "icloud.history"); onEdit() }
    }
    var categories: Set<ICloudCategory> {
        let base: Set<ICloudCategory> = [.profiles, .spaces, .favourites, .pinnedTabs, .sidebarFolders, .bookmarks, .openTabs]
        return syncHistory ? base.union([.history]) : base
    }
    private(set) var items: [String: ICloudItem] = [:] { didSet { kept = [:] } }
    /// What the views read, decoded and sorted once per change to the records rather than on
    /// every redraw or keystroke.
    @ObservationIgnored private var kept: [String: Any] = [:]
    private func once<T>(_ name: String, _ make: ([String: ICloudItem]) -> T) -> T {
        // Read through the observed property, so views reading this still update when records change.
        let items = self.items
        if let value = kept[name] as? T { return value }
        let value = make(items)
        kept[name] = value
        return value
    }
    let deviceID: String
    var deviceName = "iPhone"
    /// This device's open tabs, published as its own `openTabs` records.
    var ownTabs: () -> [RemoteTab] = { [] }
    var onEdit: () -> Void = {}
    /// After synced changes that can remove Spaces, so tabs in one that's gone can move to one that's left.
    var onSpacesChanged: () -> Void = {}
    /// Visits made on this device, as published, that another one deleted.
    var onVisitsDeleted: ([Visit]) -> Void = { _ in }
    nonisolated static let file = Store.directory.appending(path: "library.json")
    private let file = Library.file
    /// The saved library couldn't be read, or went missing, so this one began empty. Kept across launches until
    /// `restore`: captured before that, everything missing would read as deleted here and
    /// iCloud would delete it on every device.
    private(set) var lost = UserDefaults.standard.bool(forKey: "libraryLost")
    /// The saved library is there but couldn't be read in this run (the phone not unlocked yet).
    @ObservationIgnored private var unread = false
    /// Saves asked for, and the last of them on disk: apart while one waits, or failed (a full disk).
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var written = 0
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    private static let disk = DispatchQueue(label: "library", qos: .userInitiated)

    init(deviceID: String) {
        self.deviceID = deviceID
        if let data = Store.read(file) {
            do { items = try JSONDecoder().decode([String: ICloudItem].self, from: data) }
            catch { Store.keepUnreadable(file); setLost(true) }
        } else if FileManager.default.fileExists(atPath: file.path) { unread = true }
        // A sync writes this file before its journal records what was in it: the journal alone means
        // the file went missing, not that anything in it was deleted.
        else if FileManager.default.fileExists(atPath: ICloudJournal.file(in: Store.directory).path) { setLost(true) }
        keepASpace()
    }
    /// There is always a Space to be in, as when the app first opens.
    private func keepASpace() {
        if spaces.isEmpty { put(.spaces, id: Local.space.uuidString, profile: Local.profile, parent: nil, ["name": enc("Personal"), "position": enc(0)]) }
    }

    // MARK: Reading

    private func value<T: Decodable>(_ item: ICloudItem, _ key: String, _ type: T.Type) -> T? {
        item.fields[key].flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func position(_ item: ICloudItem) -> Int { value(item, "position", Int.self) ?? .max }
    private func all(_ category: ICloudCategory) -> [ICloudItem] {
        once("all|\(category.rawValue)") { items in
            items.values.filter { $0.category == category }.map { (position($0), $0) }
                .sorted { ($0.0, $0.1.id) < ($1.0, $1.1.id) }.map(\.1)
        }
    }

    /// Synced profiles in the Mac's order, then this phone's own.
    var spaces: [SpaceRow] { once("spaces", readSpaces) }
    private func readSpaces(_ items: [String: ICloudItem]) -> [SpaceRow] {
        let order = Dictionary(all(.profiles).enumerated().compactMap { index, item in item.profileID.map { ($0, index) } }, uniquingKeysWith: min)
        // The Mac's global Space order, when it has one, wins over per-profile positions.
        let global = items.values.first(where: \.isSpaceOrder).flatMap { value($0, "ids", [UUID].self) } ?? []
        let rank = Dictionary(global.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let rows = all(.spaces).compactMap { item -> SpaceRow? in
            guard let pid = item.profileID, let id = UUID(uuidString: item.id) else { return nil }
            return SpaceRow(id: id, profileID: pid, name: value(item, "name", String.self) ?? "Space",
                            icon: value(item, "icon", String.self), colorHex: value(item, "colorHex", String.self),
                            colors: value(item, "colors", [String].self), tint: value(item, "tint", Double.self),
                            grain: value(item, "grain", Double.self), appearance: value(item, "appearance", String.self))
        }.enumerated().sorted { (order[$0.element.profileID] ?? .max, $0.offset) < (order[$1.element.profileID] ?? .max, $1.offset) }.map(\.element)
        return global.isEmpty ? rows : rows.enumerated().sorted { (rank[$0.element.id] ?? .max, $0.offset) < (rank[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }
    /// Every profile there is; nil when the saved library couldn't be read, so none can be said to be gone.
    var profileIDs: Set<UUID>? {
        lost || unread ? nil : Set((all(.profiles) + all(.spaces)).compactMap { $0.profileID })
    }
    func profileName(_ id: UUID) -> String? {
        all(.profiles).first { $0.profileID == id }.flatMap { value($0, "name", String.self) }
    }
    /// The Spaces a profile's favourites are shared by.
    func spaceIDs(profile: UUID) -> [UUID] { spaces.filter { $0.profileID == profile }.map(\.id) }
    func favourites(profile: UUID) -> [LinkRow] {
        once("favourites|\(profile)") { _ in readFavourites(profile: profile) }
    }
    private func readFavourites(profile: UUID) -> [LinkRow] {
        all(.favourites).filter { $0.profileID == profile }.compactMap { item in
            guard let raw = value(item, "url", String.self), let url = URL(string: raw) else { return nil }
            let host = url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
            return LinkRow(id: item.key, url: url, title: value(item, "customName", String.self) ?? host ?? raw)
        }
    }
    /// Pinned tabs not inside a folder.
    func pinned(space: UUID) -> [LinkRow] { pinnedRows(space: space, folder: nil) }
    private func pinnedRows(space: UUID, folder: UUID?) -> [LinkRow] {
        let filed: [UUID?: [LinkRow]] = once("pins|\(space)") { _ in
            all(.pinnedTabs).filter { $0.parentID == space.uuidString }.reduce(into: [:]) { filed, item in
                if let row = pinnedRow(item) { filed[value(item, "parentFolderID", UUID?.self) ?? nil, default: []].append(row) }
            }
        }
        return filed[folder] ?? []
    }
    private func pinnedRow(_ item: ICloudItem) -> LinkRow? {
        guard let url = value(item, "url", URL.self) else { return nil }
        // An empty name is the Mac's "the page's own title".
        let name = value(item, "customName", String.self).flatMap { $0.isEmpty ? nil : $0 }
        let title = name ?? value(item, "title", String.self)
        return LinkRow(id: item.key, url: url, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host() ?? url.absoluteString)
    }
    /// Every favourite's and pin's address; nil while the saved library is missing.
    var homes: Set<URL>? {
        if lost { return nil }
        return once("homes") { _ in
            Set(all(.favourites).compactMap { value($0, "url", String.self).flatMap(URL.init(string:)) } + all(.pinnedTabs).compactMap { value($0, "url", URL.self) })
        }
    }
    /// This page's pin, whatever folder it's in. A locked folder keeps what it holds to itself.
    func pin(_ url: URL, space: UUID) -> LinkRow? {
        let pins: [URL: LinkRow] = once("pinned|\(space)") { _ in
            all(.pinnedTabs).filter { $0.parentID == space.uuidString && !inLockedFolder($0) }.compactMap(pinnedRow)
                .reduce(into: [:]) { pins, row in if pins[row.url] == nil { pins[row.url] = row } }
        }
        return pins[url]
    }
    /// Whether a favourite, or a pin outside a locked folder, opens this page in this Space.
    func opensFreely(_ url: URL, space: UUID) -> Bool {
        if pin(url, space: space) != nil { return true }
        guard let profile = spaces.first(where: { $0.id == space })?.profileID else { return false }
        return favourites(profile: profile).contains { $0.url == url }
    }
    /// The addresses of the pins in locked folders, in every Space.
    var lockedHomes: Set<URL> {
        once("lockedHomes") { _ in Set(all(.pinnedTabs).filter { inLockedFolder($0) }.compactMap { value($0, "url", URL.self) }) }
    }
    private func inLockedFolder(_ item: ICloudItem, depth: Int = 0) -> Bool {
        guard depth < 10, let parent = value(item, "parentFolderID", UUID?.self) ?? nil,
              let folder = items[ICloudIdentity.recordKey(category: .sidebarFolders, id: parent.uuidString, profileID: item.profileID)] else { return false }
        return value(folder, "requiresAuthentication", Bool.self) == true || inLockedFolder(folder, depth: depth + 1)
    }
    /// The Pinned section's folders, then Today's, nested as on the Mac: at most three levels
    /// (`Pins.maxDepth`), however deep a synced or imported chain goes.
    func folders(space: UUID) -> [FolderRow] { once("folders|\(space)") { _ in folders(space: space, parent: nil, depth: 0) } }
    private func folders(space: UUID, parent: UUID?, depth: Int) -> [FolderRow] {
        guard depth <= MacBackup.maxDepth else { return [] }
        let rows = all(.sidebarFolders).filter {
            $0.parentID == space.uuidString && (value($0, "parentFolderID", UUID?.self) ?? nil) == parent
        }.compactMap { item -> FolderRow? in
            guard let id = UUID(uuidString: item.id), let section = value(item, "section", Int.self), section == 1 || section == 2 else { return nil }
            return FolderRow(id: id, name: value(item, "name", String.self) ?? "Folder",
                             locked: value(item, "requiresAuthentication", Bool.self) == true, today: section == 2,
                             links: pinnedRows(space: space, folder: id), folders: folders(space: space, parent: id, depth: depth + 1),
                             icon: value(item, "icon", String.self).flatMap(Self.folderIcon) ?? "folder",
                             live: Self.liveFilter(item.fields["live"]))
        }
        return rows.filter { !$0.today } + rows.filter(\.today)
    }
    /// A Mac `LiveSource` (`{"github":{"_0":{"filter":…}}}`) as its filter's title.
    static func liveFilter(_ data: Data?) -> String? {
        guard let data, let source = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let github = (source["github"] as? [String: Any])?["_0"] as? [String: Any] else { return nil }
        let filter = ["involved": "Involving Me", "reviewRequested": "Review Requested", "assigned": "Assigned to Me",
                      "created": "Created by Me", "mentioned": "Mentioning Me"][github["filter"] as? String ?? ""] ?? "Pull Requests"
        return (github["repo"] as? String).flatMap { $0.isEmpty ? nil : "\(filter) in \($0.prefix(100))" } ?? filter
    }
    /// A backup's folder glyph: non-ASCII is drawn as text, as the Mac does; a symbol name only if this phone has it.
    static func folderIcon(_ raw: String) -> String? {
        !raw.allSatisfy(\.isASCII) || UIImage(systemName: raw) != nil ? raw : nil
    }
    /// Bookmarks by folder; unfiled ones first under a nil name.
    func bookmarks(profile: UUID) -> [(folder: String?, links: [LinkRow])] {
        once("bookmarks|\(profile)") { _ in readBookmarks(profile: profile) }
    }
    private func readBookmarks(profile: UUID) -> [(folder: String?, links: [LinkRow])] {
        let all = all(.bookmarks).filter { $0.profileID == profile }
        let folders = all.filter { $0.id.hasPrefix("folder:") }
        let pages = all.filter { !$0.id.hasPrefix("folder:") }.compactMap { item -> (String?, LinkRow)? in
            guard let raw = value(item, "url", String.self), let url = URL(string: raw) else { return nil }
            let title = value(item, "title", String.self).flatMap { $0.isEmpty ? nil : $0 } ?? url.host() ?? raw
            return (value(item, "folderID", String?.self) ?? nil, LinkRow(id: item.key, url: url, title: title))
        }
        let loose = pages.filter { folder in !folders.contains { $0.id == "folder:" + (folder.0 ?? "") } }.map(\.1)
        let filed = folders.map { folder in
            (folder: Optional(value(folder, "name", String.self) ?? "Folder"),
             links: pages.filter { "folder:" + ($0.0 ?? "") == folder.id }.map(\.1))
        }.filter { !$0.links.isEmpty }
        return (loose.isEmpty ? [] : [(nil, loose)]) + filed
    }
    func bookmarked(_ url: URL, profile: UUID) -> String? {
        all(.bookmarks).first { $0.profileID == profile && value($0, "url", String.self) == url.absoluteString }?.key
    }
    /// History synced from other devices, newest first.
    var syncedHistory: [Visit] { once("history", readHistory) }
    private func readHistory(_ items: [String: ICloudItem]) -> [Visit] {
        // This device's own visits are already in its local history.
        items.values.filter { $0.category == .history && !$0.id.hasPrefix(deviceID + "|") }.compactMap { visit($0) }.sorted { $0.at > $1.at }
    }
    private func visit(_ item: ICloudItem) -> Visit? {
        guard let raw = value(item, "url", String.self), let url = URL(string: raw), let at = value(item, "at", Double.self) else { return nil }
        // A Mac keeps a page with no name, a text file say, under an empty one.
        return Visit(url: url, title: value(item, "title", String.self).flatMap { $0.isEmpty ? nil : $0 } ?? raw, at: Date(timeIntervalSince1970: at))
    }

    /// Other devices' open tabs, by device name.
    var remoteTabs: [(device: String, tabs: [RemoteTab])] { once("remoteTabs") { _ in readRemoteTabs() } }
    private func readRemoteTabs() -> [(device: String, tabs: [RemoteTab])] {
        let tabs = all(.openTabs).compactMap { try? $0.decode(RemoteTab.self) }.filter { $0.deviceID != deviceID }
        return Dictionary(grouping: tabs, by: \.deviceName).sorted { $0.key < $1.key }
            .map { ($0.key, $0.value.sorted { $0.position < $1.position }) }
    }
    /// Where this phone's tabs are filed on other devices: the Space's profile, else the first synced one.
    /// The Space with this id, Incognito included.
    /// The theme editor's unsaved draft, drawn live behind its sheet; nil when no theme is being edited.
    var themeDraft: SpaceRow?
    func space(_ id: UUID) -> SpaceRow? {
        if let themeDraft, themeDraft.id == id { return themeDraft }
        return id == SpaceRow.incognito.id ? .incognito : spaces.first { $0.id == id }
    }

    func publishingProfile(for space: UUID) -> UUID? {
        guard space != SpaceRow.incognito.id else { return nil }
        if let row = spaces.first(where: { $0.id == space }), !row.isLocal { return row.profileID }
        return all(.profiles).first?.profileID
    }

    // MARK: Editing (same identities and encodings as the Mac)

    private func enc<T: Encodable>(_ value: T) -> Data { try! JSONEncoder().encode(value) }
    private static func stable(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func put(_ category: ICloudCategory, id: String, profile: UUID, parent: String?, _ fields: [String: Data]) {
        let item = ICloudItem(category: category, id: id, profileID: profile, parentID: parent, fields: fields)
        items[item.key] = item
        save(); onEdit()
    }
    func remove(_ key: String) { items[key] = nil; save(); onEdit() }

    /// After the last one: positions have gaps, and a Space's run over its foldered pins too.
    private func nextPosition(_ items: [ICloudItem]) -> Int {
        (items.map(position).filter { $0 < .max }.max() ?? -1) + 1
    }
    /// Only web pages can be kept: a `blob:` page means nothing on another device, and a Mac
    /// refuses the whole sync over one.
    static func canKeep(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }
    func addFavourite(_ url: URL, profile: UUID) {
        let raw = url.absoluteString
        guard Self.canKeep(url), !favourites(profile: profile).contains(where: { $0.url == url }) else { return }
        put(.favourites, id: Self.stable("\(profile)|\(raw)"), profile: profile, parent: nil,
            ["url": enc(raw), "position": enc(nextPosition(all(.favourites).filter { $0.profileID == profile })), "customName": enc(String?.none)])
    }
    func addPinned(_ url: URL, title: String, space: SpaceRow) {
        guard Self.canKeep(url), pin(url, space: space.id) == nil else { return }
        put(.pinnedTabs, id: UUID().uuidString, profile: space.profileID, parent: space.id.uuidString,
            ["url": enc(url), "title": enc(title), "customName": enc(String?.none),
             "position": enc(nextPosition(all(.pinnedTabs).filter { $0.parentID == space.id.uuidString })), "spaceID": enc(space.id), "parentFolderID": enc(UUID?.none)])
    }
    /// Bookmark and history fields are written the way the Mac's Store writes them
    /// (JSONSerialization), so the Mac's read-back is byte-identical and sends no echo.
    private func page(_ url: URL, _ title: String, at: Date) -> [String: Data] {
        // A page can cut its title in the middle of an emoji, and JSONSerialization won't write half of one.
        let title = String(decoding: title.utf8, as: UTF8.self)
        let object: [String: Any] = ["url": url.absoluteString, "title": title, "at": at.timeIntervalSince1970, "kind": "page", "folderID": NSNull()]
        return object.mapValues { try! JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
    }
    /// A visit on this device, published while history sync is on.
    func addVisit(_ url: URL, title: String, profile: UUID, at: Date = .now) {
        guard syncHistory else { return }
        let item = ICloudItem(category: .history, id: "\(deviceID)|\(UUID().uuidString)", profileID: profile, parentID: nil, fields: page(url, title, at: at))
        // `syncedHistory` leaves this device's own visits out, and nothing else reads history.
        let same = kept
        items[item.key] = item
        kept = same
        save(); onEdit()
    }
    /// Clearing history here clears synced history everywhere it syncs.
    func clearSyncedHistory() {
        items = items.filter { $0.value.category != .history }
        save(); onEdit()
    }
    /// Clearing history while history sync is off: only this phone's copies go. Call after
    /// `Sync.forgetHistoryHere`, which keeps the journal from sending their absence as
    /// deletions once history sync is turned back on.
    func forgetSyncedHistoryHere() {
        items = items.filter { $0.value.category != .history }
        save()
    }
    @discardableResult func addSpace(_ name: String, profile: UUID) -> UUID {
        let id = UUID()
        put(.spaces, id: id.uuidString, profile: profile, parent: nil,
            ["name": enc(name), "position": enc(nextPosition(all(.spaces).filter { $0.profileID == profile }))])
        return id
    }
    func renameSpace(_ space: SpaceRow, to name: String) {
        // Only spaces typed: the Space would show no name at all (setTheme keeps the old name the same way).
        guard !name.allSatisfy(\.isWhitespace) else { return }
        editSpace(space) { $0["name"] = enc(name) }
    }

    /// The same fields the Mac's theme editor writes (`Spaces.setThemeColors`): with new
    /// colours its exact P3 palette is dropped, so the Mac reads these hex ones as the theme.
    func setTheme(_ space: SpaceRow) {
        let colors = Array(space.palette.prefix(3))
        let old = spaces.first { $0.id == space.id }?.palette ?? []
        // The editor shows Vane's own colour for a Space without one; left alone, that isn't a choice.
        let recoloured = colors != Array((old.isEmpty ? [SpaceRow.plainHex] : old).prefix(3))
        editSpace(space) { fields in
            if recoloured {
                fields["colors"] = colors.isEmpty ? nil : enc(colors)
                fields["colorHex"] = colors.first.map(enc)
                fields["themePalette"] = nil; fields["themeHarmony"] = nil
            }
            fields["tint"] = space.tint.map(enc)
            fields["grain"] = space.grain.map(enc)
            fields["appearance"] = space.appearance.map(enc)
            fields["icon"] = space.icon.flatMap { $0.isEmpty ? nil : enc($0) }
            if !space.name.allSatisfy(\.isWhitespace) { fields["name"] = enc(space.name) }
        }
    }
    private func editSpace(_ space: SpaceRow, _ change: (inout [String: Data]) -> Void) {
        guard var item = items[ICloudIdentity.recordKey(category: .spaces, id: space.id.uuidString, profileID: space.profileID)] else { return }
        change(&item.fields)
        items[item.key] = item; save(); onEdit()
    }
    /// A favourite's or pinned tab's own name; nil goes back to the page's.
    func setCustomName(_ key: String, to name: String?) {
        guard var item = items[key] else { return }
        // Only spaces typed counts as cleared, or the row would show no name at all.
        item.fields["customName"] = enc(name.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 })
        items[key] = item; save(); onEdit()
    }
    /// Deleting a Space takes its pinned tabs with it, here and on every synced device.
    /// Other devices' open tabs are theirs to publish, so they stay.
    func deleteSpace(_ space: SpaceRow) {
        items = items.filter { $0.value.parentID != space.id.uuidString || $0.value.category == .openTabs }
        remove(ICloudIdentity.recordKey(category: .spaces, id: space.id.uuidString, profileID: space.profileID))
    }

    // MARK: ICloudAdapter

    private func isOwnTab(_ item: ICloudItem) -> Bool { item.category == .openTabs && item.id.hasPrefix(deviceID + "|") }

    func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        guard !lost else { throw ICloudFailure.storage("Vane couldn't read its library, so nothing was synced.") }
        // The next launch reads the disk: anything synced but not on it would look deleted then.
        if written != revision { try await write() }
        // A page kept before `canKeep` goes, here and from iCloud.
        var out = items.values.filter { item in
            enabled.contains(item.category) && item.profileID != Local.profile && !isOwnTab(item)
                && !([.favourites, .pinnedTabs].contains(item.category) && value(item, "url", URL.self).map(Self.canKeep) == false)
        }
        if enabled.contains(.openTabs) {
            out += try ownTabs().map { tab in
                ICloudItem(category: .openTabs, id: tab.id, profileID: tab.profileID, parentID: tab.spaceID?.uuidString, fields: try ICloudItem.encodedFields(tab))
            }
        }
        return out
    }

    func apply(_ incoming: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        // Every sync brings every record: one assignment, and none when nothing changed.
        var items = items
        var visits: [Visit] = []
        let own = deviceID + "|"
        for item in deleted where enabled.contains(item.category) {
            guard let old = items.removeValue(forKey: item.key) else { continue }
            if old.category == .history, old.id.hasPrefix(own), let made = visit(old) { visits.append(made) }
        }
        for item in incoming where enabled.contains(item.category) && !isOwnTab(item) && item.profileID != Local.profile {
            let base = ICloudApplyContext.baseline[item.key]
            guard let current = items[item.key] else {
                // Removed here while the exchange was in flight: the next capture sends the deletion.
                if base == nil { items[item.key] = item }
                continue
            }
            // Keep fields edited here since the capture; take everything else from iCloud.
            var merged = item
            if let base, current.fields != base.fields {
                merged.fields = current.fields.merging(ICloudApplyContext.reconcile(item, current: current.fields).fields) { _, new in new }
            }
            items[item.key] = merged
        }
        if items != self.items { self.items = items; save() }
        if !visits.isEmpty { onVisitsDeleted(visits) }
        keepASpace()
        onSpacesChanged()
    }

    /// Adds a Mac backup's records (`MacBackup`) that this phone doesn't have, and returns
    /// them. A record already here, or one iCloud has seen and this phone since deleted
    /// (`known`), is left alone, so an import never rolls back a name, a move or a deletion,
    /// and importing again adds nothing.
    func importBackup(_ records: [ICloudItem], known: Set<String> = []) -> [ICloudItem] {
        var added = records.filter {
            categories.contains($0.category) && $0.profileID != Local.profile && items[$0.key] == nil && !known.contains($0.key)
        }
        let folders = Set(added.filter { $0.category == .sidebarFolders }.map(\.key)).union(items.keys)
        for index in added.indices where added[index].category == .sidebarFolders || added[index].category == .pinnedTabs {
            // Filed in a folder that wasn't added (one deleted here): at the top of the section instead.
            guard let parent = value(added[index], "parentFolderID", UUID?.self) ?? nil,
                  !folders.contains(ICloudIdentity.recordKey(category: .sidebarFolders, id: parent.uuidString, profileID: added[index].profileID))
            else { continue }
            added[index].fields["parentFolderID"] = enc(UUID?.none)
        }
        for item in added { items[item.key] = item }
        save(); onEdit()
        return added
    }

    /// After an Apple Account change or a removal on another device: synced copies go, local ones stay.
    func dropSynced(_ categories: Set<ICloudCategory>) {
        items = items.filter { !categories.contains($0.value.category) || $0.value.profileID == Local.profile }
        Store.forgetUnreadable(file)
        keepASpace()
        save()
        onSpacesChanged()
        // The journal has forgotten them already: read back by the next launch, they would be sent as new.
        flush()
    }

    private func setLost(_ on: Bool) { lost = on; UserDefaults.standard.set(on, forKey: "libraryLost") }
    /// After the saved library couldn't be read: the sync journal's copy of every synced record, back in place.
    func restore(_ records: [ICloudItem]) {
        items.merge(records.map { ($0.key, $0) }) { mine, _ in mine }
        setLost(false)
        save()
        onSpacesChanged()
    }

    // ponytail: rewrites the whole file, once per burst of edits and off the main thread; with
    // history sync on that is every visit. SQLite if large synced histories need more.
    private func save() {
        revision += 1
        guard writeTask == nil else { return }
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            self?.writeTask = nil
            try? await self?.write()
        }
    }
    private func write() async throws {
        let (items, file, revision) = (items, file, revision)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            Self.disk.async { done.resume(with: Result { try Store.write(JSONEncoder().encode(items), to: file) }) }
        }
        written = max(written, revision)
    }
    /// Leaving the app: what is waiting is on disk before iOS may suspend it.
    func flush() {
        guard written != revision else { return }
        let (items, file) = (items, file)
        if (try? Self.disk.sync { try Store.write(JSONEncoder().encode(items), to: file) }) != nil { written = revision }
    }
}
