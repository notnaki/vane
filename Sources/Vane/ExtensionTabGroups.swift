import SwiftUI
import WebKit

/// `chrome.tabGroups`, `tabs.group` and `tabs.ungroup` for system WebKit, which has none
/// of them, mapped onto Vane's sidebar folders. Vendor resources remain unchanged.
///
/// What a group is in Vane: a folder in Today, in the Space a window is showing. Pinned
/// tabs and Favourites are never grouped; they stay where the user put them. A tab's
/// group is the folder it sits in directly. Locked folders and live folders are not
/// groups. An extension may read every group, but it may change, fill or empty only the
/// folders an extension made (`Folder.extensionOwner`). A folder the user made is theirs.
/// An extension-made folder that loses its last tab goes, as Chrome removes an empty
/// group; Today removes empty folders anyway (`Pins.removeEmptyFolders`).
@MainActor package enum ExtensionTabGroupsAPI {
    /// Never a resource: the host consumes this URL before anything can load it.
    package nonisolated static let bridgePath = "/__vane_tab_groups__"
    package nonisolated static let permission = "tabGroups"
    package nonisolated static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    /// MV3 only, as the stand-in and the review that names the permission.
    package nonisolated static func declared(_ manifest: [String: Any]) -> Bool {
        manifest["manifest_version"] as? Int == 3 && (manifest["permissions"] as? [String])?.contains(permission) == true
    }
}

/// One profile's tab groups as extensions see them: a stable number per folder for the
/// session, and the events each extension is owed.
@MainActor package final class ExtensionTabGroups {
    package let profileID: UUID
    package var numbers: [UUID: Int] = [:]
    package var folders: [Int: UUID] = [:]
    private var windowNumbers: [ObjectIdentifier: Int] = [:]
    // A Space shares its tabs and folder IDs across windows. Keep the
    // requested presentation window rather than whichever store sync saw first.
    package var groupWindows: [UUID: UUID] = [:]
    private var nextNumber = 1
    /// What the last look found, by group number; nil until the first look announces nothing.
    private var seen: [Int: (state: String, json: [String: Any], isPrivate: Bool)]?
    package var logs: [ObjectIdentifier: (next: Int, items: [(sequence: Int, item: [String: Any])])] = [:]
    package var waiters: [ObjectIdentifier: [UUID: CheckedContinuation<Void, Never>]] = [:]
    package var crowdedPollDelay: TimeInterval = 1

    init(profileID: UUID) { self.profileID = profileID }

    package var stores: [TabStore] {
        TabStore.all.filter { $0.profileID == profileID && !$0.isParked && $0.window != nil && !$0.isLittle }
    }

    package func visible(_ store: TabStore, to context: WKWebExtensionContext) -> Bool {
        !store.isPrivate || context.hasAccessToPrivateData
    }

    /// The folders that are groups: Today's, not Touch ID ones, and not filled by a live source.
    package func groups(in store: TabStore) -> [Folder] {
        store.todayShape.entries.compactMap(\.folder).filter { $0.live == nil && !Self.protected($0.id, in: store.todayShape) && !Self.isHome($0) }
    }

    /// A Touch ID folder, or inside one, even while unlocked: dissolving, moving or
    /// ungrouping would carry its rows out of the lock, which only "Remove Lock…" may do.
    package static func protected(_ row: UUID, in shape: Pins) -> Bool {
        !shape.lockedFolders(for: row.uuidString, unlocked: []).isEmpty
    }

    package func number(for folder: UUID) -> Int {
        if let known = numbers[folder] { return known }
        defer { nextNumber += 1 }
        numbers[folder] = nextNumber
        folders[nextNumber] = folder
        return nextNumber
    }

    package func windowNumber(_ store: TabStore) -> Int {
        if let known = windowNumbers[ObjectIdentifier(store)] { return known }
        defer { nextNumber += 1 }
        windowNumbers[ObjectIdentifier(store)] = nextNumber
        return nextNumber
    }

    package func json(_ folder: Folder, in store: TabStore) -> [String: Any] {
        let owner = groupWindows[folder.id].flatMap { id in
            stores.first { $0.windowID == id && $0.isPrivate == store.isPrivate &&
                $0.currentSpaceID == store.currentSpaceID && $0.todayShape.folder(folder.id) != nil }
        }
        return ["id": number(for: folder.id), "title": folder.name, "color": folder.groupColor ?? "grey",
         "collapsed": folder.collapsed, "window": windowNumber(owner ?? store)]
    }

    /// An extension that groups each of its sessions apart, as Claude does, would fill
    /// Today with folders of one name. Its top-level groups share one folder instead, named
    /// for it, from the second on. That folder is no group (`isHome`): the extension never
    /// sees it, and it goes once its groups have.
    package static func gather(_ group: UUID, owner: String, name: String, in shape: inout Pins) {
        let tops = Set(shape.entries.filter { $0.parent == nil }.compactMap(\.folder?.id))
        let top = { (id: UUID) in tops.contains(id) }
        guard top(group) else { return }
        let folders = shape.entries.compactMap(\.folder)
        if let home = folders.first(where: { Self.isHome($0, owner: owner) && top($0.id) }) {
            shape.move(group.uuidString, into: home.id)
            return
        }
        let siblings = folders.filter { $0.id != group && $0.extensionOwner == owner && !Self.isHome($0, owner: owner) && top($0.id) }
        guard let first = siblings.first, let home = shape.newFolder(named: name, next: first.id.uuidString) else { return }
        shape.edit(folder: home.id) { $0.extensionOwner = owner }
        for folder in siblings + [shape.folder(group)].compactMap({ $0 }) { shape.move(folder.id.uuidString, into: home.id) }
    }

    nonisolated static let gathersKey = "gatherExtensionGroups"
    /// Whether `gather` runs for the extension `owner`. Off unless the user turns it on, from
    /// one of its folders' menus or its page in Extensions.
    package static func gathers(_ owner: String) -> Bool { UserDefaults.vane.bool(forKey: gathersKey + "." + owner) }

    /// The switches on `owner`'s page in Extensions, once it is uninstalled.
    package static func forgetChoices(for owner: String) {
        for key in [gathersKey, dissolvesKey, dissolveAfterKey, ExtensionDebuggerAPI.backgroundKey] {
            UserDefaults.vane.removeObject(forKey: key + "." + owner)
        }
    }

    /// Turns `gather` on or off for `owner`, and rearranges Today in every window to match
    /// now: its groups into one folder named `name`, or that folder emptied out where it stood.
    package static func setGathers(_ on: Bool, owner: String, name: String) {
        UserDefaults.vane.set(on, forKey: gathersKey + "." + owner)
        for store in TabStore.all where !store.isLittle {
            store.syncShapes()
            var shape = store.todayShape
            let folders = shape.entries.compactMap(\.folder).filter { $0.extensionOwner == owner }
            if on {
                for folder in folders where !isHome(folder) { gather(folder.id, owner: owner, name: name, in: &shape) }
            } else {
                for home in folders where isHome(home) && !protected(home.id, in: shape) {
                    // Last first, so the groups keep their order where the folder was.
                    for child in shape.entries.filter({ $0.parent == home.id }).map(\.id).reversed() {
                        shape.move(child, next: home.id.uuidString, after: true)
                    }
                    shape.remove(folder: home.id)
                }
            }
            guard shape != store.todayShape else { continue }
            Motion.list {
                store.todayShape = shape
                store.applyOrder(.today)
            }
            store.savePins()
        }
    }

    package nonisolated static let dissolvesKey = "dissolveIdleExtensionGroups"
    /// Whether `dissolveIdle` may take `owner`'s finished groups apart. On unless the user
    /// turns it off, from the extension's page in Extensions.
    package static func dissolves(_ owner: String) -> Bool {
        UserDefaults.vane.object(forKey: dissolvesKey + "." + owner) as? Bool ?? true
    }
    package nonisolated static let dissolveAfterKey = "dissolveIdleExtensionGroupsAfter"
    package nonisolated static let defaultDissolveAfter: TimeInterval = 10 * 60
    /// How long `owner`'s group sits untouched before `dissolveIdle` takes it apart;
    /// `fallback` unless the user picked a time on the extension's page.
    package static func dissolveAfter(_ owner: String, fallback: TimeInterval = defaultDissolveAfter) -> TimeInterval {
        UserDefaults.vane.object(forKey: dissolveAfterKey + "." + owner) as? TimeInterval ?? fallback
    }

    /// The folder `gather` keeps an extension's groups in: the extension's, with no colour.
    package static func isHome(_ folder: Folder, owner: String? = nil) -> Bool {
        folder.extensionOwner != nil && folder.groupColor == nil && (owner == nil || folder.extensionOwner == owner)
    }

    // MARK: Events

    package func listeners(_ contexts: [WKWebExtensionContext]) -> [WKWebExtensionContext] {
        contexts.filter { ExtensionTabGroupsAPI.declared($0.webExtension.manifest) }
    }

    /// Announce groups made, changed and gone since the last look, whoever changed them.
    // ponytail: looked at when the host syncs (tab changes) and after each extension call.
    // A user's rename or fold with no tab change is announced at the next of those.
    package func sync(contexts: [WKWebExtensionContext]) {
        let live = Set(stores.map(ObjectIdentifier.init))
        windowNumbers = windowNumbers.filter { live.contains($0.key) }
        let windows = Set(stores.map(\.windowID))
        groupWindows = groupWindows.filter { windows.contains($0.value) && numbers[$0.key] != nil }
        let listening = listeners(contexts)
        guard !listening.isEmpty else { seen = nil; return }
        var now: [Int: (state: String, json: [String: Any], isPrivate: Bool)] = [:]
        for store in stores {
            for folder in groups(in: store) where now[number(for: folder.id)] == nil {
                now[number(for: folder.id)] = ("\(folder.name)\u{0}\(folder.groupColor ?? "")\u{0}\(folder.collapsed)",
                                               json(folder, in: store), store.isPrivate)
            }
        }
        guard let before = seen else { seen = now; return }
        seen = now
        func send(_ type: String, _ group: (state: String, json: [String: Any], isPrivate: Bool)) {
            for listener in listening where !group.isPrivate || listener.hasAccessToPrivateData {
                emit(["type": type, "group": group.json], to: listener)
            }
        }
        for (number, group) in before.sorted(by: { $0.key < $1.key }) where now[number] == nil { send("removed", group) }
        for (number, group) in now.sorted(by: { $0.key < $1.key }) {
            if let old = before[number] { if old.state != group.state { send("updated", group) } } else { send("created", group) }
        }
    }

    package func wait(_ key: ObjectIdentifier) async {
        let id = UUID()
        await withCheckedContinuation { continuation in
            waiters[key, default: [:]][id] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(25))
                self?.waiters[key]?.removeValue(forKey: id)?.resume()
            }
        }
    }

    package func emit(_ item: [String: Any], to context: WKWebExtensionContext) {
        let key = ObjectIdentifier(context)
        var log = logs[key] ?? (0, [])
        log.items.append((log.next, item))
        log.next += 1
        if log.items.count > 256 { log.items.removeFirst(log.items.count - 256) }
        logs[key] = log
        for waiter in (waiters.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }

    func forget(_ context: WKWebExtensionContext) {
        let key = ObjectIdentifier(context)
        logs[key] = nil
        for waiter in (waiters.removeValue(forKey: key) ?? [:]).values { waiter.resume() }
    }
}
