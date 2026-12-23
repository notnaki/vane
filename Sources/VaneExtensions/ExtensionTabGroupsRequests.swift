import SwiftUI
import WebKit
import vane

/// `chrome.tabGroups`' requests: what `ExtensionTabGroupsAPI.script` asks over the bridge,
/// answered against Today's folders. The group numbers and events stay in `vane`.
extension ExtensionTabGroups {
    private typealias Failure = ExtensionHost.Failure

    private func locate(_ value: String?, for context: WKWebExtensionContext) throws -> (store: TabStore, folder: Folder) {
        guard let id = value.flatMap(Int.init).flatMap({ folders[$0] }),
              let store = stores.first(where: { visible($0, to: context) && groups(in: $0).contains { $0.id == id } }),
              let folder = store.todayShape.folder(id) else { throw Failure("No group with id: \(value ?? "").") }
        return (store, folder)
    }

    private func editable(_ folder: Folder) throws {
        guard folder.extensionOwner != nil else {
            throw Failure("“\(folder.name)” is a folder the user made. Extensions may change only the folders extensions made.")
        }
    }

    /// A tab of this profile's browser windows that the extension may see.
    package func resolve(_ shim: ExtTab?, for context: WKWebExtensionContext) throws -> (tab: vane.Tab, store: TabStore) {
        guard let tab = shim?.tab, let store = shim?.store, store.profileID == profileID,
              TabStore.all.contains(where: { $0 === store }), !store.isParked, store.window != nil,
              store.tabs.contains(where: { $0 === tab }) else {
            throw Failure("No tab with that id.")
        }
        guard !tab.isPrivate || context.hasAccessToPrivateData else {
            throw Failure("This extension is not allowed in private windows.")
        }
        return (tab, store)
    }

    func groupable(_ tab: Tab, in store: TabStore) throws {
        guard !store.isTabLocked(tab.id) else { throw Failure("No tab with that id.") }
        guard !Self.protected(tab.id, in: store.todayShape) else { throw Failure("This tab is in a locked folder.") }
        guard !store.isLittle else { throw Failure("A Little Vane window has no sidebar to hold a group.") }
        guard tab.kind == .today else {
            throw Failure("Extensions may group and move only Today tabs. Pinned tabs and Favourites stay where the user put them.")
        }
    }

    /// The tabs a request names by the tokens `token` gave for them. A tab that has
    /// closed or left this profile's windows since is refused, so is the whole request.
    private func named(_ value: String?, for context: WKWebExtensionContext) throws -> [(tab: Tab, store: TabStore)] {
        let tokens = (value ?? "").split(separator: ",").map { UUID(uuidString: String($0)) }
        guard !tokens.isEmpty else { throw Failure("No tab with that id.") }
        return try tokens.map { token in
            guard let token, let store = TabStore.all.first(where: { $0.tabs.contains { $0.id == token } }),
                  let tab = store.tabs.first(where: { $0.id == token }) else { throw Failure("No tab with that id.") }
            return try resolve(ExtTab(tab, in: store), for: context)
        }
    }

    /// Make `shape` Today's, unless that would take away a folder the user made: Today drops
    /// empty folders, so an extension folder leaving the user's folder could empty it.
    /// With `check`, only says whether it may.
    private func commit(_ shape: Pins, to store: TabStore, check: Bool) throws {
        var pruned = shape
        pruned.removeEmptyFolders()
        if let lost = store.todayShape.entries.compactMap(\.folder)
            .first(where: { $0.extensionOwner == nil && pruned.folder($0.id) == nil }) {
            throw Failure("That would empty “\(lost.name)”, a folder the user made.")
        }
        guard !check else { return }
        Motion.list {
            store.todayShape = shape
            store.applyOrder(.today)
        }
        store.savePins()
    }

    /// A split is one sidebar row: its Today panes join or leave a group together, as a
    /// sidebar drag carries them (`sidebarMoveTabs`). One pane alone would tear the row in two.
    private func withSplitPanes(_ tabs: [Tab], in store: TabStore) -> [Tab] {
        var seen = Set<UUID>()
        return tabs.flatMap { tab -> [Tab] in
            let ids: [UUID] = store.split(containing: tab.id)?.tabs ?? [tab.id]
            return ids.compactMap { id in store.tabs.first { $0.id == id && ($0.id == tab.id || $0.kind == .today) } }
        }.filter { seen.insert($0.id).inserted }
    }

    /// `tabs.group`: the tabs into the group `into`, or into a new folder made where the
    /// first is, all at once or not at all. Returns the group's number.
    func group(_ tabs: [Tab], in store: TabStore, into value: String?, for context: WKWebExtensionContext) throws -> Int {
        let tabs = withSplitPanes(tabs, in: store)
        for tab in tabs { try groupable(tab, in: store) }
        store.syncShapes()
        var shape = store.todayShape
        let keys = tabs.map(\.id.uuidString)
        let target: UUID
        if let value {
            let folder = try locate(value, for: context).folder
            guard shape.folder(folder.id) != nil else { throw Failure("Vane cannot group tabs across windows.") }
            try editable(folder)
            target = folder.id
        } else {
            // Beside the first tab, or beside the extension's folder it is leaving, at that level.
            let beside = shape.folder(holding: keys[0])?.id.uuidString ?? keys[0]
            guard let made = shape.newFolder(named: context.webExtension.displayName ?? "Group", next: beside)
            else { throw Failure("Folders nest \(Pins.maxDepth + 1) deep at most.") }
            let owner = context.baseURL.host ?? ""
            shape.edit(folder: made.id) { $0.extensionOwner = owner; $0.groupColor = "grey" }
            if Self.gathers(owner) { Self.gather(made.id, owner: owner, name: made.name, in: &shape) }
            target = made.id
        }
        for key in keys {
            guard let current = shape.folder(holding: key) else { shape.move(key, into: target); continue }
            guard current.id != target else { continue }
            try editable(current)
            shape.move(key, into: target)
        }
        try commit(shape, to: store, check: false)
        if value == nil { groupWindows[target] = store.windowID }
        return number(for: target)
    }

    /// `tabs.ungroup`: each tab out of its folder, to just after it. A tab in no group, or
    /// one that cannot be in a group, is left alone, as in Chrome. With `check`, changes nothing.
    func ungroup(_ tabs: [Tab], in store: TabStore, check: Bool = false) throws {
        guard !store.isLittle else { return }
        let tabs = withSplitPanes(tabs, in: store)
        store.syncShapes()
        var shape = store.todayShape
        let groups = Set(groups(in: store).map(\.id))
        // Last first, so tabs leaving one folder keep their order after it.
        for tab in tabs.reversed() where tab.kind == .today && !store.isTabLocked(tab.id) {
            let key = tab.id.uuidString
            guard let folder = shape.folder(holding: key), groups.contains(folder.id) else { continue }
            try editable(folder)
            shape.move(key, next: folder.id.uuidString, after: true)
        }
        try commit(shape, to: store, check: check)
    }

    package func handle(_ request: ExtensionDebuggerAPI.Request, tab shim: ExtTab?, window: ExtWindow?,
                contexts: [WKWebExtensionContext], for context: WKWebExtensionContext,
                reply: (Any) -> ExtensionBridgeReply) async throws -> ExtensionBridgeReply {
        // `tabs.group`, `ungroup`, `move` and `groupId` need no permission, as in Chrome.
        guard ["window", "token", "fail", "group", "ungroup", "moveTabs"].contains(request.operation)
                || ExtensionTabGroupsAPI.declared(context.webExtension.manifest) else {
            throw Failure("This extension has not requested the tabGroups permission.")
        }
        let values = request.values
        switch request.operation {
        case "window":
            guard let store = window?.store, store.profileID == profileID, TabStore.all.contains(where: { $0 === store }),
                  visible(store, to: context) else { throw Failure("No window with that id.") }
            let groups = store.isLittle ? [] : groups(in: store)
            let numbered = Dictionary(groups.map { ($0.id, number(for: $0.id)) }, uniquingKeysWith: { a, _ in a })
            var holder: [String: UUID] = [:]
            for entry in store.todayShape.entries { if let tab = entry.tab, let parent = entry.parent { holder[tab] = parent } }
            let reads = context.hasPermission(.tabs), declared = ExtensionTabGroupsAPI.declared(context.webExtension.manifest)
            return reply(["window": windowNumber(store), "groups": declared ? groups.map { json($0, in: store) } : [],
                          "tabs": store.accessibleTabs.map { tab in
                var facts = Self.facts(of: tab, address: reads, icon: reads || tab.currentURL.map { context.hasAccess(to: $0) } == true)
                facts["group"] = holder[tab.id.uuidString].flatMap { numbered[$0] } ?? -1
                return facts
            }])
        case "get":
            let found = try locate(values["groupId"], for: context)
            return reply(json(found.folder, in: found.store))
        case "token":
            return reply(try resolve(shim, for: context).tab.id.uuidString)
        case "fail":
            throw Failure(values["message"] ?? "")
        case "group", "moveTabs":
            let named = try named(values["tabs"], for: context)
            let store: TabStore
            if values["targetWindow"] == "true" {
                guard let target = window?.store, stores.contains(where: { $0 === target }),
                      visible(target, to: context) else { throw Failure("No window with that id.") }
                store = target
            } else { store = named[0].store }
            if request.operation == "moveTabs" {
                guard let index = values["index"].flatMap(Int.init) else { throw Failure("A tab moves to an integer index.") }
                try moveTabs(named.map(\.tab), to: index < 0 ? .max : index, in: store)
                store.extensions.sync()
                return reply([String: Any]())
            }
            guard named.allSatisfy({ item in store.tabs.contains { $0 === item.tab } }) else {
                throw Failure("Vane cannot group tabs across windows.")
            }
            let number = try group(named.map(\.tab), in: store, into: values["groupId"], for: context)
            sync(contexts: contexts)
            return reply(["groupId": number])
        case "ungroup":
            // Every window is checked before any changes, so all of them change or none.
            var byStore: [(store: TabStore, tabs: [Tab])] = []
            for (tab, store) in try named(values["tabs"], for: context) {
                if let i = byStore.firstIndex(where: { $0.store === store }) { byStore[i].tabs.append(tab) }
                else { byStore.append((store, [tab])) }
            }
            for (store, tabs) in byStore { try ungroup(tabs, in: store, check: true) }
            for (store, tabs) in byStore {
                // Windows on one Space share Today; settle the last window's change into this
                // one first, or this write would put it back.
                if store.sharingReady { SharedTabs.flush() }
                try ungroup(tabs, in: store)
            }
            sync(contexts: contexts)
            return reply([String: Any]())
        case "update":
            let (store, folder) = try locate(values["groupId"], for: context)
            try editable(folder)
            if let color = values["color"], !ExtensionTabGroupsAPI.colors.contains(color) {
                throw Failure("Invalid color: \(color).")
            }
            Motion.list {
                store.todayShape.edit(folder: folder.id) { folder in
                    if let title = values["title"] { folder.name = title }
                    if let color = values["color"] { folder.groupColor = color }
                    if let collapsed = values["collapsed"].flatMap(Bool.init) { folder.collapsed = collapsed }
                }
            }
            store.savePins()
            sync(contexts: contexts)
            return reply(json(store.todayShape.folder(folder.id) ?? folder, in: store))
        case "move":
            let (store, folder) = try locate(values["groupId"], for: context)
            try editable(folder)
            guard let index = values["index"].flatMap(Int.init) else { throw Failure("A group moves to an integer index.") }
            // A window on the same Space shows the same folders, so the group moves there as
            // it would in its own window, and belongs to that window from now on.
            var owner: TabStore?
            if values["targetWindow"] == "true" {
                guard let target = window?.store, stores.contains(where: { $0 === target }),
                      visible(target, to: context) else { throw Failure("No window with that id.") }
                // Settle a change still on its way between the windows first.
                SharedTabs.flush()
                guard target.isPrivate == store.isPrivate, target.currentSpaceID == store.currentSpaceID,
                      target.todayShape.folder(folder.id) != nil else {
                    throw Failure("That window shows another Space; Vane cannot move tab groups between Spaces.")
                }
                owner = target
            }
            try move(folder.id, to: index, in: store)
            if let owner { groupWindows[folder.id] = owner.windowID }
            sync(contexts: contexts)
            let moved = json(store.todayShape.folder(folder.id) ?? folder, in: store)
            for listener in listeners(contexts) where visible(store, to: listener) {
                emit(["type": "moved", "group": moved], to: listener)
            }
            return reply(moved)
        case "events":
            let key = ObjectIdentifier(context)
            if let after = values["after"].flatMap(Int.init), after >= logs[key]?.next ?? 0 {
                // Eight calls are held open per extension; one more is answered empty, later.
                if (waiters[key]?.count ?? 0) < 8 { await wait(key) } else { try? await Task.sleep(for: .seconds(crowdedPollDelay)) }
            }
            let after = values["after"].flatMap(Int.init) ?? .max
            let log = logs[key]
            return reply(["cursor": log?.next ?? 0, "events": (log?.items ?? []).filter { $0.sequence >= after }.map(\.item)])
        default:
            throw Failure("Unknown tab group request.")
        }
    }

    /// What Chrome says of a tab and WebKit's leaves out: whether it is asleep, when it was
    /// last used, its icon, and, with the `tabs` permission, its address and title.
    private static func facts(of tab: Tab, address: Bool, icon: Bool) -> [String: Any] {
        var out: [String: Any] = ["discarded": tab.suspended || tab.existingWeb == nil, "autoDiscardable": true, "frozen": false,
                                  "lastAccessed": (tab.lastActive.timeIntervalSince1970 * 1000).rounded()]
        if address {
            out["url"] = tab.currentURL?.absoluteString ?? ""
            out["title"] = tab.title
        }
        if icon, tab.favicon != nil, let url = tab.currentURL {
            out["favIconUrl"] = Favicons.cache(for: tab.profileID).address(for: url)?.absoluteString
        }
        return out
    }

    /// `tabs.move` and `tabs.create({index})`: as in Chrome, the first tab ends up at `index`
    /// once the moved ones are left out and the others follow it. Today's tabs only, and none
    /// goes into another folder: beside one's tab means before that folder.
    package func moveTabs(_ tabs: [vane.Tab], to index: Int, in store: TabStore) throws {
        guard tabs.allSatisfy({ tab in store.tabs.contains { $0 === tab } }) else {
            throw Failure("Vane cannot move tabs to another window.")
        }
        for tab in tabs { try groupable(tab, in: store) }
        // Settle another window's change into this one first, or this write would put it back.
        if store.sharingReady { SharedTabs.flush() }
        store.syncShapes()
        var shape = store.todayShape
        func place(_ key: String, beside row: String, after: Bool) throws {
            let from = shape.folder(holding: key)
            var row = row
            if from?.id != shape.folder(holding: row)?.id, let i = shape.index(of: row), let top = shape.ancestors(of: i).last {
                row = top.uuidString
            }
            if let from, shape.folder(holding: row)?.id != from.id { try editable(from) }
            shape.move(key, next: row, after: after)
        }
        let others = store.accessibleTabs.filter { tab in !tabs.contains { $0 === tab } }
        let index = min(max(0, index), others.count)
        var previous: String?
        for tab in tabs {
            let key = tab.id.uuidString, home = shape.folder(holding: key)
            defer { previous = key }
            if let previous { try place(key, beside: previous, after: true); continue }
            let before = index > 0 ? others[index - 1].id.uuidString : nil
            if let home, let before, shape.folder(holding: before)?.id == home.id {
                try place(key, beside: before, after: true)
            } else if index < others.count, others[index].kind == .today {
                try place(key, beside: others[index].id.uuidString, after: false)
            } else {
                if let home { try editable(home) }
                // Past the last tab, or among the pinned rows, which come first.
                shape.put(key, at: Pins.Spot(parent: nil, index: index < others.count ? 0 : .max))
            }
        }
        try commit(shape, to: store, check: false)
    }

    /// `tabGroups.move`: as in Chrome, the group's first tab ends up at `index` — the folder
    /// lands before the tab that is at `index` once the group's own tabs are left out, or at
    /// the end of Today for -1 or an index past the last tab. An index among the pinned rows
    /// and Favourites, which come first, means the head of Today.
    private func move(_ folder: UUID, to index: Int, in store: TabStore) throws {
        let key = folder.uuidString
        var shape = store.todayShape
        let inside = Set(shape.tabs(in: folder))
        let others = store.accessibleTabs.filter { !inside.contains($0.id.uuidString) }
        if index >= 0, index < others.count {
            let target = others[index].id.uuidString
            if others[index].kind == .today, let i = shape.index(of: target) {
                shape.move(key, next: shape.ancestors(of: i).last?.uuidString ?? target, after: false)
            } else { shape.put(key, at: Pins.Spot(parent: nil, index: 0)) }
        } else {
            shape.put(key, at: Pins.Spot(parent: nil, index: .max))
        }
        try commit(shape, to: store, check: false)
    }
}
