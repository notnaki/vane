import Foundation
import vane
import VaneCore

/// Native folder IDs and pages are shared with Vane’s flat bookmark manager.
/// Extensions additionally see a profile-local hierarchy below Other Bookmarks.
@MainActor enum ExtensionBookmarksAPI {
    nonisolated static let script = #"""
        if (declared.has('bookmarks') && typeof api.bookmarks?.getTree !== 'function') {
          const on = feed('bookmarks.watch');
          const call = (op, args = {}) => on.settled().then(() => ask('bookmarks.' + op, args));
          const plain = value => JSON.parse(JSON.stringify(value ?? {}));
          Object.defineProperty(api, 'bookmarks', {configurable: true, value: {
            get(ids, callback) { return answer(call('get', {ids: [ids].flat().map(String)}), callback); },
            getChildren(id, callback) { return answer(call('children', {id: String(id)}), callback); },
            getRecent(count, callback) { return answer(call('recent', {count}), callback); },
            getTree(callback) { return answer(call('tree', {id: '0'}).then(node => [node]), callback); },
            getSubTree(id, callback) { return answer(call('tree', {id: String(id)}).then(node => [node]), callback); },
            search(query, callback) { return answer(call('search', typeof query === 'string' ? {query} : plain(query)), callback); },
            create(bookmark, callback) { return answer(call('create', plain(bookmark)), callback); },
            move(id, destination, callback) { return answer(call('move', {...plain(destination), id: String(id)}), callback); },
            update(id, changes, callback) { return answer(call('update', {...plain(changes), id: String(id)}), callback); },
            remove(id, callback) { return answer(done(call('remove', {id: String(id)})), callback); },
            removeTree(id, callback) { return answer(done(call('remove', {id: String(id), tree: true})), callback); },
            onCreated: on('onCreated'), onRemoved: on('onRemoved'), onChanged: on('onChanged'), onMoved: on('onMoved')
          }});
        }
        """#

    /// What changed between two flat lists (`nodes`), as Chrome's events: removals, then
    /// additions, moves (to another folder) and edits.
    nonisolated static func events(from old: [String: [String: Any]], to new: [String: [String: Any]], reordered: String? = nil) -> [[Any]] {
        func text(_ node: [String: Any]?, _ key: String) -> String? { node?[key] as? String }
        var out: [[Any]] = []
        let removed = old.filter { new[$0.key] == nil }
        let contents = Dictionary(grouping: removed.values) { text($0, "parentId") ?? "" }
        func subtree(_ node: [String: Any]) -> [String: Any] {
            guard node["url"] == nil else { return node }
            var node = node
            node["children"] = (contents[text(node, "id") ?? ""] ?? [])
                .sorted { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }.map(subtree)
            return node
        }
        // One event for a folder, none for what went with it.
        for (id, node) in removed.sorted(by: { $0.key < $1.key }) where removed[text(node, "parentId") ?? ""] == nil {
            out.append(["onRemoved", id, ["parentId": node["parentId"] ?? "", "index": node["index"] ?? 0, "node": subtree(node)]])
        }
        for (id, node) in new.sorted(by: { ($0.value["index"] as? Int ?? 0, $0.key) < ($1.value["index"] as? Int ?? 0, $1.key) }) {
            guard let before = old[id] else { out.append(["onCreated", id, node]); continue }
            if text(before, "parentId") != text(node, "parentId")
                || (id == reordered && before["index"] as? Int != node["index"] as? Int) {
                out.append(["onMoved", id, ["parentId": node["parentId"] ?? "", "index": node["index"] ?? 0,
                                            "oldParentId": before["parentId"] ?? "", "oldIndex": before["index"] ?? 0]])
            }
            if text(before, "title") != text(node, "title") || text(before, "url") != text(node, "url") {
                var change: [String: Any] = ["title": node["title"] ?? ""]
                if let url = node["url"] { change["url"] = url }
                out.append(["onChanged", id, change])
            }
        }
        return out
    }

    nonisolated static func id(_ row: Int64) -> String { String(row + 2) }
    nonisolated static func row(_ id: String) -> Int64? { Int64(id).flatMap { $0 > 2 ? $0 - 2 : nil } }
}

@MainActor final class ExtensionBookmarks {
    private struct Tree {
        var nodes: [String: [String: Any]] = [:]
        var children: [String: [String]] = [:]
        func isFolder(_ id: String) -> Bool { nodes[id] != nil && nodes[id]?["url"] == nil }
    }
    private let store: Store
    private lazy var log = ExtensionEventLog { [weak self] in
        guard let self, let observer else { return }
        NotificationCenter.default.removeObserver(observer)
        self.observer = nil
    }
    private var known: [String: [String: Any]]?
    private var observer: NSObjectProtocol?

    // The native manager is flat. Persist only extension hierarchy and ordering
    // metadata, never titles or URLs. A missing parent promotes its children.
    private let key: String
    private var parents: [String: String]
    private var order: [String: [String]]
    private var editing = false

    init(store: Store, profileID: UUID) {
        self.store = store
        key = ProfileManager.defaultsKey("extensionBookmarkTree", profileID)
        let saved = UserDefaults.vane.dictionary(forKey: key)
        parents = saved?["parents"] as? [String: String] ?? [:]
        order = saved?["order"] as? [String: [String]] ?? [:]
    }

    private func place(_ id: String, under parent: String?, index: Int?, in tree: Tree) {
        let target = parent ?? "2"
        if tree.isFolder(id) || ExtensionBookmarksAPI.row(id) == nil { parents[id] = parent }
        var index = index
        // Chrome's index counts the list as it was, with the node still in it.
        if let to = index, let from = (tree.children[target] ?? []).firstIndex(of: id), from < to { index = to - 1 }
        var children = (tree.children[target] ?? []).filter { $0 != id }
        children.insert(id, at: min(max(0, index ?? children.count), children.count))
        order[target] = children
    }

    private func saveLayout() {
        let current = tree()
        parents = parents.filter { current.isFolder($0.key) && current.isFolder($0.value) }
        order = order.compactMapValues { $0.isEmpty ? nil : $0 }
        for id in Array(order.keys) { order[id] = current.children[id] }
        UserDefaults.vane.set(["parents": parents, "order": order] as [String: Any], forKey: key)
    }

    private func tree() -> Tree {
        var tree = Tree()
        func add(_ node: [String: Any], under parent: String?) {
            var node = node
            node["syncing"] = false
            if let parent {
                node["parentId"] = parent
                node["index"] = tree.children[parent, default: []].count
                tree.children[parent, default: []].append(node["id"] as? String ?? "")
            }
            tree.nodes[node["id"] as? String ?? ""] = node
        }
        add(["id": "0", "title": ""], under: nil)
        add(["id": "1", "title": "Bookmarks bar", "folderType": "bookmarks-bar"], under: "0")
        add(["id": "2", "title": "Other bookmarks", "folderType": "other"], under: "0")
        let folders = store.bookmarkFolders()
        let folderIDs = Set(folders.map(\.id))
        for folder in folders {
            var ancestor = parents[folder.id], seen: Set<String> = [folder.id]
            while let id = ancestor, seen.count <= 64, seen.insert(id).inserted { ancestor = parents[id] }
            let parent = ancestor == nil ? parents[folder.id].flatMap { folderIDs.contains($0) ? $0 : nil } : nil
            add(["id": folder.id, "title": folder.name], under: parent ?? "2")
        }
        // ponytail: a page still being saved behind an import (negative id) shows once it lands.
        for mark in store.managedBookmarks().filter({ $0.id > 0 }).sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            add(["id": ExtensionBookmarksAPI.id(mark.id), "title": mark.title, "url": mark.url, "dateAdded": mark.at.chromeTime],
                under: mark.folderID.flatMap { folderIDs.contains($0) ? $0 : nil } ?? "2")
        }
        for (parent, saved) in order {
            guard let children = tree.children[parent] else { continue }
            var remaining = Set(children)
            let sorted = saved.filter { remaining.remove($0) != nil } + children.filter { remaining.contains($0) }
            tree.children[parent] = sorted
            for (index, id) in sorted.enumerated() { tree.nodes[id]?["index"] = index }
        }
        return tree
    }

    private func render(_ id: String, in tree: Tree) -> [String: Any] {
        var node = tree.nodes[id] ?? [:]
        if tree.isFolder(id) { node["children"] = (tree.children[id] ?? []).map { render($0, in: tree) } }
        return node
    }

    private func node(_ arguments: [String: Any], _ key: String = "id", in tree: Tree) throws -> String {
        guard let id = arguments[key] as? String, tree.nodes[id] != nil else {
            throw ExtensionHost.Failure(key == "id" ? "Can't find bookmark for id." : "Can't find parent bookmark for id.")
        }
        return id
    }

    private func checkDepth(_ parent: String?, moving folder: String? = nil, in tree: Tree) throws {
        var ancestor = parent, depth = 1
        while let id = ancestor, id != "2" {
            guard id != folder else { throw ExtensionHost.Failure("Cannot move a folder inside itself.") }
            depth += 1
            ancestor = tree.nodes[id]?["parentId"] as? String
        }
        var level = [folder].compactMap { $0 }
        while !level.isEmpty {
            level = level.flatMap { tree.children[$0] ?? [] }.filter(tree.isFolder)
            if !level.isEmpty { depth += 1 }
        }
        guard depth <= 64 else { throw ExtensionHost.Failure("Bookmark folders can nest at most 64 levels.") }
    }

    private func destination(_ parent: String, in tree: Tree) throws -> String? {
        switch parent {
        case "0": throw ExtensionHost.Failure("Can't modify the root bookmark folders.")
        case "1": throw ExtensionHost.Failure("Vane has no bookmarks bar. Use Other bookmarks (id \"2\").")
        case "2": return nil
        default:
            guard tree.isFolder(parent) else { throw ExtensionHost.Failure("Parameter 'parentId' does not specify a folder.") }
            return parent
        }
    }

    private func failed(_ fallback: String) -> ExtensionHost.Failure {
        ExtensionHost.Failure(store.lastHistoryError ?? fallback)
    }

    private func web(_ value: Any?) throws -> URL {
        guard let text = value as? String, let url = URL(page: text), url.scheme != nil else { throw ExtensionHost.Failure("Invalid URL.") }
        guard ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else {
            throw ExtensionHost.Failure("Vane bookmarks web addresses only.")
        }
        return url
    }

    func answer(_ operation: String, _ arguments: [String: Any]) async throws -> Any {
        let tree = tree()
        func modifiable(_ id: String) throws -> String {
            guard !["0", "1", "2"].contains(id) else { throw ExtensionHost.Failure("Can't modify the root bookmark folders.") }
            return id
        }
        // Its own flag: `create` may wait, and another call can answer meanwhile.
        let edits = ["create", "move", "remove"].contains(operation)
        if edits { editing = true }
        defer {
            if edits {
                editing = false
                saveLayout()
                if known != nil { changed(reordered: operation == "move" ? arguments["id"] as? String : nil) }
            }
        }
        switch operation {
        case "get":
            return try (arguments["ids"] as? [String] ?? []).map { try node(["id": $0], in: tree) }.map { tree.nodes[$0] ?? [:] }
        case "children":
            return (tree.children[try node(arguments, in: tree)] ?? []).map { tree.nodes[$0] ?? [:] }
        case "recent":
            guard let count = (arguments["count"] as? NSNumber)?.intValue, count >= 1 else {
                throw ExtensionHost.Failure("numberOfItems cannot be less than 1.")
            }
            return tree.nodes.values.filter { $0["url"] != nil }
                .sorted { ($0["dateAdded"] as? Double ?? 0) > ($1["dateAdded"] as? Double ?? 0) }.prefix(count).map { $0 }
        case "tree":
            return render(try node(arguments, in: tree), in: tree)
        case "search":
            let words = (arguments["query"] as? String ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            let url = (arguments["url"] as? String).map(ExtensionHistoryAPI.normalized), title = arguments["title"] as? String
            return tree.nodes.values.filter { node in
                guard !["0", "1", "2"].contains(node["id"] as? String ?? "") else { return false }
                let haystack = ((node["title"] as? String ?? "") + " " + (node["url"] as? String ?? "")).lowercased()
                return words.allSatisfy(haystack.contains) && (url == nil || (node["url"] as? String).map(ExtensionHistoryAPI.normalized) == url)
                    && (title == nil || node["title"] as? String == title)
            }.sorted { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") }
        case "create":
            guard arguments["type"] == nil else { throw ExtensionHost.Failure("Unsupported bookmark type.") }
            let parent = try destination(arguments["parentId"] as? String ?? "2", in: tree)
            let title = arguments["title"] as? String ?? ""
            if arguments["url"] == nil {
                try checkDepth(parent, in: tree)
                guard let folder = store.createBookmarkFolder(named: title) else {
                    throw failed("A Vane folder needs a name no other folder has.")
                }
                place(folder.id, under: parent, index: arguments["index"] as? Int, in: tree)
                return self.tree().nodes[folder.id] ?? [:]
            }
            let url = ExtensionHistoryAPI.normalized(try web(arguments["url"]))
            guard !store.isBookmarked(url) else { throw ExtensionHost.Failure("That URL is already bookmarked.") }
            func saved() -> Bookmark? {
                store.managedBookmarks(matching: url.absoluteString).first { $0.url == url.absoluteString && $0.id > 0 }
            }
            guard store.addBookmarks([(url, title)], to: parent) == 1 else { throw failed("Vane could not save the bookmark. Try again.") }
            var mark = saved()
            // Queued behind an import: it has no row, and so no id, until the queue is written.
            if mark == nil, await store.flushPendingWrites() { mark = saved() }
            guard let mark else { throw failed("Vane could not save the bookmark. Try again.") }
            place(ExtensionBookmarksAPI.id(mark.id), under: parent, index: arguments["index"] as? Int, in: self.tree())
            return self.tree().nodes[ExtensionBookmarksAPI.id(mark.id)] ?? [:]
        case "update":
            let id = try modifiable(try node(arguments, in: tree)), current = tree.nodes[id] ?? [:]
            let title = arguments["title"] as? String ?? current["title"] as? String ?? ""
            if let row = ExtensionBookmarksAPI.row(id) {
                let url = try arguments["url"].map { ExtensionHistoryAPI.normalized(try web($0)) } ?? web(current["url"])
                let parent = current["parentId"] as? String
                guard store.updateBookmark(row, url: url, title: title, folderID: parent == "2" ? nil : parent) else {
                    throw failed("Vane could not change the bookmark.")
                }
            } else {
                guard arguments["url"] == nil else { throw ExtensionHost.Failure("Can't set URL of a bookmark folder.") }
                guard store.renameBookmarkFolder(id, to: title) else { throw failed("A Vane folder needs a name no other folder has.") }
            }
            return self.tree().nodes[id] ?? [:]
        case "move":
            let id = try modifiable(try node(arguments, in: tree))
            let parent = try destination(try node(arguments["parentId"] == nil ? ["parentId": tree.nodes[id]?["parentId"] ?? ""] : arguments,
                                                  "parentId", in: tree),
                                         in: tree)
            if tree.isFolder(id) { try checkDepth(parent, moving: id, in: tree) }
            if let row = ExtensionBookmarksAPI.row(id), !store.moveBookmarks([row], to: parent) {
                throw failed("Vane could not move the bookmark.")
            }
            place(id, under: parent, index: arguments["index"] as? Int, in: tree)
            return self.tree().nodes[id] ?? [:]
        case "remove":
            let id = try modifiable(try node(arguments, in: tree))
            if let row = ExtensionBookmarksAPI.row(id) {
                guard store.deleteBookmarks([row]) else { throw failed("Vane could not remove the bookmark.") }
                return NSNull()
            }
            guard (tree.children[id] ?? []).isEmpty || arguments["tree"] as? Bool == true else {
                throw ExtensionHost.Failure("Can't remove non-empty folder (use recursive to force).")
            }
            var folders = [id], pages = Set<Int64>(), cursor = 0
            while cursor < folders.count {
                for child in tree.children[folders[cursor]] ?? [] {
                    if let row = ExtensionBookmarksAPI.row(child) { pages.insert(row) }
                    else { folders.append(child) }
                }
                cursor += 1
            }
            guard store.deleteBookmarks(pages) else { throw failed("Vane could not remove the bookmarks.") }
            for folder in folders.reversed() where !store.deleteBookmarkFolder(folder) {
                throw failed("Vane could not remove the folder.")
            }
            return NSNull()
        default:
            throw ExtensionHost.Failure("Vane does not answer bookmarks.\(operation).")
        }
    }

    /// The first call starts noting changes: every store write is compared with the last list.
    // ponytail: a navigation is a write too, so each one rereads the bookmarks while an
    // extension listens. A bookmarks-only notification would spare that read.
    func watch(_ arguments: [String: Any]) async -> Any {
        if observer == nil {
            known = tree().nodes
            observer = NotificationCenter.default.addObserver(forName: Store.wrote, object: store, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            }
        }
        return await log.answer(arguments)
    }

    private func changed(reordered: String? = nil) {
        guard !editing else { return }
        let now = tree().nodes
        for event in ExtensionBookmarksAPI.events(from: known ?? now, to: now, reordered: reordered) { log.append(event) }
        known = now
    }
}
