import Compression
import Foundation
import SQLite3
import vane
import VaneCore

/// Zen's sidebar — Spaces, their pinned tabs and folders, open tabs, and Essentials — read
/// into the same `ArcSidebar` the Arc import writes, so a Zen Space comes up through exactly
/// the same Space-writing path an Arc space does.
///
/// Zen keeps the layout in its session file (`zen-sessions.jsonlz4` on current builds,
/// `sessionstore.jsonlz4` / `sessionstore-backups/recovery.jsonlz4` before that): every tab
/// carries `zenWorkspace`, `pinned`, `zenEssential` and a `groupId` naming its folder. Space
/// names live beside the tabs (`spaces`) on current builds and in `places.sqlite`'s
/// `zen_workspaces` on older ones; older builds also kept pins in `zen_pins`.
enum ZenImport {

    /// Zen's Space identity is a uuid; the profile directory is irrelevant — the user picks
    /// one destination profile in the dialog — so every Space is filed under this key.
    static let directory = "Default"

    struct Workspace: Equatable, Sendable {
        let id: String
        let name: String
        var icon: String? = nil
        var theme: ImportedTheme? = nil
        var position = 0
    }

    struct Pin: Equatable, Sendable {
        let url: URL
        let title: String
        let workspace: String?
        let essential: Bool
        let position: Int
    }

    // MARK: mozLz4

    /// Firefox's `mozLz40\0` + little-endian size + one raw LZ4 block.
    static func decodeMozLz4(_ data: Data, limit: Int = 256 * 1024 * 1024) -> Data? {
        let magic = Data("mozLz40\0".utf8)
        guard data.count > 12, data.prefix(8) == magic else { return nil }
        let size = data.subdata(in: 8..<12).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard size > 0, size <= limit else { return nil }
        let body = data.subdata(in: 12..<data.count)
        var out = Data(count: size)
        let written = out.withUnsafeMutableBytes { dst in
            body.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, body.count,
                                          nil, COMPRESSION_LZ4_RAW)
            }
        }
        return written == size ? out : nil
    }

    // MARK: Parsing

    /// `{type:"gradient", gradientColors:[{c:[r,g,b], isPrimary}], opacity, texture}` from the
    /// session file, or the same colours JSON in `zen_workspaces.theme_colors` with opacity and
    /// texture in their own columns. The primary colour leads; Zen's opacity is how strongly
    /// the gradient covers the window (Vane's intensity) and its texture is grain.
    static func theme(_ any: Any?, opacity: Double? = nil, texture: Double? = nil) -> ImportedTheme? {
        var theme = any
        if let text = any as? String { theme = try? JSONSerialization.jsonObject(with: Data(text.utf8)) }
        let box = theme as? [String: Any]
        let list = box?["gradientColors"] as? [Any] ?? theme as? [Any] ?? []
        let dicts = list.compactMap { $0 as? [String: Any] }
        let ordered = dicts.filter { $0["isPrimary"] as? Bool == true } + dicts.filter { $0["isPrimary"] as? Bool != true }
        let colors = ordered.map { d -> ThemeColor? in
            guard let c = (d["c"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), c.count >= 3 else { return nil }
            return ThemeColor(sRGB: c[0] / 255, c[1] / 255, c[2] / 255)
        }
        func number(_ key: String) -> Double? { (box?[key] as? NSNumber)?.doubleValue }
        return ImportedTheme(colors: colors, tint: opacity ?? number("opacity"), grain: texture ?? number("texture"))
    }

    /// Emoji kept as is; Zen's built-in `…/selectable/<name>.svg` icons only when Vane has
    /// a symbol of the same name.
    static func icon(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let emoji = Spaces.emojiIcon(raw) { return emoji }
        let name = (raw as NSString).lastPathComponent.replacingOccurrences(of: ".svg", with: "")
        return Spaces.icons.contains(name) ? name : nil
    }

    static func workspaces(_ any: Any?) -> [Workspace] {
        (any as? [Any] ?? []).compactMap { $0 as? [String: Any] }.compactMap { w in
            guard let id = w["uuid"] as? String, let name = w["name"] as? String else { return nil }
            return Workspace(id: id, name: name, icon: icon(w["icon"] as? String),
                             theme: theme(w["theme"]), position: w["position"] as? Int ?? 0)
        }
    }

    private static func truthy(_ any: Any?) -> Bool {
        (any as? Bool) ?? ((any as? String) == "true")
    }

    private static func web(_ raw: Any?) -> URL? {
        guard let raw = raw as? String, let url = URL(page: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        return url
    }

    /// The tab lists and folder lists to read: `zen-sessions` keeps them at the top; the
    /// session store keeps them per window, and after a quit only in `_closedWindows`.
    private static func containers(_ top: [String: Any]) -> [[String: Any]] {
        if top["tabs"] is [Any] { return [top] }
        let open = (top["windows"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        if !open.isEmpty { return open }
        let closed = (top["_closedWindows"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        return closed.max(by: { ($0["closedAt"] as? Double ?? 0) < ($1["closedAt"] as? Double ?? 0) }).map { [$0] } ?? []
    }

    /// Pure, so `selfcheck --pure` proves the whole walk from literals.
    ///
    /// ponytail: split views and per-container Essentials are flattened into ordinary tabs
    /// and one Favourites row. Upgrade path: map `splitViewData` onto `ArcRow.split`.
    static func parse(session: Any?, workspaces extra: [Workspace] = [], pins: [Pin] = [],
                      name: String = "Zen") -> ArcSidebar {
        let top = session as? [String: Any] ?? [:]
        let boxes = containers(top)
        var spaces = workspaces(top["spaces"])
        for box in boxes { spaces += workspaces(box["spaces"]) }
        // Zen 1.18 moved Spaces and pins into the session and left the old tables behind, out of
        // date, so what they say counts only for a session older than that.
        let oldTables = spaces.isEmpty
        if oldTables { spaces = extra }
        var seenSpace = Set<String>()
        spaces = spaces.filter { seenSpace.insert($0.id).inserted }.sorted { $0.position < $1.position }

        // Folders by id: name, parent, and whether Zen drew them as a split view.
        var folders: [String: (name: String, parent: String?, split: Bool)] = [:]
        for box in boxes {
            for key in ["groups", "folders"] {
                for f in (box[key] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
                    guard let id = f["id"] as? String else { continue }
                    folders[id] = ((f["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? folders[id]?.name ?? "Folder",
                                   f["parentId"] as? String ?? folders[id]?.parent,
                                   // Its name in `folders`, then the one in `groups`.
                                   truthy(f["splitViewGroup"]) || truthy(f["splitView"]) || folders[id]?.split == true)
                }
            }
        }

        enum Node { case tab(URL, String, String?), folder(String) }
        struct Section { var top: [Node] = []; var kids: [String: [Node]] = [:]; var listed = Set<String>() }
        var pinned: [String: Section] = [:], today: [String: Section] = [:]
        var favourites: [URL] = []
        var seenTab = Set<String>()
        let fallback = spaces.first?.id ?? "zen"

        func chain(_ group: String?) -> [String] {
            var out: [String] = []
            var id = group
            while let current = id, folders[current] != nil, !out.contains(current), out.count < 32 {
                if folders[current]?.split != true { out.insert(current, at: 0) }
                id = folders[current]?.parent
            }
            return out
        }
        func add(_ node: Node, folders path: [String], to section: inout Section) {
            var parent: String?
            for id in path {
                if section.listed.insert(id).inserted {
                    if let parent { section.kids[parent, default: []].append(.folder(id)) } else { section.top.append(.folder(id)) }
                }
                parent = id
            }
            if let parent { section.kids[parent, default: []].append(node) } else { section.top.append(node) }
        }

        for box in boxes {
            for tab in (box["tabs"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
                guard !truthy(tab["zenIsGlance"]), !truthy(tab["zenIsEmpty"]) else { continue }
                let entries = (tab["entries"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                let index = min(max(tab["index"] as? Int ?? entries.count, 1), max(entries.count, 1)) - 1
                let entry = entries.indices.contains(index) ? entries[index] : [:]
                let isPinned = truthy(tab["pinned"])
                // A pinned tab's home page is what it resets to; that is what Vane pins.
                var home: [String: Any]? = (tab["_zenPinnedInitialState"] as? [String: Any])?["entry"] as? [String: Any]
                    ?? tab["zenPinnedEntry"] as? [String: Any]
                if let text = tab["zenPinnedEntry"] as? String {
                    home = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                }
                guard let url = (isPinned ? web(home?["url"]) : nil) ?? web(entry["url"]) else { continue }
                let title = (isPinned ? home?["title"] as? String : nil) ?? entry["title"] as? String ?? ""
                let renamed = (tab["zenStaticLabel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let syncID: String? = tab["zenSyncId"] as? String ?? tab["zenPinnedId"] as? String
                let dedupe = syncID ?? "\(tab["zenWorkspace"] as? String ?? "")|\(isPinned)|\(tab["groupId"] as? String ?? "")|\(url.absoluteString)"
                guard seenTab.insert(dedupe).inserted else { continue }

                if truthy(tab["zenEssential"]) {
                    if !favourites.contains(url) { favourites.append(url) }
                    continue
                }
                let space = (tab["zenWorkspace"] as? String).flatMap { id in spaces.contains { $0.id == id } ? id : nil } ?? fallback
                let path = chain(tab["groupId"] as? String)
                if isPinned { add(.tab(url, title, renamed), folders: path, to: &pinned[space, default: Section()]) }
                else { add(.tab(url, title, renamed), folders: path, to: &today[space, default: Section()]) }
            }
        }

        // Older Zen: pins in `zen_pins`, used only when the session had none.
        if oldTables && pinned.isEmpty && favourites.isEmpty {
            for pin in pins.sorted(by: { $0.position < $1.position }) {
                if pin.essential { if !favourites.contains(pin.url) { favourites.append(pin.url) }; continue }
                let space = pin.workspace.flatMap { id in spaces.contains { $0.id == id } ? id : nil } ?? fallback
                add(.tab(pin.url, pin.title, nil), folders: [], to: &pinned[space, default: Section()])
            }
        }

        func rows(_ nodes: [Node], in section: Section, depth: Int = 0) -> [ArcRow] {
            nodes.flatMap { node -> [ArcRow] in
                switch node {
                case .tab(let url, let title, let renamed): return [.tab(url: url, title: title, customName: renamed)]
                case .folder(let id):
                    let kids = depth < 32 ? rows(section.kids[id] ?? [], in: section, depth: depth + 1) : []
                    return kids.isEmpty ? [] : [.folder(name: folders[id]?.name ?? "Folder", rows: kids)]
                }
            }
        }

        var out = ArcSidebar()
        if spaces.isEmpty, !pinned.isEmpty || !today.isEmpty { spaces = [Workspace(id: fallback, name: name)] }
        for w in spaces {
            let p = pinned[w.id].map { rows($0.top, in: $0) } ?? []
            let t = today[w.id].map { rows($0.top, in: $0) } ?? []
            out.spaces.append(ArcSpace(id: w.id, title: w.name, profileDirectory: directory,
                                       theme: w.theme, pinned: p, today: t, icon: w.icon))
        }
        if !favourites.isEmpty { out.favourites[directory] = favourites }
        return out
    }

    // MARK: Reading a profile

    /// nil when the profile has no Zen layout at all (a plain Firefox profile).
    /// Any Firefox-family profile: Zen adds Spaces; Firefox, Floorp, LibreWolf and Waterfox
    /// come across as one Space called `name` with their pinned tabs, open tabs and tab groups.
    static func read(_ profile: URL, name: String = "Zen") throws -> ArcSidebar? {
        let fm = FileManager.default
        let candidates = ["zen-sessions.jsonlz4", "sessionstore.jsonlz4", "sessionstore-backups/recovery.jsonlz4"]
            .map { profile.appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.path) }
            .sorted {
                let a = (try? fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date) ?? .distantPast
                let b = (try? fm.attributesOfItem(atPath: $1.path)[.modificationDate] as? Date) ?? .distantPast
                return a > b
            }
        var session: Any?
        for file in candidates {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count < 256 * 1024 * 1024,
                  let json = decodeMozLz4(data), let top = try? JSONSerialization.jsonObject(with: json) else { continue }
            session = top
            break
        }

        var workspaces: [Workspace] = []
        var pins: [Pin] = []
        let places = profile.appendingPathComponent("places.sqlite")
        // Only Zen keeps Spaces there. Best effort: a busy database or an older Zen schema
        // must not throw away a session that already read cleanly.
        let isZen = ["zen-sessions.jsonlz4", "zen-themes.json", "zen-keyboard-shortcuts.json"]
            .contains { fm.fileExists(atPath: profile.appendingPathComponent($0).path) }
        if isZen, fm.fileExists(atPath: places.path) {
            try? BrowserImport.snapshot(places, copying: true) { db in
                if (try? tableExists("zen_workspaces", db)) == true {
                    try? BrowserImport.query(db: db, file: places, sql:
                        "SELECT uuid, name, icon, position, theme_colors, theme_opacity, theme_texture FROM zen_workspaces ORDER BY position") { st in
                        workspaces.append(Workspace(id: text(st, 0), name: text(st, 1), icon: icon(text(st, 2)),
                                                    theme: theme(text(st, 4), opacity: real(st, 5), texture: real(st, 6)),
                                                    position: Int(sqlite3_column_int64(st, 3))))
                    }
                }
                if (try? tableExists("zen_pins", db)) == true {
                    try? BrowserImport.query(db: db, file: places, sql:
                        "SELECT url, title, workspace_uuid, is_essential, position FROM zen_pins WHERE is_group = 0") { st in
                        guard let url = web(text(st, 0)) else { return }
                        let ws = text(st, 2)
                        pins.append(Pin(url: url, title: text(st, 1), workspace: ws.isEmpty ? nil : ws,
                                        essential: sqlite3_column_int(st, 3) != 0,
                                        position: Int(sqlite3_column_int64(st, 4))))
                    }
                }
            }
        }
        guard session != nil || !workspaces.isEmpty || !pins.isEmpty else { return nil }
        return parse(session: session, workspaces: workspaces, pins: pins, name: name)
    }

    private static func tableExists(_ name: String, _ db: OpaquePointer) throws -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", -1, &st, nil) == SQLITE_OK
        else { throw BrowserImport.Failure("Zen's places.sqlite could not be read.") }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        return sqlite3_step(st) == SQLITE_ROW
    }

    private static func text(_ st: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
    }

    private static func real(_ st: OpaquePointer, _ col: Int32) -> Double? {
        sqlite3_column_type(st, col) == SQLITE_NULL ? nil : sqlite3_column_double(st, col)
    }

    // MARK: Offline checks

    static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        // mozLz4 round trip: a literal-only LZ4 block ("hello" as one literal run).
        let block = Data([0x50] + Array("hello".utf8))
        var file = Data("mozLz40\0".utf8)
        file.append(contentsOf: [5, 0, 0, 0])
        file.append(block)
        assert("zen: mozLz4 header + raw LZ4 block decodes", decodeMozLz4(file) == Data("hello".utf8))
        assert("zen: a file without the mozLz4 magic is refused", decodeMozLz4(Data("hello".utf8)) == nil)

        func tab(_ url: String, ws: String? = nil, pinned: Bool = false, essential: Bool = false,
                 group: String? = nil, id: String? = nil, empty: Bool = false) -> [String: Any] {
            var t: [String: Any] = ["entries": [["url": url, "title": "T " + url]], "index": 1,
                                    "pinned": pinned, "zenEssential": essential ? "true" : NSNull(),
                                    "zenIsEmpty": empty]
            if let ws { t["zenWorkspace"] = ws }
            if let group { t["groupId"] = group }
            if let id { t["zenPinnedId"] = id }
            return t
        }
        let window: [String: Any] = [
            "spaces": [["uuid": "b", "name": "Work", "icon": "💼", "position": 2,
                        "theme": ["gradientColors": [["c": [0, 0, 255], "isPrimary": false],
                                                     ["c": [255, 0, 0], "isPrimary": true]],
                                  "opacity": 0.42, "texture": 0.5]],
                       ["uuid": "a", "name": "Home", "position": 1]],
            "folders": [["id": "f1", "name": "Docs"], ["id": "f2", "name": "Inner", "parentId": "f1"],
                        ["id": "s1", "name": "", "splitViewGroup": true]],
            "tabs": [tab("https://yt.com/", pinned: true, essential: true, id: "e1"),
                     tab("https://gh.com/", ws: "b", pinned: true, id: "p1"),
                     tab("https://docs.com/", ws: "b", pinned: true, group: "f2", id: "p2"),
                     tab("https://split.com/", ws: "b", pinned: true, group: "s1", id: "p3"),
                     tab("https://news.com/", ws: "a"),
                     tab("about:blank", ws: "a", empty: true),
                     tab("https://zen.com/", ws: "missing")],
        ]
        let parsed = parse(session: ["windows": [window, window]])
        assert("zen: Spaces in position order", parsed.spaces.map(\.title) == ["Home", "Work"])
        assert("zen: emoji icon and primary gradient colour",
               parsed.spaces.last?.icon == "💼" && parsed.spaces.last?.themeHex == "#FF0000")
        assert("zen: the whole gradient, primary first, with opacity as intensity and texture as grain",
               parsed.spaces.last?.theme?.colors.map(\.hex) == ["#FF0000", "#0000FF"]
                   && parsed.spaces.last?.theme?.tint == 0.42 && parsed.spaces.last?.theme?.grain == 0.5)
        assert("zen: older builds' theme_colors column with its own opacity",
               theme(#"[{"c":[32,7,80],"isPrimary":true},{"c":[7,40,80]}]"#, opacity: 0.42, texture: nil)?.colors.count == 2)
        assert("zen: Essentials become favourites, once across windows",
               parsed.favourites[directory] == [URL(string: "https://yt.com/")!])
        let work = parsed.spaces.last?.pinned ?? []
        assert("zen: pinned tabs keep nested folders; split groups flatten",
               work == [.tab(url: URL(string: "https://gh.com/")!, title: "T https://gh.com/"),
                        .folder(name: "Docs", rows: [.folder(name: "Inner", rows: [
                            .tab(url: URL(string: "https://docs.com/")!, title: "T https://docs.com/")])]),
                        .tab(url: URL(string: "https://split.com/")!, title: "T https://split.com/")])
        assert("zen: open tabs become Today; empty tabs and unknown Spaces fall back",
               parsed.spaces.first?.today.count == 2)

        // Zen 1.19 and later: `zen-sessions.jsonlz4` with the pin's home, the user's name for the
        // tab and an id that outlives a second window.
        var renamedPin = tab("https://gh.com/pulls", ws: "b", pinned: true)
        renamedPin["zenSyncId"] = "s-1"
        renamedPin["zenStaticLabel"] = "Work code"
        renamedPin["_zenPinnedInitialState"] = ["entry": ["url": "https://gh.com/", "title": "GitHub"], "image": NSNull()] as [String: Any]
        var left = tab("https://left.com/", ws: "b", group: "g1"), right = tab("https://right.com/", ws: "b", group: "g1")
        left["zenSyncId"] = "s-2"; right["zenSyncId"] = "s-3"
        let current = parse(session: ["spaces": [["uuid": "b", "name": "Work"]], "tabs": [renamedPin, left, right],
                                      "folders": [] as [Any], "groups": [["id": "g1", "name": "", "splitView": true]]] as [String: Any])
        assert("zen: a pin keeps its home page and the name it was given",
               current.spaces.first?.pinned == [.tab(url: URL(string: "https://gh.com/")!, title: "GitHub", customName: "Work code")])
        assert("zen: a split view does not become a folder",
               current.spaces.first?.today == [.tab(url: URL(string: "https://left.com/")!, title: "T https://left.com/"),
                                               .tab(url: URL(string: "https://right.com/")!, title: "T https://right.com/")])

        let closed = parse(session: ["windows": [], "_closedWindows": [["closedAt": 1.0, "tabs": [tab("https://old.com/", ws: "x")]],
                                                                        ["closedAt": 2.0, "tabs": [tab("https://new.com/", ws: "x")]]]],
                           workspaces: [Workspace(id: "x", name: "Sky")])
        assert("zen: after a quit the last closed window is read, names from zen_workspaces",
               closed.spaces.map(\.title) == ["Sky"]
                   && closed.spaces.first?.today == [.tab(url: URL(string: "https://new.com/")!, title: "T https://new.com/")])

        let legacy = parse(session: nil, workspaces: [Workspace(id: "x", name: "Sky")],
                           pins: [Pin(url: URL(string: "https://e.com/")!, title: "E", workspace: nil, essential: true, position: 0),
                                  Pin(url: URL(string: "https://p.com/")!, title: "P", workspace: "x", essential: false, position: 1)])
        assert("zen: older zen_pins rows fill Essentials and pins",
               legacy.favourites[directory]?.count == 1 && legacy.spaces.first?.pinned.count == 1)
        let moved = parse(session: ["spaces": [["uuid": "a", "name": "Home"]], "tabs": [tab("https://n.com/", ws: "a")]] as [String: Any],
                          workspaces: [Workspace(id: "a", name: "Old name"), Workspace(id: "gone", name: "Deleted")],
                          pins: [Pin(url: URL(string: "https://p.com/")!, title: "P", workspace: "gone", essential: false, position: 0)])
        assert("zen: Spaces and pins removed since Zen 1.18 stay removed",
               moved.spaces.map(\.title) == ["Home"] && moved.spaces.first?.pinned.isEmpty == true)
        var hostile = tab("https://h.com/", ws: "x")
        hostile["index"] = Int.min
        assert("zen: a hostile tab index does not trap",
               parse(session: ["tabs": [hostile]]).spaces.first?.today.count == 1)
        return out
    }
}
