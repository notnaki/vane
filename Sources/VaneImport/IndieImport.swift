import Foundation
import SQLite3
import vane
import VaneCore

/// Spaces, pinned tabs, folders, open tabs and favourites from the small Arc-replacement Mac
/// browsers, each read from its own file format into the same `ArcSidebar` the Arc and Zen
/// imports write, plus history and bookmarks where the browser keeps them outside a Chromium
/// `History`/`Bookmarks` file.
///
/// Every format below was read off the browser's own source (Nov 2026). Parsing is pure —
/// `Any` from `JSONSerialization` in, `ArcSidebar` out — so `check()` proves each one from
/// literals shaped exactly like what the browser writes. Only http(s) pages survive.
enum IndieImport {
    struct Library: Sendable {
        var sidebar: ArcSidebar?
        var history: [(url: URL, title: String, at: Date)] = []
        var bookmarks: [BookmarkImportItem] = []
    }

    struct Browser: Sendable {
        let name: String
        let folder: String
        let marker: String
        let read: @Sendable (URL) throws -> Library
    }

    static let browsers: [Browser] = [
        // Search, and Quo built from the same source. Search was "Office Browser" until
        // September 2026 and moves that folder on its first launch under the new name.
        // `spaces.json` only exists once Spaces are turned on; `session.json` always does.
        Browser(name: "Search", folder: "Search", marker: "session.json", read: { try readSearch($0) }),
        Browser(name: "Office Browser", folder: "Office Browser", marker: "session.json", read: { try readSearch($0) }),
        Browser(name: "Quo", folder: "Quo", marker: "session.json", read: { try readSearch($0) }),
        Browser(name: "Zigzag", folder: "Zigzag", marker: "Library.json", read: { try readZigzag($0) }),
        Browser(name: "Magnetite", folder: "Magnetite", marker: "state.json", read: { try readMagnetite($0) }),
        Browser(name: "Compass", folder: "Compass", marker: "Compass Spaces.json", read: { try readCompass($0) }),
        Browser(name: "Bay", folder: "in.krishkalaria.bay", marker: "session.json",
                read: { Library(sidebar: bay(try json($0.appendingPathComponent("session.json")))) }),
        Browser(name: "Airc", folder: "Airc", marker: "spaces.sqlite", read: { try readAirc($0) }),
        Browser(name: "Crest", folder: "Crest", marker: "ControlPlane/session.sqlite", read: { try readCrest($0) }),
        Browser(name: "Cra", folder: "Cra", marker: "sidebar.json",
                read: { Library(sidebar: cra(try json($0.appendingPathComponent("sidebar.json")))) }),
        Browser(name: "Circa", folder: "Orbit", marker: "session.json",
                read: { Library(sidebar: circa(try json($0.appendingPathComponent("session.json")))) }),
        Browser(name: "Yalqen", folder: "yalqen-electron-prototype", marker: "workspaces.json", read: { try readYalqen($0) }),
        // ilo was renamed woven; woven copies the ilo folder once and leaves it, so both are read.
        Browser(name: "woven", folder: "woven", marker: "Spaces.json",
                read: { Library(sidebar: ilo(try json($0.appendingPathComponent("Spaces.json")))) }),
        Browser(name: "ilo", folder: "ilo", marker: "Spaces.json",
                read: { Library(sidebar: ilo(try json($0.appendingPathComponent("Spaces.json")))) }),
    ]

    // MARK: Shared pieces

    private typealias Dict = [String: Any]
    typealias Visit = (url: URL, title: String, at: Date)
    static let cap = 64 * 1024 * 1024
    /// Seconds from 1970 to 2001, where Swift's default `Date` coding counts from.
    private static let since2001 = 978_307_200.0

    private static func dicts(_ any: Any?) -> [Dict] { (any as? [Any] ?? []).compactMap { $0 as? Dict } }
    private static func text(_ any: Any?) -> String? { (any as? String).flatMap { $0.isEmpty ? nil : $0 } }
    private static func flag(_ any: Any?) -> Bool { any as? Bool ?? false }
    private static func number(_ any: Any?) -> Double? {
        (any as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite ? $0 : nil }
    }
    /// A bare id, or one wrapped the way Swift codes a typed id (`{"rawValue": …}`).
    private static func ident(_ any: Any?) -> String? {
        (text(any) ?? text((any as? Dict)?["rawValue"]))?.uppercased()
    }
    private static func web(_ raw: Any?) -> URL? {
        guard let raw = raw as? String, let url = URL(page: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        return url
    }
    private static func date(_ seconds: Double?, plus epoch: Double = 0) -> Date? {
        guard let seconds, seconds.isFinite else { return nil }
        let unix = seconds + epoch
        return unix > 0 && unix < 253_402_300_800 ? Date(timeIntervalSince1970: unix) : nil
    }
    private static func tab(_ url: URL?, _ title: Any?, custom: Any? = nil) -> ArcRow? {
        url.map { .tab(url: $0, title: text(title) ?? "", customName: text(custom)) }
    }
    private static func urls(_ rows: [ArcRow]) -> [URL] {
        rows.flatMap { row -> [URL] in
            switch row {
            case .tab(let url, _, _): [url]
            case .split(let panes, _, _, _): panes.map(\.url)
            case .folder(_, let rows, _): urls(rows)
            }
        }
    }
    private static func space(_ id: String, _ title: String, theme: ImportedTheme? = nil, icon: String? = nil,
                              pinned: [ArcRow], today: [ArcRow]) -> ArcSpace {
        ArcSpace(id: id, title: title, profileDirectory: ZenImport.directory, theme: theme,
                 pinned: pinned, today: today, icon: ZenImport.icon(icon))
    }
    private static func sidebar(_ spaces: [ArcSpace], _ favourites: [URL]) -> ArcSidebar {
        var out = ArcSidebar()
        out.spaces = spaces
        var seen = Set<URL>()
        let favourites = favourites.filter { seen.insert($0).inserted }
        if !favourites.isEmpty { out.favourites[ZenImport.directory] = favourites }
        return out
    }
    /// Stable order by a number each entry carries.
    private static func ordered(_ list: [Dict], by key: String) -> [Dict] {
        list.enumerated().sorted { (number($0.1[key]) ?? 0, $0.0) < (number($1.1[key]) ?? 0, $1.0) }.map(\.1)
    }
    /// Newest visit per address.
    private static func newest(_ visits: [Visit]) -> [Visit] {
        var best: [URL: Visit] = [:]
        for v in visits where best[v.url].map({ $0.at < v.at }) ?? true { best[v.url] = v }
        return best.values.sorted { $0.at > $1.at }
    }

    /// Rows from entries that name their folder, the way most of these browsers store a
    /// sidebar: a folder (and the folders above it) takes its place where its first row, or
    /// `place`, puts it. Folders left empty are dropped.
    struct Tree {
        private enum Node { case row(ArcRow), folder(String) }
        private var names: [String: String] = [:], parents: [String: String] = [:], order: [String] = []
        private var top: [Node] = [], kids: [String: [Node]] = [:], placed = Set<String>()

        init(_ folders: [(id: String, name: String, parent: String?)] = []) {
            for f in folders { define(f.id, f.name, f.parent) }
        }
        mutating func define(_ id: String, _ name: String, _ parent: String?) {
            guard names[id] == nil else { return }
            names[id] = name
            parents[id] = parent
            order.append(id)
        }
        /// Every defined folder, in definition order: for browsers that draw folders first.
        mutating func placeAll() { for id in order { place(id) } }
        @discardableResult mutating func place(_ id: String?) -> String? {
            guard let id, names[id] != nil else { return nil }
            guard !placed.contains(id) else { return id }
            var chain: [String] = []
            var current: String? = id
            while let c = current, names[c] != nil, !chain.contains(c), chain.count < 32 {
                chain.insert(c, at: 0)
                current = parents[c]
            }
            var parent: String?
            for c in chain {
                if placed.insert(c).inserted {
                    if let parent { kids[parent, default: []].append(.folder(c)) } else { top.append(.folder(c)) }
                }
                parent = c
            }
            return id
        }
        mutating func add(_ row: ArcRow?, in folder: String?) {
            guard let row else { return }
            if let f = place(folder) { kids[f, default: []].append(.row(row)) } else { top.append(.row(row)) }
        }
        func rows() -> [ArcRow] { build(top, depth: 0) }
        private func build(_ nodes: [Node], depth: Int) -> [ArcRow] {
            nodes.flatMap { node -> [ArcRow] in
                switch node {
                case .row(let row): return [row]
                case .folder(let id):
                    let inner = depth < 32 ? build(kids[id] ?? [], depth: depth + 1) : []
                    return inner.isEmpty ? [] : [.folder(name: names[id] ?? "Folder", rows: inner)]
                }
            }
        }
    }

    // MARK: Files

    private static func load(_ file: URL) throws -> Data {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { throw BrowserImport.Failure("\(file.lastPathComponent) is not there.") }
        guard fm.isReadableFile(atPath: file.path) else {
            throw BrowserImport.Failure("macOS is blocking access to \(file.lastPathComponent).", kind: .accessDenied)
        }
        let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= cap else { throw BrowserImport.Failure("\(file.lastPathComponent) is too large to import.") }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count <= cap else { throw BrowserImport.Failure("\(file.lastPathComponent) is too large to import.") }
        return data
    }
    private static func json(_ file: URL) throws -> Any { try JSONSerialization.jsonObject(with: load(file)) }
    private static func parse(_ data: Data) -> Any? {
        data.count <= cap ? try? JSONSerialization.jsonObject(with: data) : nil
    }
    private static func column(_ st: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }
    private static func blob(_ st: OpaquePointer, _ i: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(st, i) else { return Data() }
        let count = Int(sqlite3_column_bytes(st, i))
        return count > 0 && count <= cap ? Data(bytes: bytes, count: count) : Data()
    }
    /// `SELECT url, title, <unix seconds>` from a browser's own history table.
    private static func sqliteHistory(_ file: URL, _ sql: String) -> [Visit] {
        var out: [Visit] = []
        try? BrowserImport.query(file, sql) { st in
            if let url = web(column(st, 0)), let at = date(sqlite3_column_double(st, 2)) {
                out.append((url, column(st, 1), at))
            }
        }
        return out
    }
    private static func files(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
    /// A bookmark tree: `folder` gives a node's children when it is a folder.
    private static func walk(_ nodes: [Dict], path: [String] = [], depth: Int = 0,
                             folder: (Dict) -> [Dict]?, url: (Dict) -> URL?) -> [BookmarkImportItem] {
        nodes.flatMap { n -> [BookmarkImportItem] in
            if let kids = folder(n) {
                guard depth < 32 else { return [] }
                return walk(kids, path: path + [text(n["title"]) ?? "Folder"], depth: depth + 1, folder: folder, url: url)
            }
            guard let u = url(n) else { return [] }
            return [BookmarkImportItem(url: u, title: text(n["title"]) ?? "",
                                       folder: path.isEmpty ? nil : path.joined(separator: " / "))]
        }
    }

    // MARK: Search and Quo
    //
    // spaces.json `[Space{id,name,colour,icon}]`; pins.json `{spaceUUID|"shared"|"shared:<profile>":
    // [PinDef{home,title,name,listed,folder}]}` — `listed` pins are rows, the rest squares;
    // pin-folders.json `{spaceUUID: [PinFolder{id,name,parent,feed}]}`, drawn before the pins;
    // session.json (first space) / session-<UUID>.json `{tabs:[Entry{url,title,pin,name,groupID}],
    // groups:[{id,name}]}`; history*.json `[{url,title,count,last}]` (`last` from 2001);
    // bookmarks*.json `[Bookmark{title,url?,children?}]`.

    static let searchFirst = "00000000-0000-0000-0000-000000000001"
    private static let searchColours: [(Double, Double, Double)] = [
        (0.45, 0.47, 0.52), (0.26, 0.52, 0.96), (0.20, 0.66, 0.45), (0.96, 0.62, 0.20), (0.90, 0.33, 0.40), (0.62, 0.40, 0.90),
    ]

    static func search(spaces: Any?, pins: Any?, folders: Any?, sessions: [String: Any]) -> ArcSidebar {
        var list: [(id: String, name: String, theme: ImportedTheme?, icon: String?)] = []
        for s in dicts(spaces) {
            guard let id = ident(s["id"]), !list.contains(where: { $0.id == id }) else { continue }
            let c = s["colour"] as? Int ?? 0
            let theme = c > 0 && c < searchColours.count
                ? ImportedTheme(colors: [ThemeColor(sRGB: searchColours[c].0, searchColours[c].1, searchColours[c].2)]) : nil
            list.append((id, text(s["name"]) ?? "Space", theme, text(s["icon"])))
        }
        let synthesized = !list.contains { $0.id == searchFirst }
        if synthesized { list.insert((searchFirst, "Personal", nil, nil), at: 0) }

        func keyed(_ any: Any?) -> Dict {
            Dictionary((any as? Dict ?? [:]).map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        let pinMap = (pins as? Dict).map(keyed)
        let folderMap = keyed(folders)
        var favourites: [URL] = []
        for key in (pins as? Dict ?? [:]).keys.sorted() where key == "shared" || key.hasPrefix("shared:") {
            favourites += dicts((pins as? Dict)?[key]).compactMap { web($0["home"]) }
        }

        var out: [ArcSpace] = []
        for s in list {
            var pinned = Tree(dicts(folderMap[s.id]).compactMap { f in
                guard let id = ident(f["id"]), f["feed"] == nil else { return nil }
                return (id, text(f["name"]) ?? "Folder", ident(f["parent"]))
            })
            pinned.placeAll()
            let session = sessions[s.id] as? Dict ?? [:]
            var today = Tree(dicts(session["groups"]).compactMap { g in
                ident(g["id"]).map { ($0, text(g["name"]) ?? "Group", nil) }
            })
            let entries = dicts(session["tabs"])
            // Before pins.json (Search 1.0.3) the pins were the session's own entries.
            let defs = pinMap.map { dicts($0[s.id]) } ?? entries.filter { $0["pin"] is String }
            for d in defs {
                guard let url = web(d["home"]) ?? web(d["url"]) else { continue }
                if flag(d["listed"]) { pinned.add(tab(url, d["title"], custom: d["name"]), in: ident(d["folder"])) }
                else { favourites.append(url) }
            }
            for e in entries where !(e["pin"] is String) {
                today.add(tab(web(e["url"]), e["title"], custom: e["name"]), in: ident(e["groupID"]))
            }
            let p = pinned.rows(), t = today.rows()
            if synthesized, list.count > 1, s.id == searchFirst, p.isEmpty, t.isEmpty { continue }
            out.append(space(s.id, s.name, theme: s.theme, icon: s.icon, pinned: p, today: t))
        }
        return sidebar(out, favourites)
    }

    static func searchHistory(_ any: Any?) -> [Visit] {
        dicts(any).compactMap { v in
            guard let url = web(v["url"]), let at = date(number(v["last"]), plus: since2001) else { return nil }
            return (url, text(v["title"]) ?? "", at)
        }
    }

    static func searchBookmarks(_ any: Any?) -> [BookmarkImportItem] {
        walk(dicts(any), folder: { $0["url"] is String ? nil : dicts($0["children"]) }, url: { web($0["url"]) })
    }

    private static func readSearch(_ folder: URL) throws -> Library {
        var sessions: [String: Any] = [searchFirst: try json(folder.appendingPathComponent("session.json"))]
        var history: [Visit] = [], bookmarks: [BookmarkImportItem] = []
        for name in files(in: folder) where name.hasSuffix(".json") {
            let file = folder.appendingPathComponent(name)
            if name.hasPrefix("session-"), let id = UUID(uuidString: String(name.dropFirst(8).dropLast(5))) {
                sessions[id.uuidString] = try? json(file)
            } else if name == "history.json" || name.hasPrefix("history-") {
                history += searchHistory(try? json(file))
            } else if name == "bookmarks.json" || name.hasPrefix("bookmarks-") {
                bookmarks += searchBookmarks(try? json(file))
            }
        }
        let bar = search(spaces: try? json(folder.appendingPathComponent("spaces.json")),
                         pins: try? json(folder.appendingPathComponent("pins.json")),
                         folders: try? json(folder.appendingPathComponent("pin-folders.json")), sessions: sessions)
        return Library(sidebar: bar, history: newest(history), bookmarks: bookmarks)
    }

    // MARK: Zigzag
    //
    // Library.json `{spaces:[SpaceInfo{id,name,icon,bookmarks:[{id,url,title}] (its pinned
    // pages), folders:[{id,name,bookmarkIDs,parentID}]}], favorites:[{url,title}]}`;
    // Session.json `{windows:[{spaces:[{spaceID,tabs:[{id,url,title,customTitle,groupID}]}],
    // tabGroups:[{id,name}]}]}`; History.sqlite `visits(url,title,last_visit)`, Unix seconds.

    /// `SpaceColor` raw values, as the sidebar dot draws them (`paletteSwatch`; the older
    /// two-tone names take their light swatch). Zigzag keeps a look, not RGB, so these were
    /// worked out from its `paint`/OKLab code (Dec 2026). Beta names map as Zigzag renames them;
    /// an unknown name is Zigzag's graphite.
    static let zigzagColours: [String: String] = [
        "slate": "#8EA3B8", "stone": "#ADA188", "smoke": "#485362", "azure": "#1CA4E8", "navy": "#254FA0",
        "seafoam": "#12B8A5", "pine": "#12B080", "fern": "#3EB634", "citron": "#B79F18", "coral": "#FA671F",
        "red": "#FB574E", "iris": "#9C86FA", "pink": "#F060A1", "mist": "#75A4F4", "dew": "#5EBB7B",
        "shell": "#E58959", "orchid": "#C48ADA", "snow": "#FFFFFF", "graphite": "#8E8E93", "ink": "#1C1C1E",
        "sky": "#73A0DF", "sage": "#7AAF70", "sand": "#C69350", "rose": "#D7828E", "lavender": "#AA8FD6",
        "mint": "#53B391", "peach": "#D6876D",
        "lagoon": "#8EA3B8", "sunset": "#FA671F", "dusk": "#254FA0", "citrus": "#B79F18", "midnight": "#254FA0",
        "petrol": "#12B080", "forest": "#12B080", "merlot": "#FB574E", "watermelon": "#FA671F",
        "fuchsia": "#F060A1", "volt": "#3EB634", "lilac": "#9C86FA", "dune": "#ADA188",
    ]

    static func zigzag(library: Any?, session: Any?) -> ArcSidebar {
        let top = library as? Dict ?? [:]
        var groups: [(id: String, name: String, parent: String?)] = []
        var open: [String: [Dict]] = [:]
        var seenTabs = Set<String>()
        for w in dicts((session as? Dict)?["windows"]) {
            groups += dicts(w["tabGroups"]).compactMap { g in ident(g["id"]).map { ($0, text(g["name"]) ?? "Group", nil) } }
            for list in dicts(w["spaces"]) {
                guard let sid = ident(list["spaceID"]) else { continue }
                for t in dicts(list["tabs"]) where ident(t["id"]).map({ seenTabs.insert($0).inserted }) ?? true {
                    open[sid, default: []].append(t)
                }
            }
        }
        var spaces: [ArcSpace] = []
        for s in dicts(top["spaces"]) {
            guard let id = ident(s["id"]) else { continue }
            let folders = dicts(s["folders"])
            var pinned = Tree(folders.compactMap { f in
                ident(f["id"]).map { ($0, text(f["name"]) ?? "Folder", ident(f["parentID"])) }
            })
            var folderOf: [String: String] = [:]
            for f in folders {
                guard let fid = ident(f["id"]) else { continue }
                for b in f["bookmarkIDs"] as? [Any] ?? [] { if let b = ident(b), folderOf[b] == nil { folderOf[b] = fid } }
            }
            for b in dicts(s["bookmarks"]) {
                pinned.add(tab(web(b["url"]), b["title"]), in: ident(b["id"]).flatMap { folderOf[$0] })
            }
            var today = Tree(groups)
            for t in open[id] ?? [] { today.add(tab(web(t["url"]), t["title"], custom: t["customTitle"]), in: ident(t["groupID"])) }
            let colour = text(s["color"]).map { zigzagColours[$0] ?? "#8E8E93" }
            spaces.append(space(id, text(s["name"]) ?? "Space", theme: ImportedTheme(hex: [colour]), icon: text(s["icon"]),
                                pinned: pinned.rows(), today: today.rows()))
        }
        return sidebar(spaces, dicts(top["favorites"]).compactMap { web($0["url"]) })
    }

    private static func readZigzag(_ folder: URL) throws -> Library {
        let library = try json(folder.appendingPathComponent("Library.json"))
        return Library(sidebar: zigzag(library: library, session: try? json(folder.appendingPathComponent("Session.json"))),
                       history: sqliteHistory(folder.appendingPathComponent("History.sqlite"),
                                              "SELECT url, title, last_visit FROM visits ORDER BY last_visit DESC"))
    }

    // MARK: Magnetite
    //
    // state.json `{sidebar: SidebarSnapshot{favorites:[{profile_id,items:[TabItem]}],
    // spaces:[{id,title,icon,accent:{red,green,blue},pinned:[node],today:[TabItem],bookmarks:[node]}]}}`,
    // node = `{kind:"tab", url,title,custom_title,home_url}` or `{kind:"folder",title,children}`.
    // Newer versions write `favorite_list` (one list, in sidebar order) beside the per-profile
    // `favorites`, and may drop `favorites`: then the list alone says which there are.
    // History is Magnetite's own `history.json` `[{url,title,visited_at}]`; `cef` holds the
    // Chromium profile (bookmarks; its history is mostly empty).

    static func magnetite(_ any: Any?) -> (sidebar: ArcSidebar, bookmarks: [BookmarkImportItem]) {
        let bar = (any as? Dict)?["sidebar"] as? Dict ?? [:]
        func item(_ t: Dict, pinned: Bool) -> ArcRow? {
            let title = text(t["title"])
            return tab((pinned ? web(t["home_url"]) : nil) ?? web(t["url"]), title, custom: flag(t["custom_title"]) ? title : nil)
        }
        func rows(_ any: Any?, depth: Int) -> [ArcRow] {
            dicts(any).flatMap { n -> [ArcRow] in
                switch n["kind"] as? String {
                case "tab": return item(n, pinned: true).map { [$0] } ?? []
                case "folder":
                    let kids = depth < 32 ? rows(n["children"], depth: depth + 1) : []
                    return kids.isEmpty ? [] : [.folder(name: text(n["title"]) ?? "Folder", rows: kids)]
                default: return []
                }
            }
        }
        var spaces: [ArcSpace] = [], bookmarks: [BookmarkImportItem] = []
        for (i, s) in dicts(bar["spaces"]).enumerated() {
            let title = text(s["title"]) ?? "Space"
            let accent = s["accent"] as? Dict
            let theme = accent.flatMap { a in
                number(a["red"]).flatMap { r in number(a["green"]).flatMap { g in number(a["blue"]).map { b in
                    ThemeColor(sRGB: r, g, b) } } }
            }.flatMap { ImportedTheme(colors: [$0]) }
            spaces.append(space(text(s["id"]) ?? "magnetite-\(i)", title, theme: theme, icon: text(s["icon"]),
                                pinned: rows(s["pinned"], depth: 0),
                                today: dicts(s["today"]).compactMap { item($0, pinned: false) }))
            bookmarks += walk(dicts(s["bookmarks"]), path: [title],
                              folder: { $0["kind"] as? String == "folder" ? dicts($0["children"]) : nil },
                              url: { $0["kind"] as? String == "tab" ? web($0["url"]) : nil })
        }
        let order = dicts(bar["favorite_list"])
        var favs = bar["favorites"] == nil ? order : dicts(bar["favorites"]).flatMap { dicts($0["items"]) }
        let rank = Dictionary(order.enumerated().compactMap { i, f in text(f["id"]).map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        favs = favs.enumerated().sorted { (text($0.1["id"]).flatMap { rank[$0] } ?? .max, $0.0) < (text($1.1["id"]).flatMap { rank[$0] } ?? .max, $1.0) }.map(\.1)
        let favourites = favs.compactMap { web($0["home_url"]) ?? web($0["url"]) }
        return (sidebar(spaces, favourites), bookmarks)
    }

    private static func readMagnetite(_ folder: URL) throws -> Library {
        let parsed = magnetite(try json(folder.appendingPathComponent("state.json")))
        return Library(sidebar: parsed.sidebar, history: newest(magnetiteHistory(try? json(folder.appendingPathComponent("history.json")))),
                       bookmarks: parsed.bookmarks)
    }

    /// The default profile's visits only: library history goes in with `cef/Default`, and a
    /// visit of another profile names it in `profile`.
    // ponytail: other profiles' history skipped; route by `profile` to `cef/profile-<id>` if asked.
    static func magnetiteHistory(_ any: Any?) -> [Visit] {
        dicts(any).compactMap { v in
            guard (text(v["profile"]) ?? "").isEmpty, let url = web(v["url"]), let s = number(v["visited_at"]), let at = date(s) else { return nil }
            return (url, text(v["title"]) ?? "", at)
        }
    }

    // MARK: Compass
    //
    // `Compass Spaces.json` `{profiles:[dir], order:[space id]}` in the user data folder;
    // `<profile>/Compass Sidebar.json` version 2 `{spaces:[{id,name,color:"#rrggbb"|palette name,
    // icon:{emoji|symbol},pinned:[node],today:[node]}], favorites:[node]}` (version 1 is one
    // unnamed space at the top level); node `{type:tab|folder|split, title, url, custom_title,
    // saved_url, saved_title, live, live_item, children}`. A live folder's items are skipped.

    /// `kSpaceColorPalette` in Compass's `browser/sidebar/space_model.h`; grey is no tint, and
    /// so is a name Compass cannot read.
    static let compassColours = ["blue": "#3B82F6", "purple": "#8B5CF6", "pink": "#EC4899", "red": "#EF4444",
                                 "orange": "#F97316", "yellow": "#EAB308", "green": "#22C55E"]

    static func compass(order: Any?, files: [Any]) -> ArcSidebar {
        func rows(_ any: Any?, pinned: Bool, depth: Int) -> [ArcRow] {
            dicts(any).flatMap { n -> [ArcRow] in
                switch n["type"] as? String {
                case "tab":
                    guard text(n["live_item"]) == nil else { return [] }
                    let row = tab((pinned ? web(n["saved_url"]) : nil) ?? web(n["url"]),
                                  (pinned ? text(n["saved_title"]) : nil) ?? text(n["title"]), custom: n["custom_title"])
                    return row.map { [$0] } ?? []
                case "split": return depth < 32 ? rows(n["children"], pinned: pinned, depth: depth + 1) : []
                case "folder":
                    guard n["live"] == nil, depth < 32 else { return [] }
                    let kids = rows(n["children"], pinned: pinned, depth: depth + 1)
                    return kids.isEmpty ? [] : [.folder(name: text(n["title"]) ?? "Folder", rows: kids)]
                default: return []
                }
            }
        }
        var spaces: [ArcSpace] = [], favourites: [URL] = []
        for top in files.compactMap({ $0 as? Dict }) {
            favourites += urls(rows(top["favorites"], pinned: true, depth: 0))
            for s in top["version"] as? Int == 1 ? [top] : dicts(top["spaces"]) {
                let icon = s["icon"] as? Dict
                spaces.append(space(text(s["id"])?.lowercased() ?? "compass-\(spaces.count)", text(s["name"]) ?? "Space",
                                    theme: ImportedTheme(hex: [text(s["color"]).map { compassColours[$0] ?? $0 }]),
                                    icon: text(icon?["emoji"]) ?? text(icon?["symbol"]),
                                    pinned: rows(s["pinned"], pinned: true, depth: 0),
                                    today: rows(s["today"], pinned: false, depth: 0)))
            }
        }
        var rank: [String: Int] = [:]
        for (i, id) in ((order as? Dict)?["order"] as? [Any] ?? []).compactMap({ text($0)?.lowercased() }).enumerated()
            where rank[id] == nil { rank[id] = i }
        spaces = spaces.enumerated().sorted { (rank[$0.1.id] ?? Int.max, $0.0) < (rank[$1.1.id] ?? Int.max, $1.0) }.map(\.1)
        return sidebar(spaces, favourites)
    }

    private static func readCompass(_ folder: URL) throws -> Library {
        let directory = try json(folder.appendingPathComponent("Compass Spaces.json"))
        var names = ((directory as? Dict)?["profiles"] as? [Any] ?? []).compactMap { $0 as? String }
        names += files(in: folder).filter { !names.contains($0) }
        let found: [Any] = names.compactMap { name in
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
            let file = folder.appendingPathComponent(name).appendingPathComponent("Compass Sidebar.json")
            return FileManager.default.fileExists(atPath: file.path) ? try? json(file) : nil
        }
        return Library(sidebar: compass(order: directory, files: found))
    }

    // MARK: Bay
    //
    // session.json (version 2) `{spaces:{id:{name,icon,theme:{colors}}}, spaceOrder, tabs:[{id,
    // spaceId,url,title,customTitle,pinnedUrl,pinned,pinnedRow,folderId,liveItem,peekOf}],
    // tabLists:{spaceId:[tab id]}, groups:[{id,spaceId,name,tabIds}], pinnedFolders:[{id,parentId,
    // spaceId,name}]}`. `pinned` is a favourite tile, `pinnedRow` a Pinned row, the rest Today.

    static func bay(_ any: Any?) -> ArcSidebar {
        let top = any as? Dict ?? [:]
        let spaceMap = (top["spaces"] ?? top["profiles"]) as? Dict ?? [:]
        var ids: [String] = []
        for id in ((top["spaceOrder"] ?? top["profileOrder"]) as? [Any] ?? []).compactMap({ $0 as? String }) + spaceMap.keys.sorted()
            where spaceMap[id] != nil && !id.hasPrefix("incognito:") && !ids.contains(id) { ids.append(id) }
        let tabs = dicts(top["tabs"])
        var byID: [String: Dict] = [:]
        for t in tabs { if let id = text(t["id"]), byID[id] == nil { byID[id] = t } }
        let lists = top["tabLists"] as? Dict ?? [:]
        let groups = dicts(top["groups"])
        var groupOf: [String: String] = [:]
        for g in groups {
            guard let gid = text(g["id"]) else { continue }
            for t in (g["tabIds"] as? [Any] ?? []).compactMap({ $0 as? String }) where groupOf[t] == nil { groupOf[t] = gid }
        }
        var spaces: [ArcSpace] = [], favourites: [URL] = []
        for sid in ids {
            let s = spaceMap[sid] as? Dict ?? [:]
            var pinned = Tree(dicts(top["pinnedFolders"]).filter { $0["spaceId"] as? String == sid }.compactMap { f in
                text(f["id"]).map { ($0, text(f["name"]) ?? "Folder", text(f["parentId"])) }
            })
            var today = Tree(groups.filter { $0["spaceId"] as? String == sid }.compactMap { g in
                text(g["id"]).map { ($0, text(g["name"]) ?? "Group", nil) }
            })
            var seen = Set<String>()
            let order = (lists[sid] as? [Any] ?? []).compactMap { $0 as? String } + tabs.compactMap { text($0["id"]) }
            for id in order where seen.insert(id).inserted {
                guard let t = byID[id], t["spaceId"] as? String == sid, t["liveItem"] == nil, t["peekOf"] == nil else { continue }
                let home = web(t["pinnedUrl"]) ?? web(t["url"])
                if flag(t["pinned"]) { if let home { favourites.append(home) } }
                else if flag(t["pinnedRow"]) { pinned.add(tab(home, t["title"], custom: t["customTitle"]), in: text(t["folderId"])) }
                else { today.add(tab(web(t["url"]), t["title"], custom: t["customTitle"]), in: groupOf[id]) }
            }
            let look = s["theme"] as? Dict
            let theme = ImportedTheme(hex: look?["colors"] as? [Any] ?? [], tint: number(look?["intensity"]),
                                      grain: number(look?["grain"]))
            spaces.append(space(sid, text(s["name"]) ?? "Space", theme: theme, icon: text(s["icon"]),
                                pinned: pinned.rows(), today: today.rows()))
        }
        return sidebar(spaces, favourites)
    }

    // MARK: Airc
    //
    // spaces.sqlite `entities(kind, id, body)`, body JSON with dates in Unix seconds:
    // space `{id,name,icon:{"emoji"|"symbol":{"_0":…}},theme:{colors:[{r,g,b}]},order,blankWindow}`;
    // item `{id,kind:tab|folder|split,container:{"pinned"|"today":{"spaceID"}}|{"favorites":
    // {"profileID"}},parentID,order,savedURL,title,pageTitle}`; tab `{spaceID,itemID,url,title,
    // order,folderID}` — a tab with an `itemID` is a pinned item's page, the rest are Today.
    // history.sqlite `visits(profile,url,title,visits,typed,last)`.

    static func airc(_ entities: [(kind: String, body: Any)]) -> ArcSidebar {
        let spaces = ordered(entities.filter { $0.kind == "space" }.compactMap { $0.body as? Dict }, by: "order")
        let items = entities.filter { $0.kind == "item" }.compactMap { $0.body as? Dict }
        let tabs = ordered(entities.filter { $0.kind == "tab" }.compactMap { $0.body as? Dict }, by: "order")
        func container(_ i: Dict) -> (kind: String, id: String)? {
            guard let first = (i["container"] as? Dict)?.first, let inner = first.value as? Dict else { return nil }
            return (first.key, ident(inner["spaceID"]) ?? ident(inner["profileID"]) ?? "")
        }
        var kids: [String: [Dict]] = [:]
        for i in items { if let p = ident(i["parentID"]) { kids[p, default: []].append(i) } }
        func rows(_ list: [Dict], depth: Int) -> [ArcRow] {
            guard depth < 32 else { return [] }
            return ordered(list, by: "order").flatMap { i -> [ArcRow] in
                let children = kids[ident(i["id"]) ?? ""] ?? []
                switch i["kind"] as? String {
                case "tab": return tab(web(i["savedURL"]), i["pageTitle"], custom: i["title"]).map { [$0] } ?? []
                case "split": return rows(children, depth: depth + 1)
                case "folder":
                    let inner = rows(children, depth: depth + 1)
                    return inner.isEmpty ? [] : [.folder(name: text(i["title"]) ?? "Folder", rows: inner)]
                default: return []
                }
            }
        }
        let roots = items.filter { ident($0["parentID"]) == nil }
        var out: [ArcSpace] = []
        for s in spaces where !flag(s["blankWindow"]) {
            guard let id = ident(s["id"]) else { continue }
            let pinned = rows(roots.filter { container($0).map { $0.kind == "pinned" && $0.id == id } ?? false }, depth: 0)
            var today = Tree(items.filter { container($0).map { $0.kind == "today" && $0.id == id } ?? false && $0["kind"] as? String == "folder" }
                .compactMap { f in ident(f["id"]).map { ($0, text(f["title"]) ?? "Folder", ident(f["parentID"])) } })
            for t in tabs where ident(t["spaceID"]) == id && ident(t["itemID"]) == nil {
                today.add(tab(web(t["url"]), t["title"]), in: ident(t["folderID"]))
            }
            let icon = s["icon"] as? Dict
            let look = s["theme"] as? Dict
            let theme = ImportedTheme(colors: dicts(look?["colors"]).map { c in
                number(c["r"]).flatMap { r in number(c["g"]).flatMap { g in number(c["b"]).flatMap { b in ThemeColor(sRGB: r, g, b) } } }
            }, appearance: text(look?["appearance"]), tint: number(look?["intensity"]), grain: number(look?["grain"]))
            out.append(space(id, text(s["name"]) ?? "Space", theme: theme,
                             icon: text((icon?["emoji"] as? Dict)?["_0"]) ?? text((icon?["symbol"] as? Dict)?["_0"]),
                             pinned: pinned, today: today.rows()))
        }
        let favourites = urls(rows(roots.filter { container($0)?.kind == "favorites" }, depth: 0))
        return sidebar(out, favourites)
    }

    private static func readAirc(_ folder: URL) throws -> Library {
        let store = folder.appendingPathComponent("spaces.sqlite")
        var entities: [(kind: String, body: Any)] = []
        try BrowserImport.query(store, "SELECT kind, body FROM entities WHERE kind IN ('space', 'item', 'tab')") { st in
            if let body = parse(Data(column(st, 1).utf8)) { entities.append((column(st, 0), body)) }
        }
        return Library(sidebar: airc(entities),
                       history: newest(sqliteHistory(folder.appendingPathComponent("history.sqlite"),
                                                     "SELECT url, title, last FROM visits ORDER BY last DESC")))
    }

    // MARK: Crest
    //
    // ControlPlane/session.sqlite `checkpoint(part, data)`: part `core` is JSON `{spaces:[{id:
    // {rawValue},name,symbol,folders:[{id,location:saved|current,title,parentID}],tabs:[{title,url,
    // savedURL,savedTitle,customTitle,placement:pinned|saved|current,folderID,nativeContent}]}]}`;
    // `pinned` is a favourite tile, `saved` a Pinned row, `current` Today. Every other part is one
    // Space's history `[{url,title,lastVisitedAt}]`, dates counted from 2001.

    static func crest(_ core: Any?) -> ArcSidebar {
        var spaces: [ArcSpace] = [], favourites: [URL] = []
        for (i, s) in dicts((core as? Dict)?["spaces"]).enumerated() {
            let folders = dicts(s["folders"]).compactMap { f -> (id: String, name: String, parent: String?, today: Bool)? in
                ident(f["id"]).map { ($0, text(f["title"]) ?? "Folder", ident(f["parentID"]), f["location"] as? String == "current") }
            }
            var pinned = Tree(folders.filter { !$0.today }.map { ($0.id, $0.name, $0.parent) })
            var today = Tree(folders.filter(\.today).map { ($0.id, $0.name, $0.parent) })
            for t in dicts(s["tabs"]) where t["nativeContent"] == nil {
                switch t["placement"] as? String {
                case "pinned": if let url = web(t["savedURL"]) ?? web(t["url"]) { favourites.append(url) }
                case "current": today.add(tab(web(t["url"]), t["title"], custom: t["customTitle"]), in: ident(t["folderID"]))
                default:
                    pinned.add(tab(web(t["savedURL"]) ?? web(t["url"]), text(t["savedTitle"]) ?? text(t["title"]),
                                   custom: t["customTitle"]), in: ident(t["folderID"]))
                }
            }
            spaces.append(space(ident(s["id"]) ?? "crest-\(i)", text(s["name"]) ?? "Space", icon: text(s["symbol"]),
                                pinned: pinned.rows(), today: today.rows()))
        }
        return sidebar(spaces, favourites)
    }

    static func crestHistory(_ any: Any?) -> [Visit] {
        dicts(any).compactMap { v in
            guard let url = web(v["url"]), let at = date(number(v["lastVisitedAt"]), plus: since2001) else { return nil }
            return (url, text(v["title"]) ?? "", at)
        }
    }

    private static func readCrest(_ folder: URL) throws -> Library {
        let store = folder.appendingPathComponent("ControlPlane/session.sqlite")
        var core: Any?, history: [Visit] = []
        try BrowserImport.query(store, "SELECT part, data FROM checkpoint") { st in
            let body = parse(blob(st, 1))
            if column(st, 0) == "core" { core = body } else { history += crestHistory(body) }
        }
        return Library(sidebar: crest(core), history: newest(history))
    }

    // MARK: Cra
    //
    // sidebar.json `{spaceOrder:[UUID], spaces:[{id,title,emoji,symbol,theme:{colors:[hex],accent},
    // favoritesContainerID,pinnedContainerID,todayContainerID}], favoritesContainerID?,
    // profileFavorites:[{containerID}], items:[{id,title,children:[id],data,liveFolder|pluginFolder}]}`.
    // `data` is Swift's coding of `enum ItemData { tab(TabData), folder, container(ContainerKind),
    // split(SplitData) }`: `{"tab":{"_0":{url,savedURL,savedTitle,homeTitle}}}`, `{"folder":{}}`,
    // `{"split":{"_0":{…}}}`. A pinned tab's `savedURL` is its home; `title` is the user's rename.

    static func cra(_ any: Any?) -> ArcSidebar {
        let doc = any as? Dict ?? [:]
        var items: [String: Dict] = [:]
        for i in dicts(doc["items"]) { if let id = ident(i["id"]), items[id] == nil { items[id] = i } }
        // Each folder or split opens once: a folder listing itself twice would otherwise
        // branch 2^depth times before the depth cap stops it.
        var opened = Set<String>()
        func rows(_ children: Any?, pinned: Bool, depth: Int) -> [ArcRow] {
            guard depth < 32 else { return [] }
            return (children as? [Any] ?? []).compactMap { ident($0).flatMap { items[$0] } }.flatMap { i -> [ArcRow] in
                let data = i["data"] as? Dict ?? [:]
                if let t = (data["tab"] as? Dict)?["_0"] as? Dict {
                    let row = tab((pinned ? web(t["savedURL"]) : nil) ?? web(t["url"]),
                                  (pinned ? text(t["homeTitle"]) : nil) ?? text(t["savedTitle"]), custom: i["title"])
                    return row.map { [$0] } ?? []
                }
                guard let id = ident(i["id"]), opened.insert(id).inserted else { return [] }
                if data["split"] != nil { return rows(i["children"], pinned: pinned, depth: depth + 1) }
                guard data["folder"] != nil, i["liveFolder"] == nil, i["pluginFolder"] == nil else { return [] }
                let inner = rows(i["children"], pinned: pinned, depth: depth + 1)
                return inner.isEmpty ? [] : [.folder(name: text(i["title"]) ?? "Folder", rows: inner)]
            }
        }
        let all = dicts(doc["spaces"])
        var byID: [String: Dict] = [:]
        for s in all { if let id = ident(s["id"]), byID[id] == nil { byID[id] = s } }
        var order: [String] = []
        for id in (doc["spaceOrder"] as? [Any] ?? []).compactMap({ ident($0) }) + all.compactMap({ ident($0["id"]) })
            where byID[id] != nil && !order.contains(id) { order.append(id) }
        var containers = [ident(doc["favoritesContainerID"])] + dicts(doc["profileFavorites"]).map { ident($0["containerID"]) }
        var spaces: [ArcSpace] = []
        for id in order {
            guard let s = byID[id] else { continue }
            containers.append(ident(s["favoritesContainerID"]))
            let theme = s["theme"] as? Dict
            spaces.append(space(id, text(s["title"]) ?? "Space",
                                theme: ImportedTheme(hex: (theme?["colors"] as? [Any]).flatMap { $0.isEmpty ? nil : $0 } ?? [theme?["accent"]],
                                                     appearance: text(theme?["appearance"]), tint: number(theme?["intensity"]),
                                                     grain: number(theme?["noise"])),
                                icon: text(s["emoji"]) ?? text(s["symbol"]),
                                pinned: rows(ident(s["pinnedContainerID"]).flatMap { items[$0] }?["children"], pinned: true, depth: 0),
                                today: rows(ident(s["todayContainerID"]).flatMap { items[$0] }?["children"], pinned: false, depth: 0)))
        }
        let favourites = containers.compactMap { $0.flatMap { items[$0] } }.flatMap { urls(rows($0["children"], pinned: true, depth: 0)) }
        return sidebar(spaces, favourites)
    }

    // MARK: Circa
    //
    // `Orbit/session.json` (version 2+) `{spaces:[{id:{rawValue},name}], organization:{tabs:[{id,
    // url,pageTitle,customTitle,pinnedURL,liveFolderChild}], folders:[{id,title,children:[node],
    // liveFolder}], splits:[{id,tabIDs}], favorites:[{profileID,items:[node]}], spaces:[{spaceID,
    // pinned:[node],today:[node]}]}}`; ids are `{"rawValue": UUID}`, a node is `{"tab"|"folder"|
    // "split": id}`. Version 1 files have no organization and are left to Circa's own migration.

    static func circa(_ any: Any?) -> ArcSidebar {
        let doc = any as? Dict ?? [:]
        let org = doc["organization"] as? Dict ?? [:]
        func index(_ key: String) -> [String: Dict] {
            var out: [String: Dict] = [:]
            for d in dicts(org[key]) { if let id = ident(d["id"]), out[id] == nil { out[id] = d } }
            return out
        }
        let tabs = index("tabs"), folders = index("folders"), splits = index("splits")
        var opened = Set<String>()   // as in `cra`: each folder or split opens once
        func rows(_ nodes: [Any], pinned: Bool, depth: Int) -> [ArcRow] {
            guard depth < 32 else { return [] }
            return nodes.compactMap { $0 as? Dict }.flatMap { n -> [ArcRow] in
                if let id = ident(n["tab"]) {
                    guard let t = tabs[id], t["liveFolderChild"] == nil else { return [] }
                    let row = tab((pinned ? web(t["pinnedURL"]) : nil) ?? web(t["url"]), t["pageTitle"], custom: t["customTitle"])
                    return row.map { [$0] } ?? []
                }
                if let id = ident(n["split"]) {
                    guard opened.insert("split:" + id).inserted else { return [] }
                    return rows((splits[id]?["tabIDs"] as? [Any] ?? []).map { ["tab": $0] }, pinned: pinned, depth: depth + 1)
                }
                guard let id = ident(n["folder"]), let f = folders[id], f["liveFolder"] == nil,
                      opened.insert("folder:" + id).inserted else { return [] }
                let inner = rows(f["children"] as? [Any] ?? [], pinned: pinned, depth: depth + 1)
                return inner.isEmpty ? [] : [.folder(name: text(f["title"]) ?? "Folder", rows: inner)]
            }
        }
        var sections: [String: Dict] = [:]
        for s in dicts(org["spaces"]) { if let id = ident(s["spaceID"]), sections[id] == nil { sections[id] = s } }
        var spaces: [ArcSpace] = []
        for s in dicts(doc["spaces"]) {
            guard let id = ident(s["id"]), !spaces.contains(where: { $0.id == id }) else { continue }
            let section = sections[id] ?? [:]
            spaces.append(space(id, text(s["name"]) ?? "Space",
                                pinned: rows(section["pinned"] as? [Any] ?? [], pinned: true, depth: 0),
                                today: rows(section["today"] as? [Any] ?? [], pinned: false, depth: 0)))
        }
        let favourites = dicts(org["favorites"]).flatMap { urls(rows($0["items"] as? [Any] ?? [], pinned: true, depth: 0)) }
        return sidebar(spaces, favourites)
    }

    // MARK: Yalqen
    //
    // Electron app; data in `yalqen-electron-prototype` (other profiles under `profiles/<uuid>`,
    // not read). workspaces.json `[{id,name,icon,savedAt,window}]` lists every Space but the
    // default one (id ""); tabs.json `{version:2, windows:[{tabs:[{url,title,pinnedUrl,group,space}],
    // groupParents:{group:parent}, spaceGroups:{space:{groupParents}}}]}` holds every Space's tabs
    // (a tab with `pinnedUrl` is pinned; groups are named, nested through `groupParents`);
    // favorites.json `[{url,title}]`; history.json `[{url,title,visitedAt}]` and bookmarks.json
    // `{folders:[{id,title,parentId}], bookmarks:[{title,url,folderId,createdAt}]}`, ms since 1970.

    static func yalqen(workspaces: Any?, tabs: Any?, favorites: Any?) -> ArcSidebar {
        var list: [(id: String, name: String, icon: String?)] = [("", "Personal", nil)]
        let entries = dicts(workspaces).enumerated()
            .sorted { (number($0.1["savedAt"]) ?? 0, $0.0) < (number($1.1["savedAt"]) ?? 0, $1.0) }.map(\.1)
        for w in entries {
            guard let id = text(w["id"]), !list.contains(where: { $0.id == id }) else { continue }
            list.append((id, text(w["name"]) ?? "Space", text(w["icon"])))
        }
        let known = Set(list.map(\.id))
        let session = tabs as? Dict ?? [:]
        let windows = session["version"] as? Int == 1 ? [session] : dicts(session["windows"])
        var bySpace: [String: [Dict]] = [:], parents: [String: [String: String]] = [:]
        func groupParents(_ any: Any?, into space: String) {
            for (child, parent) in any as? Dict ?? [:] { if let parent = text(parent) { parents[space, default: [:]][child] = parent } }
        }
        for w in windows {
            groupParents(w["groupParents"], into: "")
            for (space, groups) in w["spaceGroups"] as? Dict ?? [:] { groupParents((groups as? Dict)?["groupParents"], into: space) }
            for t in dicts(w["tabs"]) {
                let space = text(t["space"]).flatMap { known.contains($0) ? $0 : nil } ?? ""
                bySpace[space, default: []].append(t)
            }
        }
        // A Space tabs.json has nothing of: its own saved window, as older builds kept it.
        for w in entries {
            guard let id = text(w["id"]), bySpace[id] == nil, let window = w["window"] as? Dict else { continue }
            bySpace[id] = dicts(window["tabs"])
            groupParents(window["groupParents"], into: id)
        }
        var spaces: [ArcSpace] = []
        for s in list {
            let tree = parents[s.id] ?? [:]
            let names = Set(tree.keys).union(tree.values).union((bySpace[s.id] ?? []).compactMap { text($0["group"]) })
            let defs = names.sorted().map { ($0, $0, tree[$0]) }
            var pinned = Tree(defs), today = Tree(defs)
            for t in bySpace[s.id] ?? [] {
                if let home = web(t["pinnedUrl"]) { pinned.add(tab(home, t["title"]), in: text(t["group"])) }
                else { today.add(tab(web(t["url"]), t["title"]), in: text(t["group"])) }
            }
            spaces.append(space(s.id.isEmpty ? "yalqen-default" : s.id, s.name, icon: s.icon,
                                pinned: pinned.rows(), today: today.rows()))
        }
        return sidebar(spaces, dicts(favorites).compactMap { web($0["url"]) })
    }

    static func yalqenHistory(_ any: Any?) -> [Visit] {
        dicts(any).compactMap { v in
            guard let url = web(v["url"]), let ms = number(v["visitedAt"]), let at = date(ms / 1000) else { return nil }
            return (url, text(v["title"]) ?? "", at)
        }
    }

    static func yalqenBookmarks(_ any: Any?) -> [BookmarkImportItem] {
        let top = any as? Dict ?? [:]
        var folders: [String: (title: String, parent: String?)] = [:]
        for f in dicts(top["folders"]) { if let id = text(f["id"]) { folders[id] = (text(f["title"]) ?? "Folder", text(f["parentId"])) } }
        return dicts(top["bookmarks"]).compactMap { b in
            guard let url = web(b["url"]) else { return nil }
            var path: [String] = [], seen = Set<String>()
            var current = text(b["folderId"])
            while let id = current, let f = folders[id], seen.insert(id).inserted, path.count < 32 {
                path.insert(f.title, at: 0)
                current = f.parent
            }
            return BookmarkImportItem(url: url, title: text(b["title"]) ?? "", folder: path.isEmpty ? nil : path.joined(separator: " / "),
                                      at: number(b["createdAt"]).flatMap { date($0 / 1000) })
        }
    }

    private static func readYalqen(_ folder: URL) throws -> Library {
        func file(_ name: String) -> Any? { try? json(folder.appendingPathComponent(name)) }
        let workspaces = try json(folder.appendingPathComponent("workspaces.json"))
        return Library(sidebar: yalqen(workspaces: workspaces, tabs: file("tabs.json"), favorites: file("favorites.json")),
                       history: newest(yalqenHistory(file("history.json"))), bookmarks: yalqenBookmarks(file("bookmarks.json")))
    }

    // MARK: ilo
    //
    // Spaces.json `{favorites:[tab], spaces:[{id,name,color:0xRRGGBB,icon,pinned:[row],today:[tab],
    // favorites:[tab]}]}`; a pinned row is a folder `{folder:name,id,parent}` or a tab `{pinned_url,
    // name,parent,history}`. A tab's current page is only in its pickled `history`, so only pinned
    // tabs and favourites (both keep `pinned_url`) come across; Today and history are skipped.

    static func ilo(_ any: Any?) -> ArcSidebar {
        let top = any as? Dict ?? [:]
        var favourites = dicts(top["favorites"]).compactMap { web($0["pinned_url"]) }
        var spaces: [ArcSpace] = []
        for (i, s) in dicts(top["spaces"]).enumerated() {
            guard let name = s["name"] as? String else { continue }
            var pinned = Tree()
            for row in dicts(s["pinned"]) {
                if let folder = row["folder"] as? String {
                    if let id = text(row["id"]) { pinned.define(id, folder.isEmpty ? "Folder" : folder, text(row["parent"])) }
                } else {
                    pinned.add(tab(web(row["pinned_url"]), nil, custom: row["name"]), in: text(row["parent"]))
                }
            }
            favourites += dicts(s["favorites"]).compactMap { web($0["pinned_url"]) }
            let colour = s["color"] as? Int
            let theme = colour.flatMap { ImportedTheme(colors: [ImportedTheme.packed($0)]) }
            spaces.append(space(text(s["id"]) ?? "ilo-\(i)", name.isEmpty ? "Space" : name, theme: theme, icon: text(s["icon"]),
                                pinned: pinned.rows(), today: []))
        }
        return sidebar(spaces, favourites)
    }

    // MARK: Offline checks

    static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append(("indie: " + name, ok)) }
        func j(_ s: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        func u(_ s: String) -> URL { URL(string: s)! }
        func t(_ s: String, _ title: String = "", _ custom: String? = nil) -> ArcRow { .tab(url: u(s), title: title, customName: custom) }
        func fav(_ bar: ArcSidebar) -> [URL] { bar.favourites[ZenImport.directory] ?? [] }

        // Search / Quo
        let work = "AAAAAAAA-0000-0000-0000-000000000002"
        let spacesJSON = #"[{"id":"00000000-0000-0000-0000-000000000001","name":"Personal","colour":0},{"id":"\#(work)","name":"Work","colour":1,"icon":"briefcase"}]"#
        let pinsJSON = #"{"\#(work)":[{"id":"P1","letter":"g","home":"https://gh.com/","title":"GitHub","name":"Code","listed":true,"folder":"F0000000-0000-0000-0000-000000000001"},{"id":"P2","letter":"m","home":"https://mail.com/","title":"Mail"},{"id":"P3","letter":"t","home":"https://top.com/","title":"Top","listed":true}],"shared":[{"id":"P4","letter":"y","home":"https://yt.com/","title":"YT"}]}"#
        let foldersJSON = #"{"\#(work)":[{"id":"F0000000-0000-0000-0000-000000000001","name":"Dev","collapsed":false},{"id":"F0000000-0000-0000-0000-000000000002","name":"Feed","feed":"https://x.com/feed"}]}"#
        let workSession = #"{"tabs":[{"url":"https://gh.com/pulls","title":"PRs","pin":"g","pinID":"P1"},{"url":"https://news.com/","title":"News","name":"My News","groupID":"G0000000-0000-0000-0000-000000000001"}],"active":0,"groups":[{"id":"G0000000-0000-0000-0000-000000000001","name":"Reading","collapsed":false}],"splits":[]}"#
        let firstSession = #"{"tabs":[{"url":"https://a.com/","title":"A"},{"url":"about:blank","title":""}],"active":0}"#
        let s = search(spaces: j(spacesJSON), pins: j(pinsJSON), folders: j(foldersJSON),
                       sessions: [searchFirst: j(firstSession) as Any, work: j(workSession) as Any])
        assert("search: Spaces in file order with colour and icon",
               s.spaces.map(\.title) == ["Personal", "Work"]
                   && s.spaces.last?.themeHex == ArcSidebar.hex(red: 0.26, green: 0.52, blue: 0.96)
                   && s.spaces.last?.icon == ZenImport.icon("briefcase"))
        assert("search: listed pins are rows, folders first, feed folders dropped",
               s.spaces.last?.pinned == [.folder(name: "Dev", rows: [t("https://gh.com/", "GitHub", "Code")]),
                                         t("https://top.com/", "Top")])
        assert("search: shared pins then squares are favourites", fav(s) == [u("https://yt.com/"), u("https://mail.com/")])
        assert("search: open tabs keep groups; pinned entries and about: pages stay out",
               s.spaces.last?.today == [.folder(name: "Reading", rows: [t("https://news.com/", "News", "My News")])]
                   && s.spaces.first?.today == [t("https://a.com/", "A")])
        let legacy = search(spaces: nil, pins: nil, folders: nil,
                            sessions: [searchFirst: j(#"{"tabs":[{"url":"https://x.com/","title":"X","pin":"x","home":"https://home.com/"}],"active":0}"#) as Any])
        assert("search: before pins.json the session's pins are read, no spaces.json is one Space",
               legacy.spaces.map(\.title) == ["Personal"] && fav(legacy) == [u("https://home.com/")])
        let visits = searchHistory(j(#"[{"url":"https://a.com/","key":"a.com","title":"A","count":3,"last":800000000},{"url":"ftp://x/","key":"x","title":"","count":1,"last":1}]"#))
        assert("search: history dates count from 2001",
               visits.count == 1 && visits.first?.at.timeIntervalSince1970 == 978_307_200 + 800_000_000)
        let marks = searchBookmarks(j(#"[{"id":"1","title":"Dev","children":[{"id":"2","title":"Swift","url":"https://swift.org/"}]},{"id":"3","title":"Bad","url":"javascript:alert(1)"}]"#))
        assert("search: bookmark tree keeps its folder path", marks.count == 1 && marks.first?.folder == "Dev")

        // The same through files, as `read` finds them.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("vane-indie-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func put(_ name: String, _ body: String) { try? Data(body.utf8).write(to: dir.appendingPathComponent(name)) }
        put("spaces.json", spacesJSON); put("pins.json", pinsJSON); put("pin-folders.json", foldersJSON)
        put("session.json", firstSession); put("session-\(work).json", workSession)
        put("session-cookies-x.json", "{}")
        put("history.json", #"[{"url":"https://a.com/","key":"a","title":"A","count":1,"last":700000000}]"#)
        put("history-space-\(work).json", #"[{"url":"https://a.com/","key":"a","title":"A2","count":1,"last":800000000}]"#)
        put("bookmarks.json", #"[{"id":"1","title":"S","url":"https://s.com/"}]"#)
        let read = try? browsers.first { $0.name == "Quo" }?.read(dir)
        assert("search: read finds every session, history and bookmark file",
               read?.sidebar?.spaces.count == 2 && read?.sidebar?.spaces.last?.today.count == 1
                   && read?.history.count == 1 && read?.history.first?.title == "A2" && read?.bookmarks.count == 1)

        // Zigzag
        let z = zigzag(library: j(#"{"spaces":[{"id":"S1","name":"Home","color":"slate","icon":"🏠","bookmarks":[{"id":"B1","url":"https://a.com/","title":"A"},{"id":"B2","url":"https://b.com/","title":"B"}],"folders":[{"id":"F1","name":"Docs","bookmarkIDs":["B2"],"isOpen":true}]}],"favorites":[{"id":"X","url":"https://fav.com/","title":"Fav"}],"searchEngine":"google"}"#),
                       session: j(#"{"windows":[{"frame":[0,0,1,1],"sidebarVisible":true,"sidebarWidth":240,"currentSpaceID":"S1","spaces":[{"spaceID":"S1","tabs":[{"id":"T1","url":"https://news.com/","title":"News","lastActivated":0,"createdAt":0,"groupID":"G1","customTitle":"N"}]}],"bookmarkTabs":[],"tabGroups":[{"id":"G1","name":"Grp","isOpen":true}]}]}"#))
        assert("zigzag: a palette name comes across as its swatch", z.spaces.first?.themeHex == "#8EA3B8")
        assert("zigzag: space bookmarks are pinned rows in their folders",
               z.spaces.first?.pinned == [t("https://a.com/", "A"), .folder(name: "Docs", rows: [t("https://b.com/", "B")])])
        assert("zigzag: session tabs are Today in their groups; favorites",
               z.spaces.first?.today == [.folder(name: "Grp", rows: [t("https://news.com/", "News", "N")])]
                   && fav(z) == [u("https://fav.com/")] && z.spaces.first?.icon == ZenImport.icon("🏠"))

        // Magnetite
        let m = magnetite(j(#"{"sidebar":{"format":"magnetite-sidebar","version":1,"profiles":[],"favorites":[{"profile_id":"default","items":[{"id":"f","url":"https://fav.com/now","home_url":"https://fav.com/","title":"F"}]}],"spaces":[{"id":"s1","title":"Home","icon":"🏠","accent":{"red":1.0,"green":0.0,"blue":0.0},"profile_id":"default","pinned":[{"kind":"tab","id":"p","url":"https://gh.com/x","home_url":"https://gh.com/","title":"GH","custom_title":true},{"kind":"folder","id":"fo","title":"Docs","children":[{"kind":"tab","id":"d","url":"https://docs.com/","title":"D"}]}],"today":[{"id":"t","url":"https://news.com/","title":"N"}],"bookmarks":[{"kind":"folder","id":"b","title":"Read","children":[{"kind":"tab","id":"r","url":"https://read.com/","title":"R"}]}]}]},"active_space":"s1"}"#))
        assert("magnetite: pinned home pages, folders, Today and accent",
               m.sidebar.spaces.first?.pinned == [t("https://gh.com/", "GH", "GH"), .folder(name: "Docs", rows: [t("https://docs.com/", "D")])]
                   && m.sidebar.spaces.first?.today == [t("https://news.com/", "N")] && m.sidebar.spaces.first?.themeHex == "#FF0000")
        assert("magnetite: favourites and per-Space bookmarks",
               fav(m.sidebar) == [u("https://fav.com/")] && m.bookmarks.first?.folder == "Home / Read")
        let ml = magnetite(j(#"{"sidebar":{"favorites":[{"profile_id":"default","items":[{"id":"a","url":"https://a.com/","title":"A"},{"id":"b","url":"https://b.com/","title":"B"}]}],"favorite_list":[{"id":"b","url":"https://b.com/","title":"B"},{"id":"a","url":"https://a.com/","title":"A"}],"spaces":[]}}"#))
        let mo = magnetite(j(#"{"sidebar":{"favorite_list":[{"id":"c","url":"https://c.com/","title":"C"}],"spaces":[]}}"#))
        assert("magnetite: favorite_list orders favourites, and stands alone without favorites",
               fav(ml.sidebar) == [u("https://b.com/"), u("https://a.com/")] && fav(mo.sidebar) == [u("https://c.com/")])
        let mh = magnetiteHistory(j(#"[{"id":"1","url":"https://h.com/","title":"H","visited_at":1794306000},{"id":"2","url":"about:blank","title":"","visited_at":1},{"id":"3","url":"https://work.com/","title":"W","visited_at":5,"profile":"work"}]"#))
        assert("magnetite: history.json visits in seconds, web pages of the default profile only",
               mh.count == 1 && mh.first?.url == u("https://h.com/") && mh.first?.at.timeIntervalSince1970 == 1794306000)

        // Compass
        let c = compass(order: j(##"{"version":1,"profiles":["Default"],"order":["b","a"]}"##), files: [j(##"{"version":2,"active":"a","spaces":[{"id":"a","name":"Home","color":"#ff0000","icon":{"emoji":"🏠"},"archive_after_hours":12,"pinned":[{"id":"1","type":"tab","url":"https://gh.com/x","title":"x","saved_url":"https://gh.com/","saved_title":"GitHub","custom_title":"Code"},{"id":"2","type":"folder","title":"F","children":[{"id":"3","type":"split","title":"","children":[{"id":"4","type":"tab","url":"https://l.com/","title":"L"},{"id":"5","type":"tab","url":"https://r.com/","title":"R"}]}]},{"id":"6","type":"folder","title":"PRs","live":{"plugin":"gh"},"children":[{"id":"7","type":"tab","url":"https://pr.com/","title":"PR","live_item":"k"}]}],"today":[{"id":"8","type":"tab","url":"https://news.com/","title":"N"}],"archive":[]},{"id":"b","name":"Work","color":"blue","pinned":[],"today":[]}],"favorites":[{"id":"9","type":"tab","url":"https://fav.com/","title":"Fav"}],"link_rules":[]}"##) as Any])
        assert("compass: Spaces in the directory's order, hex colour, emoji",
               c.spaces.map(\.title) == ["Work", "Home"] && c.spaces.last?.themeHex == "#FF0000"
                   && c.spaces.first?.themeHex == "#3B82F6")
        assert("compass: saved pages, split panes flattened in folders, live folders skipped",
               c.spaces.last?.pinned == [t("https://gh.com/", "GitHub", "Code"),
                                         .folder(name: "F", rows: [t("https://l.com/", "L"), t("https://r.com/", "R")])]
                   && c.spaces.last?.today.count == 1 && fav(c) == [u("https://fav.com/")])

        // Bay
        let b = bay(j(##"{"version":2,"spaces":{"default":{"id":"default","name":"Home","color":"blue","icon":"🏠","createdAt":0,"theme":{"colors":["#00ff00"],"intensity":1,"grain":0}},"incognito:x":{"id":"incognito:x","name":"P","color":"blue","icon":null,"createdAt":0}},"spaceOrder":["default"],"tabs":[{"id":"t1","windowId":"","spaceId":"default","url":"https://yt.com/watch","title":"YT","favicon":null,"pinned":true,"muted":false,"zoom":1,"customTitle":null,"customIcon":null,"pinnedUrl":"https://yt.com/","navigation":null,"openerId":null,"createdAt":0,"lastActiveAt":0},{"id":"t2","windowId":"","spaceId":"default","url":"https://gh.com/x","title":"GH","favicon":null,"pinned":false,"pinnedRow":true,"folderId":"f2","muted":false,"zoom":1,"customTitle":"Code","customIcon":null,"pinnedUrl":"https://gh.com/","navigation":null,"openerId":null,"createdAt":0,"lastActiveAt":0},{"id":"t3","windowId":"","spaceId":"default","url":"https://news.com/","title":"N","favicon":null,"pinned":false,"muted":false,"zoom":1,"customTitle":null,"customIcon":null,"pinnedUrl":null,"navigation":null,"openerId":null,"createdAt":0,"lastActiveAt":0}],"tabLists":{"default":["t3","t2","t1"]},"groups":[{"id":"g","spaceId":"default","name":"Read","icon":null,"color":null,"collapsed":false,"pinned":false,"tabIds":["t3"],"createdAt":0}],"pinnedFolders":[{"id":"f1","spaceId":"default","name":"Outer","icon":null,"collapsed":false,"createdAt":0},{"id":"f2","parentId":"f1","spaceId":"default","name":"Inner","icon":null,"collapsed":false,"createdAt":0}]}"##))
        assert("bay: private Spaces skipped; theme colour",
               b.spaces.map(\.title) == ["Home"] && b.spaces.first?.themeHex == "#00FF00"
                   && b.spaces.first?.theme?.tint == 1 && b.spaces.first?.theme?.grain == 0)
        assert("bay: pinned tiles are favourites, pinned rows nest in folders, the rest Today in groups",
               fav(b) == [u("https://yt.com/")]
                   && b.spaces.first?.pinned == [.folder(name: "Outer", rows: [.folder(name: "Inner", rows: [t("https://gh.com/", "GH", "Code")])])]
                   && b.spaces.first?.today == [.folder(name: "Read", rows: [t("https://news.com/", "N")])])

        // Airc
        let aircSpaces = [
            #"{"id":"s1","name":"Home","icon":{"emoji":{"_0":"🏠"}},"theme":{"colors":[{"r":1,"g":0,"b":0,"a":1}],"intensity":0.8,"grain":0,"texture":"grain","appearance":"auto"},"profileID":"p","order":1,"pinnedCollapsed":false,"createdAt":0}"#,
            #"{"id":"s2","name":"Work","theme":{"colors":[],"intensity":0.8,"grain":0,"texture":"grain","appearance":"auto"},"profileID":"p","order":0,"pinnedCollapsed":false,"createdAt":0}"#,
        ]
        let aircItems = [
            #"{"container":{"pinned":{"spaceID":"s1"}},"createdAt":0,"id":"i1","isCollapsed":false,"kind":"tab","order":2,"pageTitle":"GitHub","savedURL":"https://gh.com/","title":"Code"}"#,
            #"{"container":{"pinned":{"spaceID":"s1"}},"createdAt":0,"id":"i2","isCollapsed":false,"kind":"folder","order":1,"title":"Docs"}"#,
            #"{"container":{"pinned":{"spaceID":"s1"}},"createdAt":0,"id":"i3","isCollapsed":false,"kind":"tab","order":0,"pageTitle":"D","parentID":"i2","savedURL":"https://docs.com/"}"#,
            #"{"container":{"favorites":{"profileID":"p"}},"createdAt":0,"id":"i4","isCollapsed":false,"kind":"tab","order":0,"savedURL":"https://fav.com/"}"#,
            #"{"container":{"today":{"spaceID":"s1"}},"createdAt":0,"id":"i5","isCollapsed":false,"kind":"folder","order":0,"title":"Tidy"}"#,
        ]
        let aircTabs = [
            #"{"id":"t1","profileID":"p","spaceID":"s1","url":"https://news.com/","title":"N","order":1,"isMuted":false,"createdAt":0,"lastActiveAt":0,"folderID":"i5"}"#,
            #"{"id":"t2","profileID":"p","spaceID":"s1","itemID":"i1","url":"https://gh.com/live","title":"x","order":0,"isMuted":false,"createdAt":0,"lastActiveAt":0}"#,
        ]
        let entities = aircSpaces.map { ("space", $0) } + aircItems.map { ("item", $0) } + aircTabs.map { ("tab", $0) }
        let a = airc(entities.compactMap { e in j(e.1).map { (e.0, $0) } })
        assert("airc: intensity and grain; an automatic appearance stays automatic",
               a.spaces.last?.theme?.tint == 0.8 && a.spaces.last?.theme?.grain == 0 && a.spaces.last?.theme?.appearance == nil)
        assert("airc: Spaces by order with theme and emoji",
               a.spaces.map(\.title) == ["Work", "Home"] && a.spaces.last?.themeHex == "#FF0000"
                   && a.spaces.last?.icon == ZenImport.icon("🏠"))
        assert("airc: pinned items by order, Today folders, pinned pages' tabs left out, favourites",
               a.spaces.last?.pinned == [.folder(name: "Docs", rows: [t("https://docs.com/", "D")]), t("https://gh.com/", "GitHub", "Code")]
                   && a.spaces.last?.today == [.folder(name: "Tidy", rows: [t("https://news.com/", "N")])]
                   && fav(a) == [u("https://fav.com/")])
        func sqlite(_ file: URL, _ sql: String) {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            if sqlite3_open(file.path, &db) == SQLITE_OK { sqlite3_exec(db, sql, nil, nil, nil) }
        }
        let aircDir = dir.appendingPathComponent("Airc")
        try? fm.createDirectory(at: aircDir, withIntermediateDirectories: true)
        sqlite(aircDir.appendingPathComponent("spaces.sqlite"),
               "CREATE TABLE entities(kind TEXT NOT NULL, id TEXT NOT NULL, body TEXT NOT NULL, ts REAL NOT NULL, PRIMARY KEY(kind, id));"
                   + entities.enumerated().map { "INSERT INTO entities VALUES('\($0.1.0)', '\($0.0)', '\($0.1.1)', 0);" }.joined())
        sqlite(aircDir.appendingPathComponent("history.sqlite"),
               "CREATE TABLE visits(profile TEXT NOT NULL, url TEXT NOT NULL, title TEXT NOT NULL, visits INTEGER NOT NULL, typed INTEGER NOT NULL, last REAL NOT NULL, PRIMARY KEY(profile, url)); INSERT INTO visits VALUES('p', 'https://a.com/', 'A', 2, 0, 1700000000);")
        let aircRead = try? browsers.first { $0.name == "Airc" }?.read(aircDir)
        assert("airc: read takes the entities table and history in Unix seconds",
               aircRead?.sidebar == a && aircRead?.history.first?.at.timeIntervalSince1970 == 1_700_000_000)

        // Crest
        let cr = crest(j(#"{"spaces":[{"id":{"rawValue":"5A000000-0000-0000-0000-000000000001"},"profile":{"id":"P"},"name":"Home","symbol":"house.fill","accent":"indigo","folders":[{"id":{"rawValue":"F1"},"location":"saved","title":"Docs","isCollapsed":false},{"id":{"rawValue":"F2"},"location":"current","title":"Group","isCollapsed":false,"isGroup":true}],"tabs":[{"id":{"rawValue":"T1"},"title":"YT","url":"https://yt.com/w","savedURL":"https://yt.com/","symbol":"globe","placement":"pinned","lastActivatedAt":0,"keepsPageLoaded":false},{"id":{"rawValue":"T2"},"title":"now","url":"https://gh.com/x","savedURL":"https://gh.com/","savedTitle":"GitHub","customTitle":"Code","symbol":"globe","placement":"saved","folderID":{"rawValue":"F1"},"lastActivatedAt":0,"keepsPageLoaded":false},{"id":{"rawValue":"T3"},"title":"N","url":"https://news.com/","symbol":"globe","placement":"current","folderID":{"rawValue":"F2"},"lastActivatedAt":0,"keepsPageLoaded":false},{"id":{"rawValue":"T4"},"title":"Notes","nativeContent":{"kind":"notes"},"symbol":"note","placement":"saved","lastActivatedAt":0,"keepsPageLoaded":false}],"splitGroups":[],"archivedTabs":[],"history":[]}]}"#))
        assert("crest: pinned placement is a favourite, saved a Pinned row, current Today",
               fav(cr) == [u("https://yt.com/")]
                   && cr.spaces.first?.pinned == [.folder(name: "Docs", rows: [t("https://gh.com/", "GitHub", "Code")])]
                   && cr.spaces.first?.today == [.folder(name: "Group", rows: [t("https://news.com/", "N")])])
        let crH = crestHistory(j(#"[{"id":"X","url":"https://a.com/","title":"A","firstVisitedAt":1,"lastVisitedAt":800000000,"visitCount":2}]"#))
        assert("crest: per-Space history parts count from 2001", crH.first?.at.timeIntervalSince1970 == 978_307_200 + 800_000_000)

        // Cra
        let tabData = { (url: String, saved: String, title: String) in #"{"tab":{"_0":{"url":"\#(url)","savedURL":"\#(saved)","savedTitle":"\#(title)","muted":false}}}"# }
        let k = cra(j(##"{"version":1,"spaceOrder":["A2","A1"],"spaces":[{"id":"A1","title":"Home","emoji":"🏠","theme":{"colors":["#8389FF","#8389FF"],"intensity":0.5,"noise":0,"appearance":"light","accent":"#8389FF"},"favoritesContainerID":"C1","pinnedContainerID":"C2","todayContainerID":"C3","createdAt":"2026-11-06T08:00:00Z"},{"id":"A2","title":"Work","emoji":"","theme":{"colors":[],"intensity":0.5,"noise":0,"appearance":"light"},"favoritesContainerID":"C4","pinnedContainerID":"C5","todayContainerID":"C6","createdAt":"2026-11-06T08:00:00Z"}],"items":[{"id":"C1","children":["T1"],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":{"container":{"_0":{"favorites":{"spaceID":"A1"}}}}},{"id":"C2","children":["F1","T2"],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":{"container":{"_0":{"pinned":{"spaceID":"A1"}}}}},{"id":"C3","children":["S1"],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":{"container":{"_0":{"today":{"spaceID":"A1"}}}}},{"id":"T1","parentID":"C1","children":[],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":\##(tabData("https://fav.com/x", "https://fav.com/", "Fav"))},{"id":"F1","parentID":"C2","title":"Reading","children":["T3"],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":{"folder":{}}},{"id":"T3","parentID":"F1","children":[],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":\##(tabData("https://read.com/2", "https://read.com/", "Article"))},{"id":"T2","parentID":"C2","title":"Mine","children":[],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":\##(tabData("https://gh.com/", "https://gh.com/", "GitHub"))},{"id":"S1","parentID":"C3","children":["T4","T5"],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":{"split":{"_0":{"orientation":"horizontal"}}}},{"id":"T4","parentID":"S1","children":[],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":\##(tabData("https://l.com/", "https://l.com/", "L"))},{"id":"T5","parentID":"S1","children":[],"isUnread":false,"createdAt":"2026-11-06T08:00:00Z","data":\##(tabData("https://r.com/", "https://r.com/", "R"))}]}"##))
        assert("cra: every colour, intensity, noise as grain, light appearance",
               k.spaces.last?.theme?.colors.count == 2 && k.spaces.last?.theme?.tint == 0.5
                   && k.spaces.last?.theme?.grain == 0 && k.spaces.last?.theme?.appearance == "light"
                   && k.spaces.first?.theme?.tint == nil && k.spaces.first?.theme?.appearance == "light")
        assert("cra: spaceOrder, theme, enum-coded tabs and folders with renames",
               k.spaces.map(\.title) == ["Work", "Home"] && k.spaces.last?.themeHex == "#8389FF"
                   && k.spaces.last?.pinned == [.folder(name: "Reading", rows: [t("https://read.com/", "Article")]), t("https://gh.com/", "GitHub", "Mine")])
        assert("cra: splits flatten into Today; favorites containers",
               k.spaces.last?.today == [t("https://l.com/", "L"), t("https://r.com/", "R")] && fav(k) == [u("https://fav.com/")])

        // Circa
        let ci = circa(j(#"{"version":4,"profiles":[{"id":{"rawValue":"P"},"name":"Personal"}],"spaces":[{"id":{"rawValue":"S1"},"profileID":{"rawValue":"P"},"name":"Home"}],"windows":[],"tabs":[],"themeImports":[],"organization":{"tabs":[{"id":{"rawValue":"T1"},"url":"https://gh.com/x","pageTitle":"GH","customTitle":"Code","pinnedURL":"https://gh.com/","createdAt":0,"lastActiveAt":0},{"id":{"rawValue":"T2"},"url":"https://l.com/","createdAt":0,"lastActiveAt":0},{"id":{"rawValue":"T3"},"url":"https://r.com/","createdAt":0,"lastActiveAt":0},{"id":{"rawValue":"T4"},"url":"https://fav.com/x","pinnedURL":"https://fav.com/","createdAt":0,"lastActiveAt":0},{"id":{"rawValue":"T5"},"url":"https://news.com/","pageTitle":"N","createdAt":0,"lastActiveAt":0}],"folders":[{"id":{"rawValue":"F1"},"title":"Docs","isCollapsed":false,"children":[{"split":{"rawValue":"SP"}}],"createdAt":0}],"splits":[{"id":{"rawValue":"SP"},"tabIDs":[{"rawValue":"T2"},{"rawValue":"T3"}],"orientation":"horizontal","ratios":[0.5,0.5]}],"favorites":[{"profileID":{"rawValue":"P"},"items":[{"tab":{"rawValue":"T4"}}]}],"spaces":[{"spaceID":{"rawValue":"S1"},"pinned":[{"tab":{"rawValue":"T1"}},{"folder":{"rawValue":"F1"}}],"today":[{"tab":{"rawValue":"T5"}}],"isPinnedCollapsed":false}],"archive":[],"archivePolicy":{},"archivedSpaces":[]}}"#))
        assert("circa: rawValue ids, pinned home pages, split panes in folders, Today, favourites",
               ci.spaces.first?.pinned == [t("https://gh.com/", "GH", "Code"), .folder(name: "Docs", rows: [t("https://l.com/"), t("https://r.com/")])]
                   && ci.spaces.first?.today == [t("https://news.com/", "N")] && fav(ci) == [u("https://fav.com/")])

        // A folder listing itself (twice) opens once instead of branching 2^32 times.
        let craLoop = cra(j(#"{"spaces":[{"id":"A","title":"L","pinnedContainerID":"C"}],"items":[{"id":"C","children":["X"],"data":{"container":{"_0":{"pinned":{"spaceID":"A"}}}}},{"id":"X","title":"Loop","children":["X","X","T"],"data":{"folder":{}}},{"id":"T","children":[],"data":{"tab":{"_0":{"url":"https://a.com/","savedURL":"https://a.com/"}}}}]}"#))
        assert("cra: a self-listing folder finishes", craLoop.spaces.first?.pinned.count == 1)
        let circaLoop = circa(j(#"{"organization":{"tabs":[{"id":{"rawValue":"T"},"url":"https://a.com/"}],"folders":[{"id":{"rawValue":"F"},"title":"Loop","children":[{"folder":{"rawValue":"F"}},{"folder":{"rawValue":"F"}},{"tab":{"rawValue":"T"}}]}],"spaces":[{"spaceID":{"rawValue":"S"},"pinned":[{"folder":{"rawValue":"F"}}]}]},"spaces":[{"id":{"rawValue":"S"},"name":"L"}]}"#))
        assert("circa: a self-listing folder finishes", circaLoop.spaces.first?.pinned.count == 1)

        // Yalqen
        let y = yalqen(workspaces: j(#"[{"id":"w1","name":"Work","icon":"💼","savedAt":2,"window":{"activeTabId":null,"tabs":[]}}]"#),
                       tabs: j(#"{"version":2,"windows":[{"activeTabId":"a","tabs":[{"id":"a","url":"https://gh.com/x","title":"GH","faviconUrl":null,"pinnedUrl":"https://gh.com/","group":"Inner","history":null},{"id":"b","url":"https://news.com/","title":"N","faviconUrl":null,"group":"Read","space":"w1","history":null}],"groupParents":{"Inner":"Outer"},"spaceGroups":{"w1":{}}}]}"#),
                       favorites: j(#"[{"url":"https://fav.com/","title":"F","faviconUrl":null}]"#))
        assert("yalqen: default Space first; pinnedUrl tabs pinned in nested groups; others Today",
               y.spaces.map(\.title) == ["Personal", "Work"]
                   && y.spaces.first?.pinned == [.folder(name: "Outer", rows: [.folder(name: "Inner", rows: [t("https://gh.com/", "GH")])])]
                   && y.spaces.last?.today == [.folder(name: "Read", rows: [t("https://news.com/", "N")])] && fav(y) == [u("https://fav.com/")])
        let yh = yalqenHistory(j(#"[{"id":"x","url":"https://a.com/","title":"A","visitedAt":1700000000000}]"#))
        let yb = yalqenBookmarks(j(#"{"version":2,"folders":[{"id":"f","title":"Dev","createdAt":1,"parentId":null},{"id":"g","title":"Sub","createdAt":1,"parentId":"f"}],"bookmarks":[{"id":"b","title":"Swift","url":"https://swift.org/","folderId":"g","createdAt":1700000000000}]}"#))
        assert("yalqen: history and bookmarks in milliseconds, folder paths",
               yh.first?.at.timeIntervalSince1970 == 1_700_000_000 && yb.first?.folder == "Dev / Sub"
                   && yb.first?.at?.timeIntervalSince1970 == 1_700_000_000)

        // ilo
        let il = ilo(j(#"{"favorites":[{"history":[],"current":0,"pinned_url":"https://fav.com/"}],"spaces":[{"name":"Home","id":"s1","color":16711680,"icon":"🏠","pinned":[{"folder":"Docs","open":true,"id":"f1"},{"history":[],"current":0,"pinned_url":"https://docs.com/","parent":"f1","id":"t1"},{"history":[],"current":0,"pinned_url":"https://gh.com/","name":"Code","id":"t2"},{"history":[],"current":0,"id":"t3"}],"today":[],"shown":0}],"windows":[],"archive":[]}"#))
        assert("ilo: pinned_url rows in folders, colour, favourites",
               il.spaces.first?.pinned == [.folder(name: "Docs", rows: [t("https://docs.com/")]), t("https://gh.com/", "", "Code")]
                   && il.spaces.first?.themeHex == "#FF0000" && fav(il) == [u("https://fav.com/")])

        // Hostile input: wrong types everywhere, cycles, deep nesting.
        let junk: [Any?] = [nil, 1, "x", [1, "a"] as [Any],
                            ["spaces": 5, "tabs": ["a"], "organization": [1], "sidebar": ["spaces": [["pinned": 3]]]] as [String: Any]]
        var survived = true
        for any in junk {
            survived = survived && search(spaces: any, pins: any, folders: any, sessions: ["x": any as Any]).spaces.count <= 1
            _ = (zigzag(library: any, session: any), magnetite(any), compass(order: any, files: [any as Any]), bay(any),
                 airc([("space", any as Any)]), crest(any), cra(any), circa(any), yalqen(workspaces: any, tabs: any, favorites: any),
                 ilo(any), searchHistory(any), crestHistory(any), yalqenHistory(any), yalqenBookmarks(any), searchBookmarks(any))
        }
        assert("all: hostile input reads as nothing", survived)
        var cycle = Tree([("a", "A", "b"), ("b", "B", "a")])
        cycle.add(t("https://c.com/"), in: "a")
        assert("all: a folder cycle still places the row once", urls(cycle.rows()) == [u("https://c.com/")])
        var deep: Any = [["type": "tab", "url": "https://deep.com/"]]
        for _ in 0..<200 { deep = [["type": "folder", "title": "F", "children": deep] as [String: Any]] }
        assert("all: deep folder nesting is cut off, not recursed without end",
               compass(order: nil, files: [["version": 1, "pinned": deep] as [String: Any]]).spaces.count == 1)
        let huge = bay(j(#"{"spaces":{"a":{"name":"A","theme":{"colors":[1e308]}}},"tabs":[{"id":"t","spaceId":"a","url":"https://x.com/","title":"X","pinned":"yes"}]}"#))
        let badDates = searchHistory(j(#"[{"url":"https://a.com/","last":1e308},{"url":"https://b.com/","last":-1e308}]"#))
        assert("all: odd numbers and dates are dropped, not trapped on", huge.spaces.first?.today.count == 1 && badDates.isEmpty)
        return out
    }
}
