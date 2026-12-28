import vane
import VaneAI
import VaneCore
import VanePasswords
import VaneSpaceTools
import Foundation
import Combine
import CryptoKit

struct ICloudRemoteTab: Codable, Equatable, Identifiable, Sendable {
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

/// Portable completed-download metadata deliberately has no file URL or grant API.
struct ICloudRemoteDownload: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var deviceID: String
    var deviceName: String
    var profileID: UUID
    var source: URL?
    var name: String
    var size: Int64
    var completed: Date
}

@MainActor package final class ICloudLibraryAdapter: ObservableObject, ICloudAdapter {
    package let categories: Set<ICloudCategory> = [.profiles, .spaces, .favourites, .pinnedTabs, .sidebarFolders,
        .bookmarks, .history, .openTabs, .recentlyClosedTabs, .spaceTemplates, .downloadHistory]
    @Published private(set) var remoteTabs: [ICloudRemoteTab] = []
    @Published private(set) var remoteRecentlyClosedTabs: [ICloudRemoteTab] = []
    @Published private(set) var remoteDownloads: [ICloudRemoteDownload] = []
    let directory: URL
    let profiles: ProfileManager
    private let defaults: UserDefaults
    private let deviceID: String
    private let deviceName: String
    private let storeProvider: ((UUID) -> Store)?
    private var stores: [UUID: Store] = [:]
    private var spacesCache: [UUID: (revision: Int, spaces: [Space])] = [:]
    private var remoteLoaded = false
    /// This account's `remoteFile` is not there, or cannot be read. Its rows are lost, not deleted.
    var remoteLost = false
    private var accountNamespace: String?
    private var remoteItems: [ICloudItem] = []
    /// Each pinned tab's title here as of the last capture; see `settledTitle`.
    private var ownTitles: [String: String] = [:]
    /// Each Today folder's place among this Mac's own, likewise; see `settledPlace`.
    private var ownPlaces: [String: Int] = [:]
    private var deletedProfiles = Set<UUID>()
    private var deletedSpaces = Set<String>()

    package init(directory: URL = Store.directory, defaults: UserDefaults = .vane, deviceID: String,
         deviceName: String = Host.current().localizedName ?? "Mac", profiles: ProfileManager? = nil,
         storeProvider: ((UUID) -> Store)? = nil) {
        self.directory = directory; self.defaults = defaults; self.deviceID = deviceID; self.deviceName = deviceName
        self.profiles = profiles ?? (directory.standardizedFileURL == Store.directory.standardizedFileURL
            ? ProfileManager.shared : ProfileManager(directory: directory, sandboxed: true))
        self.storeProvider = storeProvider
    }

    func localStore(for id: UUID) -> Store {
        if let storeProvider { return storeProvider(id) }
        if !profiles.sandboxed { return Store.store(for: id) }
        if let existing = stores[id] { return existing }
        let store = Store(path: ProfileManager.dbURL(for: id, in: directory).path, profileID: id)
        stores[id] = store; return store
    }

    /// Opaque, committed ancestor identities. Absence becomes a fence only in the
    /// journal after this complete inventory succeeds; it contains no parent payload.
    func ancestorInventory() async throws -> [ICloudDeletionFence] {
        while true {
            try ICloudApplyContext.check()
            try await captureBarrier()
            let profileIDs = profiles.profiles.map(\.id).filter { $0 != Profile.incognito.id }
            let revision = profiles.spacesRevision
            let directory = directory
            let result: Result<[ICloudDeletionFence], Error> = await SessionPersistence.shared.perform {
                Result {
                    var inventory = profileIDs.map { ICloudDeletionFence(kind: .profile, profileID: $0, id: $0.uuidString) }
                    for profileID in profileIDs {
                        let file = ProfileManager.spacesURL(for: profileID, in: directory)
                        let spaces: [Space]
                        do { spaces = try JSONDecoder().decode([Space].self, from: Data(contentsOf: file)) }
                        catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
                        guard spaces.allSatisfy({ $0.profileID == profileID }), Set(spaces.map(\.id)).count == spaces.count else { throw CocoaError(.fileReadCorruptFile) }
                        inventory += spaces.map { ICloudDeletionFence(kind: .space, profileID: profileID, id: $0.id.uuidString) }
                    }
                    return inventory
                }
            }
            try ICloudApplyContext.check()
            guard profiles.profiles.map(\.id).filter({ $0 != Profile.incognito.id }) == profileIDs,
                  profiles.spacesRevision == revision else { continue }
            return try result.get()
        }
    }

    /// Other Macs' observations and dependency tombstones never cross Apple Accounts.
    /// Previous files remain quarantined locally and are not admitted to a new account.
    func setAccountNamespace(_ account: String) throws {
        let namespace = stable(account)
        guard accountNamespace != namespace else { return }
        accountNamespace = namespace; remoteLoaded = false
        remoteItems = []; deletedProfiles = []; deletedSpaces = []
        remoteTabs = []; remoteRecentlyClosedTabs = []; remoteDownloads = []
        try loadRemote()
    }

    private func fields<T: Encodable>(_ value: T) throws -> [String: Data] { try ICloudItem.encodedFields(value) }
    private func data<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
    private func field<T: Decodable>(_ item: ICloudItem, _ key: String, _ type: T.Type) throws -> T {
        guard let bytes = item.fields[key] else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(type, from: bytes)
    }
    /// `original`: the record as it arrived, when `item` is a patch of it. An optional field
    /// it no longer has was cleared on the other device (a Space back to "Follow browser").
    private func merging<T: Codable>(_ item: ICloudItem, into value: T, original: ICloudItem? = nil) throws -> T {
        var object = try fields(value)
        var current = object
        // Routing metadata isn't part of the Codable native value. Its actual value
        // is reconciled by the category owner; leave it unchanged in this generic pass.
        for key in ["position", "spaceID", "section", "parentFolderID"] {
            current[key] = ICloudApplyContext.baseline[item.key]?.fields[key]
        }
        object.merge(ICloudApplyContext.reconcile(item, current: current).fields) { _, remote in remote }
        if let original, let before = ICloudApplyContext.baseline[item.key]?.fields {
            for (key, old) in before where original.fields[key] == nil && !Self.localSpaceFields.contains(key) && object[key] == old {
                object[key] = nil
            }
        }
        return try ICloudItem(category: item.category, id: item.id, profileID: item.profileID,
            parentID: item.parentID, fields: object).decode(T.self)
    }
    /// Never taken from a Space's record: each has a category of its own, or none.
    private static let localSpaceFields: Set<String> = ["tabURLs", "pinnedURLs", "pinnedTabURLs", "layout", "id", "profileID"]
    private func spaceFenceKey(_ profile: UUID, _ id: UUID) -> String {
        ICloudDeletionFence(kind: .space, profileID: profile, id: id.uuidString).key
    }

    func applyAncestorFences(_ fences: [ICloudDeletionFence], enabled: Set<ICloudCategory>) throws {
        try ICloudApplyContext.check()
        try loadRemote()
        let checkpoint = remoteCheckpoint()
        var committed = false
        defer { if !committed { restoreRemote(checkpoint) } }
        for fence in fences { try fence.validate() }
        for fence in fences {
            switch fence.kind {
            case .profile:
                deletedProfiles.insert(fence.profileID)
                remoteItems.removeAll { enabled.contains($0.category) && $0.profileID == fence.profileID }
            case .space:
                guard let sid = UUID(uuidString: fence.id) else { throw CocoaError(.fileReadCorruptFile) }
                deletedSpaces.insert(spaceFenceKey(fence.profileID, sid))
                remoteItems.removeAll { enabled.contains($0.category) && $0.profileID == fence.profileID && $0.parentID.flatMap(UUID.init(uuidString:)) == sid }
            }
        }
        // Only opaque admission fences change here. Selected descendant tombstones
        // flow through their owners; disabled native parent payload stays untouched.
        try ICloudApplyContext.check()
        try saveRemote(); try publishRemote()
        committed = true
    }

    private func stable(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func web(_ url: URL?) -> Bool { url.map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } ?? false }
    /// An open or closed tab's address. Leaves out one too long for a link.
    private func sendable(_ address: String) -> Bool { URL(string: address).map { web($0) && !$0.isTooLongToKeep } ?? false }
    /// A `sendable` address as another device gets it.
    private func handed(_ address: String) -> URL { let url = URL(string: address)!; return url.withoutSignIn ?? url }
    /// Every Mac has its own title for a pin ("Inbox (3)" on one, "Inbox (5)" on the other).
    /// Only a title that changed here goes out, or two Macs would answer each other forever.
    private func settledTitle(_ item: ICloudItem) throws -> ICloudItem {
        let own = try field(item, "title", String.self)
        defer { ownTitles[item.key] = own }
        guard ownTitles[item.key] ?? own == own, let known = ICloudPreferencesAdapter.extensionBaseline[item.key],
              known.fields["url"] == item.fields["url"],
              let title = try? field(known, "title", String.self), !title.isEmpty else { return item }
        var item = item
        item.fields["title"] = known.fields["title"]
        return item
    }
    /// Today's tabs are each Mac's own, so its folders have a different place on each. Only a
    /// folder that moved here sends its place, or two Macs would answer each other forever.
    private func settledPlace(_ item: ICloudItem, _ own: Int) -> ICloudItem {
        defer { ownPlaces[item.key] = own }
        guard ownPlaces[item.key] ?? own == own,
              let known = ICloudPreferencesAdapter.extensionBaseline[item.key]?.fields["position"] else { return item }
        var item = item
        item.fields["position"] = known
        return item
    }
    /// Which rows of a section iCloud has too, and so which ones a position there counts: the
    /// folders and, among pinned tabs, web pages. An Easel or a tab in Today is this Mac's own.
    private func shared(_ shape: Pins, _ kind: TabKind, in space: Space) -> [Bool] {
        let urls = Dictionary((space.layout?.tabs ?? []).map { ($0.id.uuidString, $0.savedURL) }, uniquingKeysWith: { first, _ in first })
        return shape.entries.map { row in row.tab.map { kind == .pinned && web(urls[$0] ?? URL(string: $0)) } ?? true }
    }
    /// Where the row with `rank` shared rows above it goes in the whole list.
    private static func index(_ rank: Int, among shared: [Bool]) -> Int {
        shared.indices.filter { shared[$0] }.dropFirst(max(0, rank)).first ?? shared.count
    }
    private static func rank(_ index: Int, among shared: [Bool]) -> Int { shared.prefix(index).count { $0 } }

    /// A new Mac's one empty Space, made at its first launch.
    func untouchedFirstSpace() -> String? {
        guard !profiles.sandboxed, let first = profiles.spaces(for: ProfileManager.defaultID).first,
              profiles.spaces(for: ProfileManager.defaultID).count == 1,
              // As `Spaces.firstSpace` made it.
              first.icon == "cloud", first.colors == nil, first.appearance == nil, first.tint == nil, first.grain == nil,
              first.colorHex == profiles.profiles.first(where: { $0.id == ProfileManager.defaultID })?.colorHex else { return nil }
        return Spaces.emptyPlaceholder(in: ProfileManager.defaultID).flatMap(mark)
    }
    /// Its id, name and look: with another one, it is the person's own.
    private func mark(_ id: UUID) -> String? {
        profiles.spaces(for: ProfileManager.defaultID).first { $0.id == id }.map {
            ([$0.id.uuidString, $0.name, $0.icon ?? "", $0.appearance ?? ""] + ($0.colors ?? [$0.colorHex ?? ""])).joined(separator: " ")
        }
    }
    /// iCloud had Spaces for the profile: the empty one goes, or every new Mac would add one more to them all.
    func dropFirstSpace(_ mark: String) {
        guard let id = UUID(uuidString: String(mark.prefix(36))), self.mark(id) == mark,
              profiles.spaces(for: ProfileManager.defaultID).count > 1, Spaces.isEmpty(id, in: ProfileManager.defaultID) else { return }
        Spaces.delete(id, in: ProfileManager.defaultID)
    }

    private func shape(_ kind: TabKind, space: Space) throws -> Pins {
        if let layout = space.layout { return kind == .pinned ? layout.pins : layout.today }
        guard let bytes = defaults.data(forKey: TabStore.shapeKey(kind, space: space.id, profileID: space.profileID)) else { return Pins() }
        return try JSONDecoder().decode(Pins.self, from: bytes)
    }
    /// Open-tab metadata is a public preview on other Macs. Never publish protected
    /// occurrences, even while this Mac holds an unlock grant. Legacy shapes use URLs.
    private func canPublish(_ row: Session.Entry, in spaces: [Space]) throws -> Bool {
        // Identity resolves the occurrence even when a session has no Space association.
        let identified = spaces.flatMap { space in
            (space.layout?.tabs ?? []).filter { $0.id.uuidString == row.id }.map { (space, $0) }
        }
        if !identified.isEmpty {
            for (space, page) in identified {
                let outline = try shape(page.kind, space: space)
                if !outline.lockedFolders(for: page.id.uuidString, unlocked: []).isEmpty { return false }
            }
            return true
        }
        // Favourites have no folder outline. A protected pin on the same URL is a
        // different occurrence, including when this session predates layout identities.
        if row.kind == .favourite { return true }
        let kinds = row.kind.map { [$0] } ?? [.pinned, .today]
        for space in spaces {
            for kind in kinds {
                let names: [String]
                if let layout = space.layout {
                    names = layout.tabs.filter {
                        $0.kind == kind && ($0.url.absoluteString == row.url
                            || $0.savedURL.absoluteString == (row.home ?? row.url))
                    }.map { $0.id.uuidString }
                } else {
                    names = [row.id, row.url, row.home].compactMap { $0 }
                }
                let outline = try shape(kind, space: space)
                if names.contains(where: { !outline.lockedFolders(for: $0, unlocked: []).isEmpty }) { return false }
            }
        }
        return true
    }
    private func committedSpaces(for profileID: UUID) throws -> [Space] {
        if let cached = spacesCache[profileID], cached.revision == profiles.spacesRevision { return cached.spaces }
        let spaces = try profiles.committedICloudSpaces(for: profileID)
        spacesCache[profileID] = (profiles.spacesRevision, spaces)
        return spaces
    }
    private func saveSpaces(_ spaces: [Space], for profileID: UUID) throws -> Bool {
        try ICloudApplyContext.check()
        guard profiles.saveSpaces(spaces, for: profileID) else { return false }
        spacesCache[profileID] = (profiles.spacesRevision, spaces)
        return true
    }
    private func captureBarrier() async throws {
        guard !ICloudApplyContext.identitiesOnly else { return }
        if !profiles.sandboxed, !Session.enqueueSave() { throw CocoaError(.fileWriteUnknown) }
        await profiles.waitForTransactions()
        await PendingSessionTransactions.drain()
        guard await SessionPersistence.shared.flush() else { throw CocoaError(.fileWriteUnknown) }
        try profiles.commitICloudProfiles()
    }

    /// Where this apply's pinned folders belong, by Space. See `settleFolders`.
    private var folderPlaces: [UUID: (profile: UUID, places: [UUID: Int])] = [:]

    private func ensureLayout(_ original: Space) throws -> Space {
        if original.layout != nil { return original }
        var space = original
        let pinShape = try shape(.pinned, space: space), todayShape = try shape(.today, space: space)
        // Like a layout saved from the tab strip, blank, file and local document tabs are
        // left out and counted, so the rest of the Space can still sync. The URL lists
        // drop them too: capture pairs pinned pages with `pinnedTabURLs` by position.
        let before = space.tabURLs.count + (space.pinnedTabURLs?.count ?? 0)
        space.tabURLs = space.tabURLs.filter { TabAddress.restorable($0) }
        space.pinnedTabURLs = space.pinnedTabURLs?.filter { TabAddress.restorable($0) }
        // An open window's own rows, or its next save would trade the identities made up here
        // for them: every pin deleted and added again, for every Mac.
        if !profiles.sandboxed, let live = TabStore.all.lazy.compactMap({ $0.workspaceLayout(of: original) }).first(where: { $0.matches(space) }) {
            space.layout = live
            return space
        }
        var layout = SpaceLayout(tabs: [], pins: Pins(), today: Pins(), splits: [], selected: nil).reconciled(with: space)
        layout.omitted += before - layout.tabs.count
        // Legacy shapes name tabs by URL. Each section hands out its own pages in order,
        // so a URL listed twice, or both pinned and open, names a distinct page each time.
        func rename(_ shape: Pins, _ kind: TabKind) -> Pins {
            var queues = Dictionary(grouping: layout.tabs.filter { $0.kind == kind }, by: { $0.savedURL.absoluteString })
                .mapValues { $0.map(\.id.uuidString) }
            return shape.mapped { name in
                guard var queue = queues[name], !queue.isEmpty else { return nil }
                let id = queue.removeFirst(); queues[name] = queue
                return id
            }
        }
        layout.pins = rename(pinShape, .pinned); layout.today = rename(todayShape, .today)
        layout.pins.sync(tabs: layout.tabs.filter { $0.kind == .pinned }.map { $0.id.uuidString })
        layout.today.sync(tabs: layout.tabs.filter { $0.kind == .today }.map { $0.id.uuidString })
        try layout.validate(); space.layout = layout
        return space
    }

    package func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        spacesCache.removeAll()
        try ICloudApplyContext.check()
        try await captureBarrier()
        try ICloudApplyContext.check()
        var out: [ICloudItem] = []
        for (position, profile) in profiles.profiles.enumerated() where profile.id != Profile.incognito.id {
            let pid = profile.id
            let placeholderProfile = try profiles.isICloudPlaceholder(pid, category: "profiles")
            if enabled.contains(.profiles), !placeholderProfile || profile.name != "Synced profile" || profile.colorHex != "#6E7DD2" {
                var f = try fields(profile); f["position"] = try data(position)
                out.append(ICloudItem(category: .profiles, id: pid.uuidString, profileID: pid, parentID: nil, fields: f))
            }
            if !enabled.isDisjoint(with: [.bookmarks, .history]) {
                out += try await localStore(for: pid).captureICloud(enabled, profile: pid, namespace: accountNamespace ?? "",
                                                                     identitiesOnly: ICloudApplyContext.identitiesOnly)
            }
            let needsSpaces: Set<ICloudCategory> = [.spaces, .pinnedTabs, .sidebarFolders]
            if !enabled.isDisjoint(with: needsSpaces) {
                let originals = try committedSpaces(for: pid)
                // Identities alone take no layout: one made here would be new, never saved,
                // and its pinned tabs' identities would match nothing.
                let spaces = enabled.contains(.pinnedTabs) && !ICloudApplyContext.identitiesOnly ? try originals.map(ensureLayout) : originals
                if spaces != originals {
                    guard try saveSpaces(spaces, for: pid) else { throw CocoaError(.fileWriteUnknown) }
                }
                for (index, space) in spaces.enumerated() {
                    let placeholderSpace = try profiles.isICloudPlaceholder(space.id, category: "spaces", profileID: pid)
                    if enabled.contains(.spaces), !placeholderSpace || space.name != "Synced Space" || space.colorHex != nil || space.icon != nil || space.colors != nil {
                        var f = try fields(space)
                        for key in ["tabURLs", "pinnedURLs", "pinnedTabURLs", "layout", "profileID", "id"] { f[key] = nil }
                        f["position"] = try data(index)
                        out.append(ICloudItem(category: .spaces, id: space.id.uuidString, profileID: pid, parentID: nil, fields: f))
                    }
                    for kind in [TabKind.pinned, .today] {
                        let shape = try shape(kind, space: space)
                        if enabled.contains(.sidebarFolders) {
                            let shared = shared(shape, kind, in: space)
                            for (order, entry) in shape.entries.enumerated() {
                                guard let folder = entry.folder else { continue }
                                let place = Self.rank(order, among: shared)
                                if try profiles.isICloudPlaceholder(folder.id, category: "folders", profileID: pid), folder.name == "Synced folder" { continue }
                                var f = try fields(folder)
                                f["spaceID"] = try data(space.id); f["section"] = try data(kind.rawValue); f["position"] = try data(place)
                                f["parentFolderID"] = try data(entry.parent)
                                // Owned live definitions contain URLs and portable filters, never credentials.
                                f["owned"] = nil; f["dismissed"] = nil
                                let item = ICloudItem(category: .sidebarFolders, id: folder.id.uuidString, profileID: pid, parentID: space.id.uuidString, fields: f)
                                out.append(kind == .today ? settledPlace(item, place) : item)
                            }
                        }
                        if kind == .pinned && enabled.contains(.pinnedTabs) {
                            let pages = space.layout?.tabs.filter { $0.kind == .pinned }
                            var position = -1
                            for (order, url) in (space.pinnedTabURLs ?? []).enumerated() where web(url) {
                                position += 1
                                let page = pages.flatMap { $0.indices.contains(order) ? $0[order] : nil }
                                let identity = page?.id.uuidString ?? stable("\(pid)|\(space.id)|\(url)|\(order)")
                                let parent = shape.entries.first { $0.tab == page?.id.uuidString || $0.tab == url.absoluteString }?.parent
                                let f: [String: Data] = ["url": try data(url), "title": try data(page?.title ?? ""),
                                    "customName": try data(page?.customName), "position": try data(position), "spaceID": try data(space.id), "parentFolderID": try data(parent)]
                                out.append(try settledTitle(ICloudItem(category: .pinnedTabs, id: identity, profileID: pid, parentID: space.id.uuidString, fields: f)))
                            }
                        }
                    }
                }
            }
            if enabled.contains(.favourites) {
                let urls = defaults.stringArray(forKey: TabStore.defaultsKey(.favourite, pid)) ?? []
                let names = defaults.dictionary(forKey: ProfileManager.defaultsKey("tidyTitleOverrides", pid)) as? [String: String]
                // A page can be there twice, and is one record; an Easel is not one at all.
                var seen = Set<String>()
                for raw in urls where web(URL(string: raw)) && !seen.contains(raw) {
                    let index = seen.count
                    seen.insert(raw)
                    // A locked row's name at the same url stays with that row.
                    let name = URL(string: raw).map { TidyTitles.shadowsLockedRow($0, in: pid, besides: nil) } == true ? nil : names?[raw]
                    out.append(ICloudItem(category: .favourites, id: stable("\(pid)|\(raw)"), profileID: pid, parentID: nil,
                        fields: ["url": try data(raw), "position": try data(index), "customName": try data(name)]))
                }
            }
            if enabled.contains(.spaceTemplates) {
                for template in try WorkspaceTemplates(manager: profiles).load(profile: pid) {
                    out.append(ICloudItem(category: .spaceTemplates, id: template.id.uuidString, profileID: pid, parentID: nil, fields: try fields(template)))
                }
            }
            if enabled.contains(.openTabs) {
                let spaces = try committedSpaces(for: pid)
                let file = ProfileManager.sessionURL(for: pid, in: directory)
                if FileManager.default.fileExists(atPath: file.path) {
                    // The list saved before a damaged one will do, or nothing at all would sync until the profile is opened.
                    guard let loaded = Session.load(file) else { throw CocoaError(.fileReadCorruptFile) }
                    // Favourites (and a Space shown in two windows) are one tab listed in
                    // every window that shows it. It is one record, from the first window.
                    var published = Set<String>()
                    for (window, rows) in loaded.snapshot.windows.enumerated() {
                        let spaceID = loaded.snapshot.spaces.indices.contains(window) ? loaded.snapshot.spaces[window] : nil
                        let candidates = spaceID.flatMap { id in spaces.first { $0.id == id } }.map { [$0] } ?? spaces
                        for (index, row) in rows.enumerated() where sendable(row.url) {
                            guard try canPublish(row, in: candidates) else { continue }
                            let tab = ICloudRemoteTab(id: "\(deviceID)|\(pid)|\(row.id ?? stable("\(window)|\(index)|\(row.url)"))", deviceID: deviceID, deviceName: deviceName, profileID: pid,
                                spaceID: spaceID,
                                url: handed(row.url), title: row.title ?? "", position: index, at: nil)
                            guard published.insert(tab.id).inserted else { continue }
                            out.append(ICloudItem(category: .openTabs, id: tab.id, profileID: pid, parentID: tab.spaceID?.uuidString, fields: try fields(tab)))
                        }
                    }
                }
            }
            if enabled.contains(.recentlyClosedTabs), let bytes = defaults.data(forKey: ProfileManager.defaultsKey("archivedTabs", pid)) {
                for (index, row) in try JSONDecoder().decode([Archive.Entry].self, from: bytes).enumerated() where sendable(row.url) {
                    let tab = ICloudRemoteTab(id: "\(deviceID)|\(pid)|\(stable(row.url))", deviceID: deviceID, deviceName: deviceName, profileID: pid, spaceID: row.space, url: handed(row.url), title: row.title,
                        // The newest first, by a number that stays the row's own: its place in the list
                        // moves with every tab closed after it, and each time all of them were sent again.
                        position: Int(exactly: -row.at.timeIntervalSince1970.rounded()) ?? index, at: row.at)
                    out.append(ICloudItem(category: .recentlyClosedTabs, id: tab.id, profileID: pid, parentID: row.space?.uuidString, fields: try fields(tab)))
                }
            }
            if enabled.contains(.downloadHistory) {
                for row in try Downloads.committedICloudHistory(profileID: pid, directory: directory) where ["done", "missing"].contains(row.state) && row.completed != nil {
                    guard row.source == nil || web(row.source) else { continue }
                    let record = ICloudRemoteDownload(id: "\(deviceID)|\(pid)|\(row.id)", deviceID: deviceID, deviceName: deviceName,
                        profileID: pid, source: row.source?.isTooLongToKeep == false ? row.source?.withoutSignIn : nil, name: URL(fileURLWithPath: row.name).lastPathComponent,
                        size: max(0, row.total), completed: row.completed!)
                    out.append(ICloudItem(category: .downloadHistory, id: record.id, profileID: pid, parentID: nil, fields: try fields(record)))
                }
            }
        }
        // The global Space order: one record for every profile, and none while there is no
        // order, so a Mac that never reordered cannot overwrite another Mac's with nothing.
        if enabled.isSuperset(of: ICloudItem.spaceOrderCategories), !profiles.spaceOrder.isEmpty {
            out.append(ICloudItem(category: .sidebarFolders, id: ICloudItem.spaceOrderID, profileID: nil, parentID: nil,
                fields: ["ids": try data(profiles.spaceOrder)]))
        }
        // Remote device-owned entries are retained in capture so baseline diffing cannot
        // interpret a device's local list as deletion of another Mac's observations.
        guard !ICloudApplyContext.identitiesOnly else { return out }
        try loadRemote()
        let own = Set(out.map(\.key))
        out += remoteItems.filter { enabled.contains($0.category) && !own.contains($0.key) }
        return out
    }

    package func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        spacesCache.removeAll()
        // What the Spaces menu shows: Spaces, their order, and profiles. Even an apply that fails
        // halfway has saved some of them.
        func menuRows() -> [String] {
            guard !profiles.sandboxed else { return [] }
            return profiles.profiles.flatMap { profile in
                ["\(profile.id) \(profile.name)"] + profiles.spaces(for: profile.id).map { "\($0.id) \($0.name)" }
            } + profiles.spaceOrder.map(\.uuidString) + [profiles.active.id.uuidString]
        }
        let listed = menuRows()
        defer { if menuRows() != listed { rebuild() } }
        try ICloudApplyContext.check()
        try await captureBarrier()
        try ICloudApplyContext.check()
        try loadRemote()
        let checkpoint = remoteCheckpoint(), remoteRows = Set(remoteItems.map(\.key))
        var remoteCommitted = false
        defer { if !remoteCommitted { restoreRemote(checkpoint) } }
        // Decide now whether the remote Space order wins: the Spaces applied below settle
        // into the local order as they land, which would read as a local edit afterwards.
        // It is saved last, once every Space it names in this batch exists. An order that
        // is already this Mac's is left alone, so that settling is not undone, and one that
        // cannot be read is skipped rather than failing every other record with it. A
        // deleted one (an older build's doing, see `ICloudItem.isSpaceOrder`) is not in
        // `items`, and takes no order away: the loops below skip a record with no profile.
        var spaceOrder: [UUID]?
        if enabled.isSuperset(of: ICloudItem.spaceOrderCategories), let item = items.first(where: \.isSpaceOrder) {
            let current = profiles.spaceOrder.isEmpty ? [:] : ["ids": try data(profiles.spaceOrder)]
            if let bytes = ICloudApplyContext.reconcile(item, current: current).fields["ids"],
               let ids = (try? JSONDecoder().decode([UUID].self, from: bytes)).map(ProfileManager.validSpaceOrder),
               ids != profiles.spaceOrder { spaceOrder = ids }
        }
        // Dependency deletion is authoritative even if a descendant switch is off.
        for item in deleted where enabled.contains(item.category) && item.category == .profiles {
            try ICloudApplyContext.check()
            guard let id = UUID(uuidString: item.id), id != Profile.incognito.id else { throw CocoaError(.fileReadCorruptFile) }
            if profiles.profiles.contains(where: { $0.id == id }) {
                if profiles.profiles.count == 1 {
                    _ = profiles.create(name: "Personal")
                    try profiles.commitICloudProfiles()
                }
                guard await profiles.deleteAsync(id) else { throw CocoaError(.fileWriteUnknown) }
            }
            deletedProfiles.insert(id); remoteItems.removeAll { $0.profileID == id }
        }
        for item in deleted where enabled.contains(item.category) && item.category == .spaces {
            try ICloudApplyContext.check()
            guard let pid = item.profileID, let sid = UUID(uuidString: item.id) else { throw CocoaError(.fileReadCorruptFile) }
            // A deleted profile's Spaces went with it, and its Spaces file refuses writes.
            if profiles.profiles.contains(where: { $0.id == pid }) {
                let all = try committedSpaces(for: pid)
                guard try saveSpaces(all.filter { $0.id != sid }, for: pid) else { throw CocoaError(.fileWriteUnknown) }
            }
            deletedSpaces.insert(spaceFenceKey(pid, sid)); remoteItems.removeAll { $0.profileID == pid && $0.parentID.flatMap(UUID.init(uuidString:)) == sid }
        }
        let before = profiles.sandboxed ? [:] : Dictionary(uniqueKeysWithValues: try profiles.profiles.map { ($0.id, try committedSpaces(for: $0.id)) })
        let admitted = items.filter { enabled.contains($0.category) && $0.profileID != Profile.incognito.id }
        // Read before anything is written, for `keepOutlines`.
        var outlines: [String: Data?] = [:]
        for (pid, spaces) in before {
            for space in spaces {
                for kind in [TabKind.pinned, .today] {
                    let key = TabStore.shapeKey(kind, space: space.id, profileID: pid)
                    outlines.updateValue(defaults.data(forKey: key), forKey: key)
                }
            }
        }
        folderPlaces = [:]
        let deletedIDs = Set(deleted.map(\.id))
        let movedBookmarks = Dictionary(admitted.compactMap { item -> (String, String)? in
            guard item.category == .bookmarks, let url = item.fields["url"],
                  let before = ICloudApplyContext.baseline[item.key]?.fields["url"], before != url else { return nil }
            return (try? JSONDecoder().decode(String.self, from: url)).map { (item.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        // In one pass: every tab ever closed on any Mac is a deletion, and each came by itself
        // through all the rows of the others, on the main thread, at every sync.
        remoteItems.removeAll {
            [.openTabs, .recentlyClosedTabs, .downloadHistory].contains($0.category) && enabled.contains($0.category) && deletedIDs.contains($0.id)
        }
        // Each place read once, not at every comparison.
        let placed = admitted.map { item in
            (item: item, priority: priority(item), place: item.fields["position"].flatMap { try? JSONDecoder().decode(Int.self, from: $0) } ?? 0)
        }
        let ordered = Self.parentsFirst(placed.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.place == $1.place ? $0.item.id < $1.item.id : $0.place < $1.place
        }.map { $0.item })
        // Once, not per item: a scan of the whole baseline for every row of a profile this
        // Mac deleted made a large batch quadratic.
        // Not told by another Mac's rows: they are here for a profile lost with its list too.
        let syncedProfiles = Self.profileIDs(in: ICloudApplyContext.baseline.filter { !remoteRows.contains($0.key) })
        // Bookmarks and visits wait on their database. They go before those: from the first Space,
        // folder or pin written here to `reconcileLiveLibrary` nothing may suspend, or a window
        // saving in between writes its old sidebar back over the new one, for every Mac.
        // Profiles go before both, or a long history would leave a new one a nameless
        // placeholder until it was all in.
        func pass(_ item: ICloudItem) -> Int {
            switch item.category {
            case .profiles: 0
            case .bookmarks, .history: 1
            default: 2
            }
        }
        for current in 0...2 {
            for item in ordered where pass(item) == current {
                try ICloudApplyContext.check()
                guard let pid = item.profileID, !deletedProfiles.contains(pid), !profiles.wasDeleted(pid) else { continue }
                if let parent = item.parentID.flatMap(UUID.init(uuidString:)), deletedSpaces.contains(spaceFenceKey(pid, parent)) { continue }
                if syncedProfiles.contains(pid), !profiles.profiles.contains(where: { $0.id == pid }) { continue }
                try profiles.ensureICloudProfile(pid)
                switch item.category {
                case .profiles:
                    guard UUID(uuidString: item.id) == pid else { throw CocoaError(.fileReadCorruptFile) }
                    let existing = profiles.profiles.first { $0.id == pid }!
                    var current = try fields(existing)
                    current["position"] = try data(profiles.profiles.firstIndex { $0.id == pid } ?? 0)
                    var patch = ICloudApplyContext.reconcile(item, current: current)
                    patch.fields["id"] = try data(pid)
                    try profiles.mergeICloudProfile(try merging(patch, into: existing, original: item), position: try patch.fields["position"].map { try JSONDecoder().decode(Int.self, from: $0) })
                case .spaces:
                    guard let sid = UUID(uuidString: item.id) else { throw CocoaError(.fileReadCorruptFile) }
                    var all = try committedSpaces(for: pid)
                    let old = all.first { $0.id == sid } ?? Space(id: sid, name: "Synced Space", profileID: pid)
                    if !all.contains(where: { $0.id == sid }), ICloudApplyContext.baseline[item.key] != nil { continue }
                    var current = try fields(old)
                    current["position"] = try data(all.firstIndex { $0.id == sid } ?? all.count)
                    var patch = ICloudApplyContext.reconcile(item, current: current)
                    for key in Self.localSpaceFields { patch.fields[key] = nil }
                    let updated = try merging(patch, into: old, original: item)
                    let previous = all.firstIndex { $0.id == sid } ?? all.count
                    all.removeAll { $0.id == sid }
                    let position = try patch.fields["position"].map { try JSONDecoder().decode(Int.self, from: $0) } ?? previous
                    all.insert(updated, at: min(max(0, position), all.count))
                    try ICloudApplyContext.check()
                    guard try saveSpaces(all, for: pid) else { throw CocoaError(.fileWriteUnknown) }
                    try profiles.markICloudPlaceholder(sid, category: "spaces", placeholder: false, profileID: pid)
                case .bookmarks, .history:
                    // Every sync applies every record; one this Mac already holds exactly would be
                    // a database transaction that changes nothing.
                    if ICloudApplyContext.baseline[item.key] == item { continue }
                    try await ICloudApplyContext.$deletedIDs.withValue(deletedIDs) {
                        try await ICloudApplyContext.$movedBookmarks.withValue(movedBookmarks) {
                            try await localStore(for: pid).applyICloud(item, deleting: false, namespace: accountNamespace ?? "")
                        }
                    }
                case .favourites:
                    try applyFavourite(item, deleting: false)
                case .pinnedTabs, .sidebarFolders:
                    try applySpaceChild(item, deleting: false)
                case .spaceTemplates:
                    guard let id = UUID(uuidString: item.id) else { throw CocoaError(.fileReadCorruptFile) }
                    let library = WorkspaceTemplates(manager: profiles)
                    let existing = try library.load(profile: pid).first { $0.id == id }
                    if existing == nil, ICloudApplyContext.baseline[item.key] != nil { continue }
                    let template: WorkspaceTemplate = try existing.map { try merging(item, into: $0) } ?? item.decode(WorkspaceTemplate.self)
                    guard template.profileID == pid, template.id == id else { throw CocoaError(.fileReadCorruptFile) }
                    try library.mergeICloudTemplate(template, id: id, profile: pid)
                case .openTabs, .recentlyClosedTabs, .downloadHistory:
                    // Likewise. Another Mac has up to two thousand closed tabs.
                    if ICloudApplyContext.baseline[item.key] == item { continue }
                    try applyRemote(item)
                default: break
                }
            }
            for item in deleted where enabled.contains(item.category) && item.category != .profiles && item.category != .spaces && pass(item) == current {
                try ICloudApplyContext.check()
                guard let pid = item.profileID, pid != Profile.incognito.id,
                      profiles.profiles.contains(where: { $0.id == pid }) else { continue }
                switch item.category {
                case .bookmarks, .history:
                    // Likewise a visit long gone here. Bookmark deletions still run: they also
                    // retire the identity's aliases.
                    if item.category == .history, ICloudApplyContext.baselineIsComplete,
                       ICloudApplyContext.baseline[item.key] == nil { continue }
                    try await localStore(for: pid).applyICloud(item, deleting: true, namespace: accountNamespace ?? "")
                case .favourites: try applyFavourite(item, deleting: true)
                case .pinnedTabs, .sidebarFolders: try applySpaceChild(item, deleting: true)
                case .spaceTemplates:
                    guard let id = UUID(uuidString: item.id) else { throw CocoaError(.fileReadCorruptFile) }
                    try WorkspaceTemplates(manager: profiles).mergeICloudTemplate(nil, id: id, profile: pid)
                default: break   // Other Macs' rows went above.
                }
            }
        }
        try settleFolders()
        try keepOutlines(outlines, of: before)
        if let spaceOrder {
            try ICloudApplyContext.check()
            guard profiles.saveSpaceOrder(spaceOrder) else { throw CocoaError(.fileWriteUnknown) }
        }
        try ICloudApplyContext.check()
        if remoteItems != checkpoint.disk.items || deletedProfiles != checkpoint.disk.deletedProfiles || deletedSpaces != checkpoint.disk.deletedSpaces {
            try saveRemote(); try publishRemote()
        }
        remoteCommitted = true
        guard !profiles.sandboxed else { return }
        reconcileLiveLibrary(enabled)
        // The closed window's own row carries both, and would bring back (and send) the old ones.
        func names(_ space: Space) -> [UUID: String?] {
            Dictionary((space.layout?.tabs ?? []).filter { $0.kind == .pinned }.map { ($0.id, $0.customName) },
                       uniquingKeysWith: { first, _ in first })
        }
        for (pid, old) in before where profiles.profiles.contains(where: { $0.id == pid }) {
            for space in try committedSpaces(for: pid)
            where old.contains(where: { $0.id == space.id
                && ($0.pinnedTabURLs != space.pinnedTabURLs || names($0) != names(space)) }) {
                await Session.forgetIfClosed(space: space.id, in: pid)
            }
        }
    }

    /// A window keeps the live pages of the Spaces behind it for as long as what is saved for
    /// them looks untouched. Every sync applies every record, so a Space that came out of it
    /// as it went in gets its saved outline back byte for byte, or each sync would reload it.
    private func keepOutlines(_ outlines: [String: Data?], of before: [UUID: [Space]]) throws {
        // Titles are each Mac's own, and `adoptNames` hands the kept tabs their names.
        func shape(_ space: Space) -> SpaceLayout? {
            guard var layout = space.layout else { return nil }
            for index in layout.tabs.indices { layout.tabs[index].title = ""; layout.tabs[index].customName = nil }
            return layout
        }
        for (pid, old) in before where profiles.profiles.contains(where: { $0.id == pid }) {
            for space in try committedSpaces(for: pid) {
                guard let was = old.first(where: { $0.id == space.id }), let layout = shape(space), layout == shape(was) else { continue }
                for kind in [TabKind.pinned, .today] {
                    let key = TabStore.shapeKey(kind, space: space.id, profileID: pid)
                    if let bytes = outlines[key], defaults.data(forKey: key) != bytes { defaults.set(bytes, forKey: key) }
                }
            }
        }
    }

    private func reconcileLiveLibrary(_ enabled: Set<ICloudCategory>) {
        SharedTabs.flush()
        var visited = Set<String>()
        for store in TabStore.all where !store.isPrivate && !store.isLittle {
            if enabled.contains(.pinnedTabs) { store.adoptNames(from: profiles.spaces(for: store.profileID)) }
            let key = "\(store.profileID)|\(store.currentSpaceID?.uuidString ?? "")"
            guard visited.insert(key).inserted else { continue }
            let space = profiles.spaces(for: store.profileID).first { $0.id == store.currentSpaceID }
            let favourites = enabled.contains(.favourites)
                ? (defaults.stringArray(forKey: TabStore.defaultsKey(.favourite, store.profileID)) ?? []).compactMap(URL.init(string:)) : nil
            store.reconcileICloudLibrary(space: space, favourites: favourites,
                pins: enabled.contains(.pinnedTabs), folders: enabled.contains(.sidebarFolders), defaults: defaults)
        }
    }

    /// The same order, except that a folder comes after the one it goes into, wherever their
    /// places say: a folder is only taken for missing when nothing here brings it.
    private static func parentsFirst(_ items: [ICloudItem]) -> [ICloudItem] {
        func parent(_ item: ICloudItem) -> String? {
            let id = item.fields["parentFolderID"].flatMap { try? JSONDecoder().decode(UUID?.self, from: $0) }
            return id.map { "\(item.profileID?.uuidString ?? "")|\($0.uuidString)" }
        }
        var folders: [String: Int] = [:]
        for (index, item) in items.enumerated() where item.category == .sidebarFolders {
            folders["\(item.profileID?.uuidString ?? "")|\(item.id)"] = index
        }
        var out: [ICloudItem] = [], taken = Set<Int>()
        for index in items.indices {
            var chain: [ICloudItem] = [], next: Int? = index
            while let current = next, taken.insert(current).inserted {
                let item = items[current]
                chain.append(item)
                next = item.category == .sidebarFolders ? parent(item).flatMap { folders[$0] } : nil
            }
            out += chain.reversed()
        }
        return out
    }

    private func priority(_ item: ICloudItem) -> Int {
        switch item.category {
        case .profiles: 0
        case .spaces: 1
        case .sidebarFolders: 2
        case .bookmarks: item.id.hasPrefix("folder:") ? 3 : 4
        default: 5
        }
    }

    private func sharedFavourites(_ urls: [String]) -> [Bool] {
        var seen = Set<String>()
        return urls.map { web(URL(string: $0)) && seen.insert($0).inserted }
    }
    private func applyFavourite(_ source: ICloudItem, deleting: Bool) throws {
        var item = source
        guard let pid = item.profileID else { throw CocoaError(.fileReadCorruptFile) }
        let key = TabStore.defaultsKey(.favourite, pid)
        var all = defaults.stringArray(forKey: key) ?? []
        let baselineURL = ICloudApplyContext.baseline[item.key]?.fields["url"].flatMap { try? JSONDecoder().decode(String.self, from: $0) }
        let incomingURL = try item.fields["url"].map { try JSONDecoder().decode(String.self, from: $0) }
        let knownURL = all.first { stable("\(pid)|\($0)") == item.id } ?? baselineURL ?? incomingURL
        if !deleting {
            var current: [String: Data] = [:]
            if let knownURL, let index = all.firstIndex(of: knownURL) {
                let position = Self.rank(index, among: sharedFavourites(all))
                current = ["url": try data(knownURL), "position": try data(position), "customName": try data((defaults.dictionary(forKey: ProfileManager.defaultsKey("tidyTitleOverrides", pid)) as? [String: String])?[knownURL])]
            }
            if current.isEmpty, ICloudApplyContext.baseline[item.key] != nil { return }
            item.fields = current.merging(ICloudApplyContext.reconcile(item, current: current).fields) { _, incoming in incoming }
        }
        let raw = try field(item, "url", String.self)
        // Skipped, not refused: a refused record stops every later sync here.
        guard web(URL(string: raw)) else { return }
        if deleting { all.removeAll { $0 == raw } } else {
            // The page kept twice here is one record: the first of the two is the one it places.
            let position = try field(item, "position", Int.self), index = all.firstIndex(of: raw)
            if index.map({ Self.rank($0, among: sharedFavourites(all)) }) != position {
                if let index { all.remove(at: index) }
                all.insert(raw, at: Self.index(position, among: sharedFavourites(all)))
            }
        }
        try ICloudApplyContext.check()
        defaults.set(all, forKey: key)
        if item.fields["customName"] != nil {
            let customName = try field(item, "customName", String?.self)
            let namesKey = ProfileManager.defaultsKey("tidyTitleOverrides", pid)
            var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
            names[raw] = deleting ? nil : customName
            defaults.set(names, forKey: namesKey)
            if !profiles.sandboxed, let url = URL(string: raw) { TidyTitles.rename(url, in: pid, to: deleting ? nil : customName) }
        }
        guard defaults.stringArray(forKey: key) == all else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A folder's position counts the pinned tabs above it, which arrive after the folders.
    /// With both in, each goes to its place, if that agrees with the order of the tabs.
    private func settleFolders() throws {
        defer { folderPlaces = [:] }
        for (sid, (pid, places)) in folderPlaces {
            var all = try committedSpaces(for: pid)
            guard let index = all.firstIndex(where: { $0.id == sid }), var layout = all[index].layout else { continue }
            var pins = layout.pins
            for (id, place) in places.sorted(by: { $0.value < $1.value }) {
                guard let current = pins.index(of: id),
                      Self.rank(current, among: shared(pins, .pinned, in: all[index])) != place else { continue }
                let parent = pins.entries[current].parent
                var rows = pins.lift(folder: id)
                rows[0].parent = parent
                pins.entries.insert(contentsOf: rows, at: Self.index(place, among: shared(pins, .pinned, in: all[index])))
            }
            let order = layout.tabs.filter { $0.kind == .pinned }.map(\.id.uuidString)
            guard pins != layout.pins, pins.isNested, pins.tabs == order else { continue }
            layout.pins = pins
            all[index].layout = layout
            try ICloudApplyContext.check()
            guard try saveSpaces(all, for: pid) else { throw CocoaError(.fileWriteUnknown) }
            defaults.set(try data(pins), forKey: TabStore.shapeKey(.pinned, space: sid, profileID: pid))
        }
    }

    private func applySpaceChild(_ source: ICloudItem, deleting: Bool) throws {
        var item = source
        guard let pid = item.profileID, let sid = item.parentID.flatMap(UUID.init(uuidString:)), (deleting || !deletedSpaces.contains(spaceFenceKey(pid, sid))) else { return }
        if item.category == .pinnedTabs, let url = try? field(item, "url", URL.self), !web(url) { return }    // as for Favourites
        var all = try committedSpaces(for: pid)
        if !all.contains(where: { $0.id == sid }), deleting || ICloudApplyContext.baseline[item.key] != nil { return }
        if !all.contains(where: { $0.id == sid }) { try profiles.markICloudPlaceholder(sid, category: "spaces", placeholder: true, profileID: pid) }
        var space = all.first { $0.id == sid } ?? Space(id: sid, name: "Synced Space", profileID: pid)
        // Unpinned here, alone or with its folder: the row in Today is this Mac's own tab, and the
        // end of the pin it was must not take it out of its folder there.
        if deleting, item.category == .pinnedTabs,
           space.layout?.tabs.contains(where: { $0.id.uuidString == item.id && $0.kind == .today }) == true { return }
        let requestedKind: TabKind = item.category == .pinnedTabs ? .pinned : try field(item, "section", TabKind.self)
        guard requestedKind == .pinned || requestedKind == .today else { throw CocoaError(.fileReadCorruptFile) }
        var currentKind = requestedKind
        if item.category == .sidebarFolders, let id = UUID(uuidString: item.id) {
            for candidate in [TabKind.pinned, .today] where try shape(candidate, space: space).folder(id) != nil {
                currentKind = candidate
                break
            }
        }
        // Today's tabs stay on their own Mac, so a folder of theirs arrives with nothing in it,
        // and Today drops an empty folder. It is kept with the other Macs' lists instead: its
        // absence from the sidebar here must not delete it where its tabs are.
        let held = remoteItems.contains { $0.key == item.key }
        remoteItems.removeAll { $0.key == item.key }
        if !deleting, item.category == .sidebarFolders, requestedKind == .today, let id = UUID(uuidString: item.id) {
            var own = try shape(currentKind, space: space)
            let isHere = own.folder(id) != nil
            if own.tabs(in: id).isEmpty {
                guard isHere || held || ICloudApplyContext.baseline[item.key] == nil else { return }
                remoteItems.append(source)
                guard isHere else { return }
                own.remove(folder: id)
                if currentKind == .pinned { space.layout?.pins = own } else { space.layout?.today = own }
                if let index = all.firstIndex(where: { $0.id == sid }) { all[index] = space }
                guard try saveSpaces(all, for: pid) else { throw CocoaError(.fileWriteUnknown) }
                defaults.set(try data(own), forKey: TabStore.shapeKey(currentKind, space: sid, profileID: pid))
                if space.layout == nil { profiles.shapesChanged(); spacesCache[pid] = (profiles.spacesRevision, all) }
                return
            }
        }
        if !deleting {
            let currentShape = try shape(currentKind, space: space)
            let shared = shared(currentShape, currentKind, in: space)
            var current: [String: Data] = [:]
            if item.category == .sidebarFolders, let id = UUID(uuidString: item.id), let folder = currentShape.folder(id) {
                current = try fields(folder)
                current["spaceID"] = try data(sid); current["section"] = try data(currentKind.rawValue)
                current["position"] = try data(Self.rank(currentShape.index(of: id) ?? 0, among: shared))
                current["parentFolderID"] = try data(currentShape.entries.first { $0.folder?.id == id }?.parent)
            } else if let pages = space.layout?.tabs.filter({ $0.kind == .pinned }),
                      let order = pages.firstIndex(where: { $0.id.uuidString == item.id }) {
                let page = pages[order]
                current = ["url": try data(page.savedURL), "title": try data(page.title), "customName": try data(page.customName),
                    "position": try data(pages.prefix(order).count { web($0.savedURL) }), "spaceID": try data(sid),
                    "parentFolderID": try data(currentShape.entries.first { $0.tab == item.id || $0.tab == page.savedURL.absoluteString }?.parent)]
            }
            if current.isEmpty, !held, ICloudApplyContext.baseline[item.key] != nil { return }
            item.fields = current.merging(held ? item.fields : ICloudApplyContext.reconcile(item, current: current).fields) { _, incoming in incoming }
        }
        let kind: TabKind = item.category == .pinnedTabs ? .pinned : deleting ? currentKind : try field(item, "section", TabKind.self)
        guard kind == .pinned || kind == .today else { throw CocoaError(.fileReadCorruptFile) }
        var movedSource: (kind: TabKind, shape: Pins)?
        if !deleting, item.category == .sidebarFolders, currentKind != kind, let id = UUID(uuidString: item.id) {
            // Use the same UUID-preserving subtree transfer as a native folder drag.
            // A single layout snapshot commits both sections and existing local pages.
            space = try ensureLayout(space)
            let from = try shape(currentKind, space: space)
            let movingTabs = Set(from.tabs(in: id))
            guard let transfer = TabStore.moved(folder: id, from: from, to: try shape(kind, space: space),
                at: .init(parent: nil, index: .max)), var layout = space.layout else { throw CocoaError(.fileReadCorruptFile) }
            if currentKind == .pinned { layout.pins = transfer.from; layout.today = transfer.to }
            else { layout.today = transfer.from; layout.pins = transfer.to }
            for index in layout.tabs.indices where movingTabs.contains(layout.tabs[index].id.uuidString) {
                layout.tabs[index].kind = kind
                layout.tabs[index].home = kind == .pinned ? layout.tabs[index].url : nil
            }
            layout.tabs = [TabKind.pinned, .today].flatMap { section in layout.tabs.filter { $0.kind == section } }
            space.tabURLs = layout.tabs.filter { $0.kind == .today }.map(\.savedURL)
            space.pinnedTabURLs = layout.tabs.filter { $0.kind == .pinned }.map(\.savedURL)
            space.layout = layout
            // As `Tab.kind` has it for a live row: a pin's clock says nothing about it as a
            // Today tab, and one unvisited for a month would be archived as the Space opens.
            if kind == .today {
                var parked = Suspension.SpaceState.load(space: space.id, profileID: space.profileID, in: directory)
                for tab in layout.tabs where movingTabs.contains(tab.id.uuidString) { parked[tab.savedURL.absoluteString]?.lastUsed = nil }
                Suspension.SpaceState.save(parked, space: space.id, profileID: space.profileID, in: directory)
            }
            movedSource = (currentKind, transfer.from)
        }
        func lock(_ record: ICloudItem) throws -> Bool? {
            try record.fields["requiresAuthentication"].flatMap { try JSONDecoder().decode(Bool?.self, from: $0) }
        }
        var heldParent: ICloudItem?
        var shape = try shape(kind, space: space), pinIndex = 0
        if item.category == .pinnedTabs, space.layout == nil {
            space.layout = SpaceLayout(tabs: [], pins: Pins(), today: Pins(), splits: [], selected: nil).reconciled(with: space)
        }
        if item.category == .sidebarFolders {
            guard let id = UUID(uuidString: item.id) else { throw CocoaError(.fileReadCorruptFile) }
            let old = shape.folder(id)
            let oldIndex = shape.index(of: id)
            let oldRank = oldIndex.map { Self.rank($0, among: shared(shape, kind, in: space)) }
            if deleting {
                shape.remove(folder: id)
            } else {
                var subtree = shape.lift(folder: id)
                // Held for another Mac until now: nothing here is a local change to it.
                let base = held ? [:] : ICloudApplyContext.baseline
                var folder = try ICloudApplyContext.$baseline.withValue(base) { try merging(item, into: old ?? Folder(id: id, name: "Synced folder")) }
                // Remote changes never grant a local unlock or remove existing protection.
                // A stand-in's lock was only for want of the real folder: its own record decides.
                if old?.requiresAuthentication == true {
                    let standIn = try old?.name == "Synced folder" && profiles.isICloudPlaceholder(id, category: "folders", profileID: pid)
                    folder.requiresAuthentication = true
                    if standIn { folder.requiresAuthentication = try lock(source) }
                }
                // What a live folder put here and what was taken off it are this Mac's own: never
                // sent, so never cleared by a record either (every sync applies every record).
                folder.id = id; folder.owned = old?.owned; folder.dismissed = old?.dismissed
                var placed = true // its old index still stands
                var parent = try item.fields["parentFolderID"].flatMap { try JSONDecoder().decode(UUID?.self, from: $0) }
                var shared = shared(shape, kind, in: space)
                var position = try item.fields["position"].map { try JSONDecoder().decode(Int.self, from: $0) } ?? oldRank ?? shared.count
                if let parent, let parentIndex = shape.index(of: parent) {
                    guard parent != id, !shape.ancestors(of: parentIndex).contains(id) else { throw CocoaError(.fileReadCorruptFile) }
                    // Two Macs' moves, each fine alone, can nest too deep together. Refusing the
                    // record would stop every later sync here, so the folder goes to the top.
                    if shape.depth(of: parentIndex) < Pins.maxDepth { position = max(position, Self.rank(parentIndex + 1, among: shared)) }
                    else { position = shared.count }
                }
                if let index = parent.flatMap(shape.index(of:)), shape.depth(of: index) >= Pins.maxDepth {
                    // It stays as protected at the top as it would be in there.
                    if let parent, !shape.lockedFolders(for: parent.uuidString, unlocked: []).isEmpty { folder.requiresAuthentication = true }
                    parent = nil
                } else if let missing = parent, shape.folder(missing) == nil {
                    let other = try self.shape(kind == .pinned ? .today : .pinned, space: space)
                    let record = remoteItems.first { $0.category == .sidebarFolders && $0.profileID == pid && $0.parentID == source.parentID && $0.id == missing.uuidString }
                    if missing == id || subtree.contains(where: { $0.folder?.id == missing }) {
                        parent = nil
                    } else if other.folder(missing) != nil {
                        if !other.lockedFolders(for: missing.uuidString, unlocked: []).isEmpty { folder.requiresAuthentication = true }
                        parent = nil
                    } else if kind == .pinned, let record {
                        // Held as another Mac's folder in Today: not one a pinned folder can go into.
                        if try lock(record) == true { folder.requiresAuthentication = true }
                        parent = nil
                    } else {
                        // As for a pinned tab: whether that folder is locked is not known yet.
                        try profiles.markICloudPlaceholder(missing, category: "folders", placeholder: true, profileID: pid)
                        var placeholder = Folder(id: missing, name: "Synced folder"); placeholder.requiresAuthentication = true
                        // Right above its folder, which so keeps the place its record gives it.
                        shape.entries.insert(Pins.Entry(row: .folder(placeholder), parent: nil),
                                             at: Self.index(position - 1, among: shared))
                        shared = self.shared(shape, kind, in: space)
                        placed = false
                        heldParent = record
                    }
                }
                let entry = Pins.Entry(row: .folder(folder), parent: parent.flatMap { shape.folder($0) == nil ? nil : $0 })
                if subtree.isEmpty { subtree = [entry] } else { subtree[0] = entry }
                shape.entries.insert(contentsOf: subtree, at: oldIndex.flatMap { placed && oldRank == position ? $0 : nil } ?? Self.index(position, among: shared))
                // The place is another Mac's: here it can be among a different folder's rows.
                if !shape.isNested { shape.nest() }
                if kind == .pinned { folderPlaces[sid, default: (pid, [:])].places[id] = position }
                try profiles.markICloudPlaceholder(id, category: "folders", placeholder: false, profileID: pid)
            }
        } else {
            let url = try field(item, "url", URL.self)
            guard web(url) else { throw CocoaError(.fileReadCorruptFile) }
            let rank = deleting ? 0 : try field(item, "position", Int.self)
            var urls = space.pinnedTabURLs ?? []
            let existingPages = space.layout?.tabs.filter { $0.kind == .pinned } ?? []
            let oldIndex = existingPages.firstIndex { $0.id.uuidString == item.id }
            let previousURL = oldIndex.map { existingPages[$0].savedURL }
            if let oldIndex, urls.indices.contains(oldIndex) { urls.remove(at: oldIndex) }
            let position = oldIndex.flatMap { index in existingPages.prefix(index).count { web($0.savedURL) } == rank ? index : nil }
                ?? Self.index(rank, among: urls.map { web($0) })
            pinIndex = position
            func isRow(_ entry: Pins.Entry) -> Bool { entry.tab == item.id || (previousURL != nil && entry.tab == previousURL?.absoluteString) }
            let oldRow = shape.entries.first(where: isRow)
            let oldRank = shape.entries.filter { $0.tab != nil }.firstIndex(where: isRow)
            if deleting { shape.entries.removeAll(where: isRow) }
            if !deleting {
                urls.insert(url, at: min(position, urls.count))
                let parent = try item.fields["parentFolderID"].flatMap { try JSONDecoder().decode(UUID?.self, from: $0) }
                if let parent, shape.folder(parent) == nil {
                    try profiles.markICloudPlaceholder(parent, category: "folders", placeholder: true, profileID: pid)
                    var placeholder = Folder(id: parent, name: "Synced folder"); placeholder.requiresAuthentication = true
                    shape.entries.append(Pins.Entry(row: .folder(placeholder), parent: nil))
                }
                let row = Pins.Row.tab(UUID(uuidString: item.id) == nil ? url.absoluteString : item.id)
                if let oldRow, oldRow.parent == parent, oldRank == position, let index = shape.entries.firstIndex(where: isRow) {
                    // Already there. Every sync applies every record, so an unchanged row must not move.
                    shape.entries[index].row = row
                } else {
                    shape.entries.removeAll(where: isRow)
                    var entry = oldRow ?? Pins.Entry(row: row)
                    if entry.parent != parent { entry.liveMade = nil }
                    entry.row = row; entry.parent = parent
                    shape.entries.insert(entry, at: shape.slot(rank: position, parent: parent))
                }
            }
            space.pinnedTabURLs = urls
        }
        // Layouts hold local Today identities. Reconcile only the pinned subset through
        // the existing local layout owner; device tab navigation is never imported.
        if var layout = space.layout {
            if kind == .pinned {
                if item.category == .pinnedTabs, let id = UUID(uuidString: item.id), let url = try? field(item, "url", URL.self) {
                    let existing = layout.tabs.first { $0.id == id }
                    layout.tabs.removeAll { $0.id == id }
                    if !deleting {
                        let title = try field(item, "title", String.self)
                        let customName = try item.fields["customName"].flatMap { try JSONDecoder().decode(String?.self, from: $0) }
                        // The name was typed for the address, and would name the row again.
                        if customName == nil, !profiles.sandboxed, let was = existing?.customName,
                           !was.isEmpty, TidyTitles.override(for: url, in: pid) == was {
                            TidyTitles.rename(url, in: pid, to: nil)
                        }
                        var page = existing ?? .init(id: id, url: url, kind: .pinned, title: title)
                        // Where this Mac has the pin open stays, unless the pin itself changed.
                        if page.savedURL != url { page.url = url }
                        page.kind = .pinned; page.title = title; page.customName = customName; page.home = url
                        layout.tabs.insert(page, at: min(pinIndex, layout.tabs.count))
                    }
                }
                layout = layout.reconciled(with: space)
                let lookup = Dictionary(layout.tabs.map { ($0.savedURL.absoluteString, $0.id.uuidString) }, uniquingKeysWith: { a, _ in a })
                let identities = Set(layout.tabs.map { $0.id.uuidString })
                layout.pins = shape.mapped { identities.contains($0) ? $0 : lookup[$0] }
            } else { layout.today = shape }
            if movedSource != nil { try layout.validate() }
            space.layout = layout
        }
        if let index = all.firstIndex(where: { $0.id == sid }) { all[index] = space }
        else { all.append(space) }
        try ICloudApplyContext.check()
        guard try saveSpaces(all, for: pid) else { throw CocoaError(.fileWriteUnknown) }
        var mirrors = [(kind, shape)], shapeChanged = false
        if let movedSource { mirrors.append((movedSource.kind, movedSource.shape)) }
        for (section, savedShape) in mirrors {
            let key = TabStore.shapeKey(section, space: sid, profileID: pid)
            let bytes = try data(savedShape)
            try ICloudApplyContext.check()
            // By value: an encoder writes the same outline in a different order each time.
            if let saved = defaults.data(forKey: key), let old = try? JSONDecoder().decode(Pins.self, from: saved), old == savedShape { continue }
            shapeChanged = true
            defaults.set(bytes, forKey: key)
            guard defaults.data(forKey: key) == bytes else { throw CocoaError(.fileWriteUnknown) }
        }
        // A legacy Space's folders (and their locks) live only in defaults, so spaces.json
        // may not change. Saved Library cards key on `spacesRevision`; move it once.
        if shapeChanged, space.layout == nil {
            profiles.shapesChanged()
            spacesCache[pid] = (profiles.spacesRevision, all)
        }
        // Kept until it had a tab here, and now it has: its own record takes the stand-in's place.
        if let heldParent { try applySpaceChild(heldParent, deleting: false) }
    }

    private struct RemoteDisk: Codable {
        var items: [ICloudItem]
        var deletedProfiles: Set<UUID>
        var deletedSpaces: Set<String>
    }
    private struct RemoteCheckpoint {
        var disk: RemoteDisk
        var loaded: Bool
        var tabs: [ICloudRemoteTab]
        var recentlyClosed: [ICloudRemoteTab]
        var downloads: [ICloudRemoteDownload]
    }
    private func remoteCheckpoint() -> RemoteCheckpoint {
        RemoteCheckpoint(disk: RemoteDisk(items: remoteItems, deletedProfiles: deletedProfiles, deletedSpaces: deletedSpaces),
            loaded: remoteLoaded, tabs: remoteTabs, recentlyClosed: remoteRecentlyClosedTabs, downloads: remoteDownloads)
    }
    private func restoreRemote(_ checkpoint: RemoteCheckpoint) {
        remoteItems = checkpoint.disk.items
        deletedProfiles = checkpoint.disk.deletedProfiles; deletedSpaces = checkpoint.disk.deletedSpaces
        remoteLoaded = checkpoint.loaded
        remoteTabs = checkpoint.tabs; remoteRecentlyClosedTabs = checkpoint.recentlyClosed; remoteDownloads = checkpoint.downloads
    }
    private var remoteFile: URL {
        let suffix = accountNamespace.map { "-" + $0 } ?? ""
        return directory.appendingPathComponent("icloud-device-lists" + suffix + ".json")
    }
    private func loadRemote() throws {
        guard !remoteLoaded else { return }
        var saved = RemoteDisk(items: [], deletedProfiles: [], deletedSpaces: [])
        do { saved = try JSONDecoder().decode(RemoteDisk.self, from: Data(contentsOf: remoteFile)); remoteLost = false }
        catch where error is DecodingError || (error as? CocoaError)?.code == .fileReadNoSuchFile { remoteLost = true }
        let checkpoint = remoteCheckpoint()
        remoteItems = saved.items; deletedProfiles = saved.deletedProfiles
        // Legacy UUID-only entries were ambiguous across profile moves. The journal
        // replays its authoritative profile-qualified fences before applying payloads.
        deletedSpaces = saved.deletedSpaces.filter { $0.hasPrefix("space:") }
        do {
            try publishRemote()
            remoteLoaded = true
        } catch {
            restoreRemote(checkpoint)
            throw error
        }
    }
    private func saveRemote() throws {
        try ICloudApplyContext.check()
        _ = try decodedRemoteLists()
        let bytes = try data(RemoteDisk(items: remoteItems, deletedProfiles: deletedProfiles, deletedSpaces: deletedSpaces))
        try ICloudApplyContext.check()
        guard SnapshotPersistence.write(bytes, to: remoteFile) else { throw CocoaError(.fileWriteUnknown) }
    }
    private func applyRemote(_ item: ICloudItem) throws {
        let owner = try field(item, "deviceID", String.self)
        guard owner != deviceID else { return }
        guard let pid = item.profileID, item.id.hasPrefix("\(owner)|\(pid)|") else { throw CocoaError(.fileReadCorruptFile) }
        var incoming = item
        // The id names the device and profile too. Comparing keys would build both for every row.
        let index = remoteItems.firstIndex { $0.id == item.id && $0.category == item.category }
        if let index { incoming.fields = remoteItems[index].fields.merging(item.fields) { _, new in new } }
        if item.category == .downloadHistory {
            let row = try incoming.decode(ICloudRemoteDownload.self)
            guard row.id == item.id, row.profileID == item.profileID, row.size >= 0, row.completed.timeIntervalSinceReferenceDate.isFinite,
                  !row.name.contains("/"), row.source == nil || web(row.source) else { throw CocoaError(.fileReadCorruptFile) }
            incoming.fields = try fields(row)
        } else {
            let row = try incoming.decode(ICloudRemoteTab.self)
            guard row.id == item.id, row.profileID == item.profileID, web(row.url) else { throw CocoaError(.fileReadCorruptFile) }
            if let sid = row.spaceID, !deletedSpaces.contains(spaceFenceKey(row.profileID, sid)) {
                var spaces = try committedSpaces(for: row.profileID)
                if !spaces.contains(where: { $0.id == sid }) {
                    try profiles.markICloudPlaceholder(sid, category: "spaces", placeholder: true, profileID: pid)
                    spaces.append(Space(id: sid, name: "Synced Space", profileID: row.profileID))
                    guard try saveSpaces(spaces, for: row.profileID) else { throw CocoaError(.fileWriteUnknown) }
                }
            }
            incoming.fields = try fields(row)
        }
        if let index { remoteItems[index] = incoming } else { remoteItems.append(incoming) }
    }
    private func decodedRemoteLists() throws -> (tabs: [ICloudRemoteTab], recentlyClosed: [ICloudRemoteTab], downloads: [ICloudRemoteDownload]) {
        let tabs = try remoteItems.filter { $0.category == .openTabs }.map { try $0.decode(ICloudRemoteTab.self) }.sorted { ($0.deviceName, $0.position, $0.id) < ($1.deviceName, $1.position, $1.id) }
        let closed = try remoteItems.filter { $0.category == .recentlyClosedTabs }.map { try $0.decode(ICloudRemoteTab.self) }.sorted { ($0.deviceName, $0.position, $0.id) < ($1.deviceName, $1.position, $1.id) }
        let downloads = try remoteItems.filter { $0.category == .downloadHistory }.map { try $0.decode(ICloudRemoteDownload.self) }.sorted { $0.completed > $1.completed }
        return (tabs, closed, downloads)
    }
    private func publishRemote() throws {
        let lists = try decodedRemoteLists()
        remoteTabs = lists.tabs; remoteRecentlyClosedTabs = lists.recentlyClosed; remoteDownloads = lists.downloads
    }

    /// Every profile the last sync left a record for. A profile missing locally that is in
    /// here was deleted on this Mac, and its incoming rows must not bring it back.
    nonisolated static func profileIDs(in baseline: [String: ICloudItem]) -> Set<UUID> {
        Set(baseline.values.compactMap(\.profileID))
    }

    package nonisolated static func check() -> [(String, Bool)] {
        let a = UUID(), b = UUID()
        var baseline: [String: ICloudItem] = [:]
        for n in 0..<1_000 {
            let item = ICloudItem(category: .history, id: "h\(n)", profileID: n.isMultiple(of: 2) ? a : b, fields: [:])
            baseline[item.key] = item
        }
        let unowned = ICloudItem(category: .appearance, id: "theme", profileID: nil, fields: [:])
        baseline[unowned.key] = unowned
        let ids = profileIDs(in: baseline)
        return [("the synced-profile set holds each profile once, and no unowned record", ids == [a, b]),
                ("a profile with no synced record is not in it", !ids.contains(UUID()))]
    }
}

private extension TabStore {
    func adopt(_ page: SpaceLayout.Page, on tab: Tab) {
        let name = page.customName.flatMap { TidyTitles.restoredName($0, at: page.savedURL, in: profileID, besides: tab) }
        if tab.workspaceName != name { tab.workspaceName = name }
    }

    /// The Spaces behind this window keep their tabs through a sync, under the synced names.
    func adoptNames(from spaces: [Space]) {
        for space in spaces {
            guard let kept = stashes[space.id]?.tabs, let layout = space.layout else { continue }
            for page in layout.tabs where page.kind == .pinned {
                if let tab = kept.first(where: { $0.id == page.id }) { adopt(page, on: tab) }
            }
        }
    }

    /// Reconcile shared library furniture without loading a page or changing selection.
    /// Existing removed furniture remains a normal local Today tab, preserving live work.
    func reconcileICloudLibrary(space: Space?, favourites: [URL]?, pins updatePins: Bool,
                               folders: Bool, defaults: UserDefaults) {
        let ready = sharingReady
        sharingReady = false
        let previous = tabs
        var updated = tabs
        if let favourites {
            let current = updated.filter { $0.kind == .favourite }
            var unused = current
            let replacement = favourites.map { url in
                if let i = unused.firstIndex(where: { $0.pinnedURL == url }) { return unused.remove(at: i) }
                let tab = makeBlankTab(as: .favourite)
                tab.restore(url: url, home: url, parked: Parked())
                return tab
            }
            let kept = Set(replacement.map(\.id))
            for tab in current where !kept.contains(tab.id) { tab.kind = .today }
            // A demoted tile is Today's now: keep the strip in section order (stable).
            updated = replacement + TabKind.allCases.dropFirst().flatMap { kind in
                updated.filter { $0.kind == kind }
            }
        }
        if folders, let layout = space?.layout {
            // A folder transfer also reclassifies its existing local pages when
            // pinned-tab records are disabled. Keep the page objects and navigation.
            let kinds = Dictionary(layout.tabs.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
            for tab in updated where tab.kind != .favourite {
                if let kind = kinds[tab.id], kind != tab.kind { tab.kind = kind }
            }
            updated = TabKind.allCases.flatMap { kind in updated.filter { $0.kind == kind } }
        }
        if updatePins, let space, let layout = space.layout {
            let current = updated.filter { $0.kind == .pinned }
            let unnamed = layout.pins.inLiveFolders
            let replacement = layout.tabs.filter { $0.kind == .pinned }.map { page in
                if let old = current.first(where: { $0.id == page.id }) {
                    adopt(page, on: old)
                    if let mine = old.pinnedURL, mine.absoluteString != page.savedURL.absoluteString {
                        // The page it stands for was replaced on another Mac. One that is
                        // open stays where it is; a sleeping one wakes on the new page.
                        let resting = old.suspended && old.atHome
                        old.replaceHome(with: page.savedURL)
                        if resting { old.park(url: page.savedURL, Parked(title: page.title)) }
                    }
                    return old
                }
                let tab = makeBlankTab(as: .pinned, id: page.id)
                tab.restore(url: page.url, home: page.savedURL, parked: Parked(title: page.title),
                            freezesName: !unnamed.contains(page.id.uuidString))
                tab.workspaceName = page.customName.flatMap { TidyTitles.restoredName($0, at: page.savedURL, in: profileID, besides: tab) }
                return tab
            }
            let kept = Set(replacement.map(\.id))
            for tab in current where !kept.contains(tab.id) { tab.kind = .today }
            updated = updated.filter { $0.kind == .favourite } + replacement + updated.filter { $0.kind == .today }
        }
        Motion.list {
            tabs = updated
            if let space, folders || updatePins {
                let lookup = Dictionary(tabs.compactMap { tab in tab.pinnedURL.map { ($0.absoluteString, tab.id.uuidString) } }, uniquingKeysWith: { first, _ in first })
                if let layout = space.layout {
                    let liveIDs = Set(tabs.map { $0.id.uuidString })
                    let identities = Dictionary(layout.tabs.map { ($0.id.uuidString, liveIDs.contains($0.id.uuidString) ? $0.id.uuidString : lookup[$0.savedURL.absoluteString]) }, uniquingKeysWith: { first, _ in first })
                    if folders || updatePins { self.pins = layout.pins.mapped { identities[$0] ?? nil } }
                    if folders { todayShape = layout.today.mapped { identities[$0] ?? nil } }
                } else {
                    for kind in [TabKind.pinned, .today] where folders || kind == .pinned {
                        if let bytes = defaults.data(forKey: Self.shapeKey(kind, space: space.id, profileID: profileID)),
                           let shape = try? JSONDecoder().decode(Pins.self, from: bytes) {
                            if kind == .pinned { self.pins = shape.mapped { lookup[$0] } }
                            else { todayShape = shape.mapped { lookup[$0] } }
                        }
                    }
                }
                syncShapes()
            }
        }
        sharingReady = ready
        spacesChanged(); applySpaceAppearance()
        captureLockedFolderBackdrop(); enforceFolderLocks()
        SharedTabs.synchronize(from: self)
        SharedTabs.release(previous.filter { old in !tabs.contains { $0 === old } }, excluding: self)
    }
}
