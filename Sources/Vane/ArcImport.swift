import AppKit
import CommonCrypto
import CryptoKit
import Foundation
import SQLite3
import SwiftUI
import WebKit

// MARK: - What Arc writes down

/// One row of an Arc space's sidebar: a tab, split view, or folder holding more rows.
///
/// Arc's own file is a flat `items` array where every row names its parent and every parent
/// lists its children in order; this is that array walked back into the tree it describes,
/// which is the only shape the folder half of the import can be written against. Only
/// `http(s)` tabs survive the walk — see `ArcSidebar.rows`.
enum ArcRow: Equatable, Sendable {
    /// Cached page title and user rename are distinct: only the latter stays fixed when
    /// a restored page changes its title or navigates elsewhere.
    case tab(url: URL, title: String, customName: String? = nil)
    struct Pane: Equatable, Sendable {
        var url: URL
        var title: String
        var customName: String? = nil
    }
    case split(panes: [Pane], vertical: Bool, weights: [Double], active: Int)
    /// `live` is Arc's one automatic folder — its "Pull Requests" — carried as the
    /// `LiveSource` Vane fills the same folder from. nil for every folder somebody put rows
    /// in by hand, which is why it has a default: an ordinary folder is still written
    /// `.folder(name:rows:)` and reads as one.
    indirect case folder(name: String, rows: [ArcRow], live: LiveSource? = nil)
}

/// One Arc Space, as `StorableSidebar.json` describes it: which profile it belongs to, the
/// colour it is washed in, its Pinned section and its Today tabs.
///
/// `profileDirectory` is the *directory basename* under `User Data` ("Default", "Profile 1"),
/// not a display name: it is the only thing that joins a space to the Login Data, Cookies and
/// History files it was browsing with. The display name comes from `ArcProfiles`.
struct ArcSpace: Equatable, Sendable {
    let id: String
    let title: String
    let profileDirectory: String
    /// The space's look, or nil for a space that never had one set.
    let theme: ImportedTheme?
    var themeHex: String? { theme?.colors.first?.hex }
    let pinned: [ArcRow]
    let today: [ArcRow]
    var hasSplitViews = false
    var icon: String? = nil
}

/// A space's look as the other browser kept it: its colours (up to the three Vane draws),
/// and Vane's intensity (`Space.tint`), grain and light/dark wherever the browser has the same
/// control. Light/dark stands alone — a browser that keeps only that brings only that.
struct ImportedTheme: Equatable, Sendable {
    var colors: [ThemeColor]
    var appearance: String?
    var tint: Double?
    var grain: Double?
    var harmony: ThemeHarmony?

    init?(colors: [ThemeColor?] = [], appearance: String? = nil, tint: Double? = nil, grain: Double? = nil,
          harmony: String? = nil) {
        func unit(_ v: Double?) -> Double? { v.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } }
        self.colors = Array(colors.compactMap { $0 }.filter(\.isValid).prefix(Spaces.maxThemeColors))
        self.appearance = appearance.map { $0.lowercased() }.flatMap { ["light", "dark"].contains($0) ? $0 : nil }
        // Intensity and grain only mean something over a colour; kept on a colourless space
        // they would surface later as an odd starting point in the theme editor.
        self.tint = self.colors.isEmpty ? nil : unit(tint)
        self.grain = self.colors.isEmpty ? nil : unit(grain)
        self.harmony = self.colors.count > 1 ? harmony.flatMap(ThemeHarmony.init(rawValue:)) : nil
        if self.colors.isEmpty && self.appearance == nil && self.tint == nil && self.grain == nil { return nil }
    }

    /// Hex strings, `#RRGGBB` or `RRGGBB` (an `AA` on the end is ignored); the rest dropped.
    init?(hex: [Any?], appearance: String? = nil, tint: Double? = nil, grain: Double? = nil) {
        self.init(colors: hex.map { any -> ThemeColor? in
            guard var s = any as? String else { return nil }
            if s.hasPrefix("#") { s.removeFirst() }
            guard s.count == 6 || s.count == 8, s.allSatisfy(\.isHexDigit) else { return nil }
            return ThemeColor(hex: "#" + s.prefix(6))
        }, appearance: appearance, tint: tint, grain: grain)
    }

    /// `0xRRGGBB` packed into an integer, as ilo and Chromium (`SkColor`, alpha on top) keep it.
    static func packed(_ value: Int) -> ThemeColor? {
        ThemeColor(sRGB: Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255,
                   Double(value & 0xFF) / 255)
    }

    func apply(to space: inout Space) {
        if !colors.isEmpty { Spaces.setPalette(colors, on: &space, harmony: harmony) }
        if let appearance { space.appearance = appearance }
        if let tint { space.tint = tint }
        if let grain { space.grain = grain }
    }
}

/// Everything Vane wants out of `StorableSidebar.json`: the spaces, and each profile's
/// favourites row.
///
/// Pure — it takes `Data` and nothing else — so the whole parse is provable from a JSON
/// literal in `check()`, with no Arc installed and no panel to drive.
struct ArcSidebar: Equatable, Sendable {
    var spaces: [ArcSpace] = []
    /// Favourites by Arc profile directory basename. Flat: Arc's favourites row is a strip of
    /// icons and Vane's grid is a grid, so a folder that somehow got in there gives up its
    /// tabs rather than becoming a folder nothing could draw.
    var favourites: [String: [URL]] = [:]
    var warnings = Warnings()

    struct Warnings: Equatable, Sendable {
        var flattenedSplits = 0
        var skippedRowTypes: [String: Int] = [:]

        var messages: [String] {
            var messages: [String] = []
            if flattenedSplits > 0 {
                messages.append("\(flattenedSplits) Arc split view\(flattenedSplits == 1 ? "" : "s") could not be represented; available pages were kept as ordinary tabs in order.")
            }
            for (type, count) in skippedRowTypes.sorted(by: { $0.key < $1.key }) {
                messages.append("\(count) unsupported or damaged Arc sidebar row\(count == 1 ? "" : "s") (\(type)) \(count == 1 ? "was" : "were") skipped; available children were kept.")
            }
            return messages
        }
    }

    /// Arc writes its dictionaries as flat, alternating `[id, object, id, object]` arrays
    /// rather than as JSON objects — `spaces`, `items` and `topAppsContainerIDs` all have
    /// that shape. Reading the objects and ignoring the keys beside them is safe because
    /// every object repeats its own `id` inside itself.
    private static func objects(_ any: Any?) -> [[String: Any]] {
        (any as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    /// The same alternating shape, read as the pairs it actually is. Used for
    /// `containerIDs` (`["unpinned", <id>, "pinned", <id>]`) and for `topAppsContainerIDs`
    /// (profile descriptor, then container id).
    ///
    /// Everything here looks a container up by its label and never by its index. Defensive:
    /// this Mac's file writes `unpinned` first on all three of its spaces, but the same
    /// object also carries a structured `newContainerIDs` variant this parser does not read,
    /// so the flat list is a compatibility spelling and not a promise about order.
    private static func pairs(_ any: Any?) -> [(Any, Any)] {
        let list = any as? [Any] ?? []
        return stride(from: 0, to: list.count - 1, by: 2).map { (list[$0], list[$0 + 1]) }
    }

    /// Arc names a profile either `{"default": true}` or
    /// `{"custom": {"_0": {"directoryBasename": "Profile 1", …}}}`. Both spellings appear in
    /// a space's `profile` and in `topAppsContainerIDs`, so there is one reader for them.
    static func profileDirectory(_ any: Any?) -> String? {
        guard let d = any as? [String: Any] else { return nil }
        if d["default"] != nil { return "Default" }
        guard let custom = (d["custom"] as? [String: Any])?["_0"] as? [String: Any],
              let dir = custom["directoryBasename"] as? String, !dir.isEmpty else { return nil }
        return dir
    }

    /// Arc keeps colour channels as extended-sRGB doubles, which can sit outside 0…1 for a
    /// colour outside the gamut; Vane's themes are plain hex, so they are clamped on the way
    /// in rather than wrapping round into a colour nobody picked.
    static func hex(red: Double, green: Double, blue: Double) -> String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    /// A space's look. Arc's `windowTheme` keeps the colours the user picked under
    /// `background.single._0.style.color._0` — `blendedSingleColor.color` for one colour,
    /// `blendedGradient.baseColors` for two or three — beside its intensity and grain
    /// (`modifiers.intensityFactor`/`noiseFactor`, the same 0…1 controls as Vane's, with the
    /// same 0.8 intensity default) and whether the space draws light or dark
    /// (`contentOverBackgroundAppearance`). `primaryColorPalette.midTone` is only a derived
    /// middle tone — a near-black space has a mid-green one — so it is the fallback for a
    /// theme style this does not know.
    static func theme(_ customInfo: Any?) -> ImportedTheme? {
        typealias D = [String: Any]
        guard let info = customInfo as? D, let theme = info["windowTheme"] as? D else { return nil }
        func color(_ any: Any?) -> ThemeColor? {
            guard let c = any as? D, let r = (c["red"] as? NSNumber)?.doubleValue,
                  let g = (c["green"] as? NSNumber)?.doubleValue, let b = (c["blue"] as? NSNumber)?.doubleValue,
                  (c["alpha"] as? NSNumber)?.doubleValue ?? 1 > 0 else { return nil }
            return ThemeColor(sRGB: r, g, b)
        }
        let single = ((theme["background"] as? D)?["single"] as? D)?["_0"] as? D
        let style = (((single?["style"] as? D)?["color"] as? D)?["_0"] as? D) ?? [:]
        let gradient = (style["blendedGradient"] as? D)?["_0"] as? D
        let solid = (style["blendedSingleColor"] as? D)?["_0"] as? D
        var colors = (gradient?["baseColors"] as? [Any] ?? []).map(color) + [color(solid?["color"])]
        if !colors.contains(where: { $0 != nil }) {
            colors = [color((theme["primaryColorPalette"] as? D)?["midTone"])]
        }
        let modifiers = (gradient ?? solid)?["modifiers"] as? D
        let overlay = modifiers?["overlay"] as? String
        return ImportedTheme(colors: colors, appearance: single?["contentOverBackgroundAppearance"] as? String,
                             tint: (modifiers?["intensityFactor"] as? NSNumber)?.doubleValue,
                             grain: overlay == nil || overlay == "grain" ? (modifiers?["noiseFactor"] as? NSNumber)?.doubleValue : nil,
                             harmony: ((gradient?["wheel"] as? D)?.keys.first))
    }

    /// Preserve Arc emoji before considering its built-in symbol spelling.
    static func spaceIcon(_ customInfo: Any?) -> String? {
        guard let info = customInfo as? [String: Any],
              let type = info["iconType"] as? [String: Any] else { return nil }
        if let text = type["emoji_v2"] as? String, let emoji = Spaces.emojiIcon(text) { return emoji }
        if let number = type["emoji"] as? Int, number >= 0,
           let scalar = UnicodeScalar(number), let emoji = Spaces.emojiIcon(String(scalar)) { return emoji }
        guard let symbol = type["icon"] as? String else { return nil }
        let aliases = ["briefcase": "briefcase", "game": "gamecontroller", "headphones": "headphones",
                       "computer": "desktopcomputer", "code": "chevron.left.forwardslash.chevron.right"]
        if Spaces.icons.contains(symbol) { return symbol }
        return aliases[symbol]
    }

    /// Arc's automatic folder, as the `LiveSource` Vane keeps the same folder filled from.
    ///
    /// Arc writes `data.list.automaticLiveFolderData.dataSource.github` and leaves the object
    /// under `github` empty — it has no query and no repository to carry, because Arc's live
    /// folder asks nothing: it is the pull requests you and your team have between you. That
    /// is `LiveFolders.defaultQuery` exactly (`involves:@me`, every repository the account can
    /// see), so the mapping is one for one. A `repository` Arc may start writing is the one
    /// field Vane's query has a place for and is taken when it is there; a data source that is
    /// not `github` is one Vane cannot fill, and that folder comes across as the ordinary
    /// folder it looks like.
    static func liveSource(_ list: Any?) -> LiveSource? {
        guard let list = list as? [String: Any],
              let auto = list["automaticLiveFolderData"] as? [String: Any],
              let source = auto["dataSource"] as? [String: Any],
              let github = source["github"] as? [String: Any] else { return nil }
        var query = LiveFolders.defaultQuery
        if let repo = github["repository"] as? String, !repo.isEmpty { query.repo = repo }
        return .github(query)
    }

    /// The rows of one container, in the order the parent lists its children.
    ///
    /// `seen` is a guard rail, not a fix for anything observed: `childrenIds` is a plain list
    /// of ids with nothing in the format stopping a parent appearing inside its own subtree,
    /// and a walk that met one would never return. No file read so far has one.
    /// `depth` stops at 32 like the other importers: a file nesting thousands of containers
    /// would otherwise overflow the scan thread's stack and end the app.
    private static func rows(of containerID: String, items: [String: [String: Any]],
                             seen: inout Set<String>, warnings: inout Warnings, depth: Int = 0) -> [ArcRow] {
        guard depth < 32 else {
            warnings.skippedRowTypes["nested too deep", default: 0] += 1
            return []
        }
        guard let container = items[containerID], seen.insert(containerID).inserted else { return [] }
        var out: [ArcRow] = []
        let children = container["childrenIds"] as? [Any] ?? []
        if container["childrenIds"] != nil, !(container["childrenIds"] is [Any]) {
            warnings.skippedRowTypes["invalid child list", default: 0] += 1
        }
        for child in children {
            guard let id = child as? String else {
                warnings.skippedRowTypes["invalid child reference", default: 0] += 1
                continue
            }
            guard !seen.contains(id) else { continue }
            guard let item = items[id] else {
                warnings.skippedRowTypes["missing item", default: 0] += 1
                continue
            }
            let data = item["data"] as? [String: Any] ?? [:]
            if let tab = data["tab"] as? [String: Any] {
                seen.insert(id)
                // Arc-only and local pages have no equivalent in this web-page importer.
                guard let raw = tab["savedURL"] as? String, let url = URL(string: raw),
                      url.scheme == "http" || url.scheme == "https", url.host?.isEmpty == false else { continue }
                let renamed = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                out.append(.tab(url: url, title: tab["savedTitle"] as? String ?? "", customName: renamed))
            } else if let list = data["list"] {
                let kids = rows(of: id, items: items, seen: &seen, warnings: &warnings, depth: depth + 1)
                let live = liveSource(list)
                guard !kids.isEmpty || live != nil else { continue }
                out.append(.folder(name: item["title"] as? String ?? "Folder", rows: kids, live: live))
            } else if data["splitView"] != nil {
                let kids = rows(of: id, items: items, seen: &seen, warnings: &warnings, depth: depth + 1)
                let childIDs = item["childrenIds"] as? [String] ?? []
                let panes = kids.compactMap { row -> ArcRow.Pane? in
                    if case .tab(let url, let title, let customName) = row {
                        return .init(url: url, title: title, customName: customName)
                    }
                    return nil
                }
                if let split = data["splitView"] as? [String: Any],
                   (2...Split.maxPanes).contains(childIDs.count), Set(childIDs).count == childIDs.count,
                   panes.count == childIDs.count, kids.count == panes.count,
                   let orientation = split["layoutOrientation"] as? String,
                   ["horizontal", "vertical"].contains(orientation),
                   let weights = split["itemWidthFactors"] as? [Double], weights.count == panes.count,
                   weights.allSatisfy({ $0.isFinite && $0 > 0 }), weights.reduce(0, +).isFinite,
                   let focus = split["focusItemID"] as? String, let active = childIDs.firstIndex(of: focus) {
                    out.append(.split(panes: panes, vertical: orientation == "vertical",
                                      weights: Split.normalised(weights), active: active))
                } else {
                    warnings.flattenedSplits += 1
                    out += flatten(kids).map { .tab(url: $0.url, title: $0.title, customName: $0.customName) }
                }
            } else {
                // Containers are transparent. A future row type gives up its children too,
                // and is counted so a format change can never look like a complete import.
                if data["itemContainer"] == nil {
                    warnings.skippedRowTypes[data.keys.sorted().joined(separator: ",").isEmpty
                        ? "unknown" : data.keys.sorted().joined(separator: ","), default: 0] += 1
                }
                out += rows(of: id, items: items, seen: &seen, warnings: &warnings, depth: depth + 1)
            }
        }
        return out
    }

    /// nil when the file is not a sidebar at all. An empty sidebar — no spaces, no
    /// favourites — is a valid answer and a different one: the file parsed and said nothing.
    static func parse(_ data: Data) -> ArcSidebar? {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sidebar = top["sidebar"] as? [String: Any],
              let containers = sidebar["containers"] as? [Any] else { return nil }
        // One of the containers is `{"global": {}}` and holds nothing; the other holds
        // everything. Picking by content rather than by index, because which is which is
        // Arc's business.
        guard let box = containers.compactMap({ $0 as? [String: Any] })
            .first(where: { $0["spaces"] != nil || $0["items"] != nil }) else { return nil }

        var items: [String: [String: Any]] = [:]
        for item in objects(box["items"]) {
            guard let id = item["id"] as? String else { continue }
            items[id] = item
        }

        var out = ArcSidebar()
        for space in objects(box["spaces"]) {
            guard let id = space["id"] as? String,
                  let directory = profileDirectory(space["profile"]) else { continue }
            var containerID: [String: String] = [:]
            for (label, value) in pairs(space["containerIDs"]) {
                guard let label = label as? String, let value = value as? String else { continue }
                containerID[label] = value
            }
            // One `seen` per space: the two sections of one space cannot share a row, and a
            // row that somehow appears in both should be drawn once.
            var seen = Set<String>()
            let pinned = containerID["pinned"].map { rows(of: $0, items: items, seen: &seen, warnings: &out.warnings) } ?? []
            let today = containerID["unpinned"].map { rows(of: $0, items: items, seen: &seen, warnings: &out.warnings) } ?? []
            out.spaces.append(ArcSpace(id: id,
                                       title: (space["title"] as? String) ?? "Space",
                                       profileDirectory: directory,
                                       theme: theme(space["customInfo"]),
                                       pinned: pinned, today: today,
                                       hasSplitViews: seen.contains { id in
                                           (items[id]?["data"] as? [String: Any])?["splitView"] != nil
                                       }, icon: spaceIcon(space["customInfo"])))
        }

        for (descriptor, container) in pairs(box["topAppsContainerIDs"]) {
            guard let directory = profileDirectory(descriptor),
                  let container = container as? String else { continue }
            var seen = Set<String>()
            let urls = flatten(rows(of: container, items: items, seen: &seen, warnings: &out.warnings))
            guard !urls.isEmpty else { continue }
            out.favourites[directory, default: []] += urls.map(\.url)
        }
        return out
    }

    /// Every tab in a tree, in drawing order, folders given up. What the favourites row and
    /// the Space's flat url lists are made of — the folders themselves travel separately, in
    /// a `Pins`.
    static func flatten(_ rows: [ArcRow]) -> [ArcRow.Pane] {
        rows.flatMap { row -> [ArcRow.Pane] in
            switch row {
            case .tab(let url, let title, let customName): [.init(url: url, title: title, customName: customName)]
            case .folder(_, let kids, _): flatten(kids)
            case .split(let panes, _, _, _): panes
            }
        }
    }
}

/// One Arc profile directory and the name Arc shows for it.
struct ArcProfile: Equatable, Sendable {
    /// The directory basename under `User Data`: "Default", "Profile 1", …
    let directory: String
    let name: String
}

/// `User Data/Local State` — Chromium's own profile list, which Arc keeps up to date even
/// though it draws profile names from its own store.
enum ArcProfiles {
    /// Arc never renames `Default`, so its `name` is Chromium's placeholder ("Your Chromium"
    /// on this Mac) rather than anything a user chose. The importer maps `Default` onto
    /// Vane's default profile by identity and never by name, so that placeholder is carried
    /// but never used to name anything.
    ///
    /// Sorted, with `Default` first: a dictionary has no order and the import's profile→space
    /// pass must run the same way twice.
    static func parse(_ data: Data) -> [ArcProfile] {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cache = (top["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
        else { return [] }
        return cache.compactMap { directory, value -> ArcProfile? in
            guard let info = value as? [String: Any] else { return nil }
            let name = (info["name"] as? String) ?? ""
            return ArcProfile(directory: directory, name: name.isEmpty ? directory : name)
        }
        .sorted { a, b in
            if (a.directory == "Default") != (b.directory == "Default") { return a.directory == "Default" }
            return a.directory < b.directory
        }
    }
}

// MARK: - Chromium's at-rest encryption

// MARK: - The import itself

/// Bring a whole Arc installation into Vane: its profiles, its spaces with their themes,
/// pinned rows, folders and Today tabs, each profile's favourites, its saved logins, its
/// logged-in sessions, and its history and bookmarks.
///
/// ponytail: one enum, no protocol, no per-thing importer object. Every step is a function
/// that takes what it read and calls the API that already exists for that thing —
/// `ProfileManager.createSpace`, `Passwords.save`, `WKHTTPCookieStore.setCookie`,
/// `BrowserImport.importAll`. The only new *concept* in the file is Arc's on-disk shape.
enum ArcImport {

    /// Chromium's microseconds since 1601-01-01 UTC, the Windows FILETIME epoch.
    ///
    /// nil for zero, which is what a session cookie's `expires_utc` holds — and an
    /// `HTTPCookie` with no expiry *is* a session cookie, so the nil travels all the way
    /// through rather than being turned into a date in 1601 that expires the cookie on
    /// arrival. `BrowserImport.chromiumTime` is the same arithmetic without the nil; it is
    /// reading `last_visit_time`, where zero is already filtered out in SQL.
    static func chromeTime(_ micros: Int64) -> Date? {
        guard micros > 0 else { return nil }
        return BrowserImport.chromiumTime(micros)
    }

    /// An Arc space's Pinned section, as the three things Vane writes it down as: the folder
    /// shape, the flat url list the shape orders, and the titles to park under each url.
    ///
    /// The shape names its rows by url, which is exactly what `TabStore.saveShape` writes and
    /// what `restorePins` reads back — so a Space built here comes up through the ordinary
    /// restore path with no import-shaped code anywhere near it.
    ///
    /// Pure, so `selfcheck --pure` can prove the whole tree-to-flat translation with no
    /// window, no defaults and no Space on disk.
    static func shape(_ rows: [ArcRow]) -> (pins: Pins, urls: [URL], titles: [String: String]) {
        var pins = Pins()
        var urls: [URL] = []
        var titles: [String: String] = [:]

        func walk(_ rows: [ArcRow], parent: UUID?, depth: Int) {
            for row in rows {
                switch row {
                case .tab(let url, let title, let customName):
                    pins.entries.append(Pins.Entry(row: .tab(url.absoluteString), parent: parent))
                    urls.append(url)
                    // Two rows on the same page are one key in the sidecar, exactly as they
                    // are for a Space Vane wrote itself; the first title wins rather than the
                    // last, so the page keeps the name of the row drawn first.
                    let label = customName ?? title
                    if !label.isEmpty, titles[url.absoluteString] == nil {
                        titles[url.absoluteString] = label
                    }
                case .split(let panes, _, _, _):
                    walk(panes.map { .tab(url: $0.url, title: $0.title, customName: $0.customName) }, parent: parent, depth: depth)
                case .folder(let name, let kids, let live):
                    // Arc nests as deep as it likes and Vane's sidebar stops at
                    // `Pins.maxDepth`. A folder past that gives up its rows to the folder it
                    // is in rather than being dropped: losing a name is a cosmetic loss,
                    // losing the tabs is not.
                    guard depth <= Pins.maxDepth else {
                        walk(kids, parent: parent, depth: depth)
                        continue
                    }
                    var folder = Folder(name: name)
                    // A live folder is an ordinary folder with a source on it — the same
                    // field `newLiveFolder` sets — so it comes up live through the ordinary
                    // restore and fills itself on the Space's next refresh.
                    folder.live = live
                    pins.entries.append(Pins.Entry(row: .folder(folder), parent: parent))
                    walk(kids, parent: folder.id, depth: depth + 1)
                }
            }
        }
        walk(rows, parent: nil, depth: 0)
        return (pins, urls, titles)
    }

    /// Identity-based persistence is required for split panes, including two on the same
    /// URL. Space restoration already consumes this layout without opening any pages.
    static func layout(pinned: [ArcRow], today: [ArcRow]) -> SpaceLayout {
        var layout = SpaceLayout(tabs: [], pins: Pins(), today: Pins(), splits: [], selected: nil)
        func section(_ rows: [ArcRow], kind: TabKind) -> Pins {
            var shape = Pins()
            @discardableResult
            func page(_ url: URL, _ title: String, customName: String?, parent: UUID?) -> UUID {
                let id = UUID()
                layout.tabs.append(.init(id: id, url: url, kind: kind, title: title,
                                         customName: customName,
                                         home: kind == .pinned ? url : nil))
                shape.entries.append(.init(row: .tab(id.uuidString), parent: parent))
                return id
            }
            func walk(_ rows: [ArcRow], parent: UUID?, depth: Int) {
                for row in rows {
                    switch row {
                    case .tab(let url, let title, let customName): page(url, title, customName: customName, parent: parent)
                    case .split(let panes, let vertical, let weights, let active):
                        let ids = panes.map { page($0.url, $0.title, customName: $0.customName, parent: parent) }
                        layout.splits.append(.init(urls: panes.map { $0.url.absoluteString }, vertical: vertical,
                                                   active: active, ids: ids.map(\.uuidString), weights: weights))
                    case .folder(let name, let kids, let live):
                        guard depth <= Pins.maxDepth else {
                            walk(kids, parent: parent, depth: depth)
                            continue
                        }
                        var folder = Folder(name: name)
                        folder.live = live
                        shape.entries.append(.init(row: .folder(folder), parent: parent))
                        walk(kids, parent: folder.id, depth: depth + 1)
                    }
                }
            }
            walk(rows, parent: nil, depth: 0)
            return shape
        }
        layout.pins = section(pinned, kind: .pinned)
        layout.today = section(today, kind: .today)
        // Selecting a lead pane also changes its split's focus. Land on the saved active
        // pane instead, or ordinary cold restoration would immediately overwrite it.
        if let landing = layout.tabs.first(where: { $0.kind == .today }) ?? layout.tabs.first {
            if let split = layout.splits.first(where: { $0.ids?.contains(landing.id.uuidString) == true }),
               let ids = split.ids, ids.indices.contains(split.active) {
                layout.selected = UUID(uuidString: ids[split.active])
            } else { layout.selected = landing.id }
        }
        return layout
    }

    /// Cached titles belong in the sidecar; a user rename belongs only in layout metadata.
    /// Duplicate URL occurrences share one sidecar slot, with the first cached title kept.
    static func parkedTitles(in layout: SpaceLayout) -> [String: Parked] {
        var parked: [String: Parked] = [:]
        for page in layout.tabs where !page.title.isEmpty && parked[page.savedURL.absoluteString] == nil {
            parked[page.savedURL.absoluteString] = Parked(title: page.title)
        }
        return parked
    }

    // MARK: What is on disk

    /// One Arc profile directory, with the rows that need the Safe Storage key already read
    /// but not yet decrypted. Read once, before the summary alert, so the counts the user is
    /// asked to approve are the real ones rather than an estimate.
    struct Vault: Sendable {
        let directory: String
        let path: URL
        struct Login: Sendable {
            let origin: String, account: String, value: Data
            var blocked = false
            var scheme = 0
        }
        typealias Cookie = ChromiumCookies.Row
        var logins: [Login] = []
        var cookies: [Cookie] = []
        var cookieVersion: Int?
        /// Files Arc still has that would not open. Zero cookies and "Vane could not read
        /// your cookies" are different answers, and the second one used to be reported as
        /// the first because the read was a `try?`.
        var unreadable = 0
    }

    /// One vault with its sealed rows opened. What is left is ordinary strings, so every
    /// decision that needs Vane — which profile already has this login, which data store a
    /// cookie belongs in — is made on the main actor from these and the AES is not.
    struct Opened: Sendable {
        var logins: [(origin: PasswordOrigin, account: String, password: String)] = []
        var cookies: [HTTPCookie] = []
        var cookiesSkipped = 0
        /// Rows Vane will not save and nothing was lost by not saving: Chromium writes a site
        /// you told it never to save with a separate blocklist flag, and an unsupported
        /// origin names no credential Vane can fill. Counted apart from the ones already here, which they
        /// used to inflate.
        var skipped = 0
        /// Rows the key would not open. All of them, with a key in hand, is the wrong key.
        var locked = 0
    }

    /// Everything one Arc installation has to say, read and parsed, before anything is
    /// written into Vane.
    struct Scan: Sendable {
        let root: URL
        let sidebar: ArcSidebar
        let profiles: [ArcProfile]
        /// Every Arc profile directory that gets a Vane profile — including one whose folder
        /// under `User Data` is gone, which `vaults` by definition has no entry for.
        var directories: [String] = []
        var vaults: [String: Vault] = [:]
        var routing: ArcLinkRouting? = nil
        var routingUnavailable = false
        /// Onboarding confirms these exact library snapshots along with the sidebar.
        /// nil preserves the menu import's ordinary read-at-commit behavior.
        var reviewedLibrary: [String: BrowserImport.Source]? = nil

        /// Arc's `User Data`, where the Chromium half of the installation lives.
        var userData: URL { root.appendingPathComponent("User Data") }
        var requiresKey: Bool { passwordCount > 0 || cookieCount > 0 }
        var passwordCount: Int { vaults.values.reduce(0) { $0 + $1.logins.filter { !$0.blocked && !$0.value.isEmpty }.count } }
        var cookieCount: Int { vaults.values.reduce(0) { $0 + $1.cookies.count } }
        var pinnedCount: Int { sidebar.spaces.reduce(0) { $0 + ArcSidebar.flatten($1.pinned).count } }
    }

    /// What the import managed to do, for the toast at the end — and what it did not, which
    /// is the half a summary of successes alone cannot say.
    struct Counts: Sendable {
        var profiles = 0, spaces = 0, spacesSkipped = 0
        var favourites = 0, liveFolders = 0
        var passwords = 0, passwordsAlready = 0, passwordsSkipped = 0
        var cookies = 0, cookiesSkipped = 0, cookiesFailed = 0, history = 0, bookmarks = 0
        var historyImportFailures: [String] = []
        var sidebarWarnings = ArcSidebar.Warnings()
        var routingRules = 0, routingRulesSkipped = 0, routingRulesAlready = 0
        var routingDefault: String? = nil
        var routingUnavailable = false, routingDefaultUnsupported = false
        /// Rows the Safe Storage key would not open, of either kind.
        var locked = 0
        /// Rows that came out in the clear and the keychain would not take.
        var refused = 0
        /// Source data files that could not be read; not necessarily a privacy denial.
        var unreadable = 0
        /// True when the keychain would not give up Arc's key, so the two things that need
        /// it were skipped wholesale rather than one row at a time.
        var noKey = false

        /// A key was read and not one of the rows sealed with it came out. That is a key for
        /// another browser, or an Arc that has re-keyed since — and "0 passwords" on its own
        /// reads as "Arc had none", which is the opposite of what happened.
        var wrongKey: Bool {
            !noKey && locked > 0 && refused == 0 && passwords == 0 && passwordsAlready == 0
                && cookies == 0 && cookiesSkipped == 0 && cookiesFailed == 0
        }
    }

    nonisolated private static func text(_ st: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
    }

    nonisolated private static func blob(_ st: OpaquePointer, _ col: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(st, col) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(st, col)))
    }

    /// Read one Arc profile directory's encrypted rows using consistent SQLite snapshots
    /// (see `BrowserImport.query`), so Arc can stay open the whole time, which is the
    /// difference between an import the user can run now and one that starts with "quit Arc".
    ///
    /// A missing file leaves its list empty and takes nothing else with it: a profile with no
    /// saved logins is ordinary. A file that is *there* and will not open is counted, because
    /// a locked `Cookies` must not cost the user their spaces and must not be reported as an
    /// Arc that had no cookies either.
    ///
    /// `nonisolated`: this is a file copy and a `sqlite3_step` loop over a profile that can
    /// hold six figures of rows, and running it on the main actor froze the window between
    /// the panel and the summary alert. Nothing in it is UI.
    nonisolated static func read(vault directory: String, at path: URL) -> Vault {
        var vault = Vault(directory: directory, path: path)
        let loginFile = path.appendingPathComponent("Login Data")
        if FileManager.default.fileExists(atPath: loginFile.path) {
            do {
                try BrowserImport.snapshot(loginFile) { db in
                    var columns = Set<String>()
                    try BrowserImport.query(db: db, file: loginFile, sql: "PRAGMA table_info(logins)") {
                        columns.insert(text($0, 1))
                    }
                    // Updated credentials win even when their form row was created earlier.
                    // Older schemas have no modification timestamp; use creation time there.
                    let newest = columns.contains("date_password_modified")
                        ? "COALESCE(NULLIF(date_password_modified, 0), date_created)" : "date_created"
                    let scheme = columns.contains("scheme") ? "scheme" : "0"
                    var logins: [Vault.Login] = []
                    try BrowserImport.query(db: db, file: loginFile, sql: """
                        SELECT origin_url, username_value, password_value, blacklisted_by_user, \(scheme)
                        FROM logins ORDER BY \(newest) DESC, date_created DESC, rowid DESC
                        """) {
                        logins.append(.init(origin: text($0, 0), account: text($0, 1), value: blob($0, 2),
                                            blocked: sqlite3_column_int($0, 3) != 0,
                                            scheme: Int(sqlite3_column_int($0, 4))))
                    }
                    vault.logins = logins
                }
            } catch { vault.unreadable += 1 }
        }
        if ChromiumCookies.file(at: path) != nil {
            do {
                let snapshot = try ChromiumCookies.read(at: path)
                vault.cookieVersion = snapshot.version
                vault.cookies = snapshot.rows
            } catch { vault.unreadable += 1 }
        }
        return vault
    }

    /// Which Arc profile directories become Vane profiles: the ones `Local State` lists and
    /// still have a folder, plus every one a space or a favourites row points at whether the
    /// folder is there or not.
    ///
    /// That second half is the whole rule. A profile Chromium's cache has forgotten still has
    /// a space pointing at it, and those tabs are worth more than the tidiness of ignoring
    /// it — the space comes across with no passwords, no cookies and no history, which is
    /// everything the missing folder held. The first half is what keeps the list honest the
    /// other way: a directory `Local State` remembers, whose folder is gone and which nothing
    /// in the sidebar refers to, is a profile Arc itself has nothing left for.
    ///
    /// Pure, over an `onDisk` answer rather than the filesystem, so both halves are provable.
    static func directories(in sidebar: ArcSidebar, listed: [ArcProfile],
                            onDisk: (String) -> Bool) -> [String] {
        var out = Set(listed.map(\.directory).filter(onDisk))
        out.formUnion(sidebar.spaces.map(\.profileDirectory))
        out.formUnion(sidebar.favourites.keys)
        return out.sorted()
    }

    /// Arc's folder, read into values. nil when the folder is not an Arc installation.
    ///
    /// JSON parsing and every SQLite snapshot stay on the worker, including large Arc
    /// sidebars. Only the completed immutable scan returns to the UI.
    @MainActor static func scan(_ root: URL) async -> Scan? {
        try? await checkedScan(root)
    }

    /// A missing sidebar is an ordinary library-only installation. A sidebar that
    /// exists but cannot be read must be disclosed before importing the library.
    @MainActor static func checkedScan(_ root: URL) async throws -> Scan? {
        try await Task.detached(priority: .userInitiated) { () throws -> Scan? in
            let file = root.appendingPathComponent("StorableSidebar.json")
            let data: Data
            do { data = try Data(contentsOf: file) }
            catch {
                let failure = error as NSError
                if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError { return nil }
                throw BrowserImport.Failure("Arc Spaces and tabs couldn’t be read from StorableSidebar.json.",
                    kind: BrowserImport.accessDenied(error) ? .accessDenied : .unavailable)
            }
            guard let sidebar = ArcSidebar.parse(data) else {
                throw BrowserImport.Failure("Arc’s StorableSidebar.json couldn’t be understood. Spaces and tabs weren’t included.")
            }
            let userData = root.appendingPathComponent("User Data")
            let listed = (try? Data(contentsOf: userData.appendingPathComponent("Local State")))
                .map(ArcProfiles.parse) ?? []
            let directories = directories(in: sidebar, listed: listed) {
                FileManager.default.fileExists(atPath: userData.appendingPathComponent($0).path)
            }
            var scan = Scan(root: root, sidebar: sidebar, profiles: listed, directories: directories)
            let routingFile = root.appendingPathComponent("StorableLinkRouting.json")
            if FileManager.default.fileExists(atPath: routingFile.path) {
                scan.routing = (try? Data(contentsOf: routingFile)).flatMap(ArcLinkRouting.parse)
                scan.routingUnavailable = scan.routing == nil
            }
            for directory in directories {
                let path = userData.appendingPathComponent(directory)
                guard FileManager.default.fileExists(atPath: path.path) else { continue }
                scan.vaults[directory] = read(vault: directory, at: path)
            }
            return scan
        }.value
    }

    // MARK: The keychain

    /// Arc's Safe Storage secret, derived into the AES key every row below is sealed with.
    ///
    /// This is the one item Vane reads that is not its own, and macOS treats it as exactly
    /// that: the first read raises the "Vane wants to use your confidential information
    /// stored in Arc Safe Storage" panel, and the answer is remembered for this app.
    ///
    /// ponytail: no fallback and no retry. There is no second way to read a Chromium key —
    /// refuse the panel and the passwords and sessions are simply skipped, while the spaces,
    /// favourites, history and bookmarks still come across. Ceiling: an ad-hoc-signed build
    /// changes identity on every rebuild, so the remembered answer does not stick across a
    /// self-built Vane; a Developer ID build asks once and never again.
    nonisolated private static func safeStorageKey() -> Data? {
        ChromiumCookies.key(identity: ChromiumCookies.identity(browser: "Arc")!)
    }

    // MARK: Writing it into Vane

    /// The Vane profile an Arc profile directory becomes.
    ///
    /// `Default` is Vane's default profile by identity, never by name: Arc leaves Chromium's
    /// placeholder ("Your Chromium") in `Local State` for it, and matching on that would
    /// either rename the user's profile or make a second one beside it. Every other Arc
    /// profile is matched to a Vane profile of the same name, and created when there is none.
    ///
    /// Over `scan.directories`, not over the vaults: a directory whose folder is gone has no
    /// vault and still has a space, and is named by the title of that space when `Local State`
    /// has forgotten it too — otherwise the profile would be called "Profile 4".
    @MainActor static func profileIDs(for scan: Scan, counts: inout Counts) -> [String: UUID] {
        var byDirectory: [String: String] = [:]
        for p in scan.profiles { byDirectory[p.directory] = p.name }

        var out: [String: UUID] = [:]
        let profiles = ProfileManager.shared.profiles
        for directory in scan.directories {
            // …unless the user has deleted Vane's default profile, which is allowed. Then
            // Arc's default is a profile like any other, named as Arc names it — or
            // "Personal", the name Vane's own default is born with, when Arc only has
            // Chromium's placeholder for it.
            if directory == "Default" {
                if profiles.contains(where: { $0.id == ProfileManager.defaultID }) {
                    out[directory] = ProfileManager.defaultID
                    continue
                }
            }
            let name = directory == "Default"
                ? (byDirectory[directory].flatMap { $0 == "Your Chromium" || $0.isEmpty ? nil : $0 }
                   ?? "Personal")
                : (byDirectory[directory]
                   ?? scan.sidebar.spaces.first { $0.profileDirectory == directory }?.title
                   ?? directory)
            // Vane's default profile is born named "Personal", and Arc's `Default` already
            // owns it above. Matching another Arc profile by name onto it would merge two
            // Arc profiles' spaces into one, so only other Vane profiles can match by name.
            if let existing = profiles
                .first(where: { $0.id != ProfileManager.defaultID
                    && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                out[directory] = existing.id
            } else {
                out[directory] = ProfileManager.shared.create(name: name).id
                counts.profiles += 1
            }
        }
        return out
    }

    /// The empty Space a profile was born with, when it is named after the profile: no tabs, no
    /// folders, no split layout. Any window
    /// showing it saves first, and the emptiness check reads what is on disk after that, so
    /// unsaved tabs keep it from counting as a placeholder.
    @MainActor static func emptyPlaceholder(in profileID: UUID) -> UUID? {
        let manager = ProfileManager.shared
        guard let profile = manager.profiles.first(where: { $0.id == profileID }),
              let candidate = manager.spaces(for: profileID).first(where: { $0.name == profile.name })
        else { return nil }
        let showing = TabStore.all.filter { $0.profileID == profileID && $0.currentSpaceID == candidate.id }
        guard showing.allSatisfy({ $0.saveCurrentSpace() }),
              let placeholder = manager.spaces(for: profileID).first(where: { $0.id == candidate.id }),
              placeholder.tabURLs.isEmpty, (placeholder.pinnedTabURLs ?? []).isEmpty, placeholder.layout == nil,
              [TabKind.pinned, .today].allSatisfy({
                  TabStore.savedShape($0, space: placeholder.id, profileID: profileID)?.isEmpty ?? true })
        else { return nil }
        return placeholder.id
    }

    /// One Arc space, written down as a Vane Space: its theme, its Pinned rows with the
    /// folders around them, its Today tabs, and the titles all of those come up under.
    ///
    /// A space whose name the profile already has is skipped whole. That is what makes a
    /// second run safe: there is no field-by-field merge to get wrong, and a user who wants
    /// one space again can rename or delete the one they have.
    ///
    /// The new Space identity, or nil when skipped. Link rules only target Spaces actually
    /// imported by this run, never an unrelated Vane Space sharing the same display name.
    @MainActor private static func write(_ arc: ArcSpace, into profileID: UUID, ignoring placeholder: UUID? = nil,
                                         counts: inout Counts) async throws -> UUID? {
        guard !ProfileManager.shared.spaces(for: profileID)
            .contains(where: { $0.id != placeholder && $0.name.caseInsensitiveCompare(arc.title) == .orderedSame })
        else { counts.spacesSkipped += 1; return nil }

        let (pins, pinnedURLs, pinnedTitles) = shape(arc.pinned)
        // Today has a shape of its own on disk — a second key of exactly the same form, named
        // by url the same way (`TabStore.saveShape`) and read back by `adoptTodayShape`. So
        // Arc's Today folders survive rather than being flattened out of existence, which is
        // what `flatten` used to do to them.
        let (todayShape, todayURLs, todayTitles) = shape(arc.today)

        var space = ProfileManager.shared.createSpace(name: arc.title, in: profileID)
        space.icon = arc.icon ?? space.icon
        space.pinnedTabURLs = pinnedURLs
        space.tabURLs = todayURLs
        let workspace = layout(pinned: arc.pinned, today: arc.today)
        if arc.hasSplitViews || !workspace.splits.isEmpty { space.layout = workspace }
        arc.theme?.apply(to: &space)
        ProfileManager.shared.updateSpace(space)

        // The folders, beside the urls they order — the same keys `TabStore.saveShape` writes
        // and `restorePins`/`adoptTodayShape` read, so the Space comes up through the ordinary
        // restore path.
        func save(_ shape: Pins, _ kind: TabKind) {
            guard !shape.isEmpty, let data = try? JSONEncoder().encode(shape) else { return }
            UserDefaults.vane.set(data, forKey: TabStore.shapeKey(kind, space: space.id,
                                                                  profileID: profileID))
        }
        save(pins, .pinned)
        save(todayShape, .today)
        // Arc's live folder, kept. It is a `Folder` with a `LiveSource` on it exactly as
        // `newLiveFolder` leaves one, so the next refresh of that Space fills it — only
        // Pinned, because that is the section `LiveFolders` looks in.
        counts.liveFolders += pins.entries.filter { $0.folder?.live != nil }.count

        // And the names, in the sidecar, keyed by url exactly as `saveCurrentSpace` keys it.
        // Without this every restored row comes up named after its host — "github.com"
        // instead of the page Arc was showing.
        let parked = space.layout != nil ? parkedTitles(in: workspace)
            : pinnedTitles.merging(todayTitles, uniquingKeysWith: { a, _ in a }).mapValues { Parked(title: $0) }
        try await saveImportedTitles(parked, space: space.id, profileID: profileID, in: Store.directory)
        counts.spaces += 1
        return space.id
    }

    /// Accepted routing preferences merge after the user's existing rules, preserving their
    /// precedence. A valid Arc default is part of the same explicitly reviewed import.
    @MainActor static func importRouting(_ routing: ArcLinkRouting?, unavailable: Bool,
                                         spaceIDs: [String: UUID], counts: inout Counts) {
        counts.routingUnavailable = unavailable
        guard let routing else { return }
        let plan = routing.plan(existing: AirTraffic.rules, spaceIDs: spaceIDs)
        if plan.added > 0 { AirTraffic.rules = plan.rules }
        counts.routingRules += plan.added
        counts.routingRulesAlready += plan.already
        counts.routingRulesSkipped += plan.skipped
        counts.routingDefaultUnsupported = routing.unsupportedDefault
        if let target = routing.defaultTarget {
            UserDefaults.vane.set(target, forKey: LinkTarget.key)
            counts.routingDefault = target
        }
    }

    /// Arc titles share the ordered session lane. Awaiting durability leaves MainActor
    /// available even when an earlier profile's sidecar write is slow or blocked.
    @MainActor static func saveImportedTitles(_ parked: [String: Parked], space: UUID,
                                              profileID: UUID, in directory: URL) async throws {
        guard !parked.isEmpty else { return }
        guard await Suspension.SpaceState.saveAsync(parked, space: space, profileID: profileID, in: directory) else {
            refreshSpaces(afterImporting: [profileID])
            throw BrowserImport.Failure("The Arc Space was created, but its saved page titles could not be written. Check storage access and try again.")
        }
    }

    /// The profile's favourites grid, appended to rather than replaced: a user who has
    /// already set Vane up keeps what they put there, and a second run adds nothing.
    ///
    /// Capped at `Spaces.favouritesCap`, which is the same twelve tiles Arc draws and the
    /// same number `Spaces.favourites` would silently trim back to on the next read — so what
    /// the toast counts is what the grid will actually hold.
    @MainActor private static func write(favourites urls: [URL], into profileID: UUID,
                                         counts: inout Counts) {
        let key = TabStore.defaultsKey(.favourite, profileID)
        let have = (UserDefaults.vane.stringArray(forKey: key) ?? []).compactMap(URL.init(string:))
        // The profile's own rule for this list: what is there first, Arc's after, deduped on
        // the absolute string and capped at `Spaces.favouritesCap`. It has to be that rule —
        // `Spaces.favourites` trims the key back to the cap on the next read, so anything
        // past twelve written here would be counted in the toast and then quietly dropped.
        let merged = Spaces.mergedFavourites(existing: have, perSpace: [urls])
        let before = Set(have.map(\.absoluteString))
        let added = merged.filter { !before.contains($0.absoluteString) }
        guard !added.isEmpty else { return }
        counts.favourites += added.count
        UserDefaults.vane.set(merged.map(\.absoluteString), forKey: key)
        // The key on its own is not enough. Every open window rewrites this key wholesale
        // from its own strip on the next `savePins` or `saveCurrentSpace`, so a grid that only
        // reached disk is gone the first time the user pins a tab — and it was never on
        // screen in the meantime either. The tiles have to exist in the windows, which is the
        // same thing `LibraryWindow` does when it moves a row between Spaces.
        for store in TabStore.all
        where store.profileID == profileID && !store.isPrivate && !store.isLittle {
            store.restore(added, as: .favourite, parked: [:])
            // `restore` appends, and the strip is sorted by section: the new tiles are put
            // back at the end of the Favourites run rather than left below Today.
            store.normaliseSections()
        }
    }

    /// One vault's sealed rows, opened.
    ///
    /// `nonisolated`, and the only thing between `read` and the two `write`s that is: a vault
    /// with a couple of hundred logins and a few thousand cookies is that many CBC blocks and
    /// as many SHA-256s, and doing them on the main actor is the window not drawing between
    /// the alert and the first tile. The keychain read stays on the main actor and so does
    /// every write; what crosses is `Data` in and `String` out.
    ///
    /// No value is ever logged, and none is held anywhere but in the returned struct.
    nonisolated static func open(_ vault: Vault, key: Data) -> Opened {
        var out = Opened()
        for login in vault.logins {
            guard !login.blocked, login.scheme == 0, let url = URL(string: login.origin),
                  let origin = PasswordOrigin(url: url) else { out.skipped += 1; continue }
            // Empty usernames are valid. Chromium's separate flag identifies blocklist rows.
            guard !login.value.isEmpty else { out.skipped += 1; continue }
            guard let password = SafeStorage.decrypt(login.value, key: key), !password.isEmpty
            else { out.locked += 1; continue }
            out.logins.append((origin, login.account, password))
        }
        let cookies = ChromiumCookies.open(.init(version: vault.cookieVersion ?? -1, rows: vault.cookies), key: key)
        out.cookies = cookies.cookies
        out.cookiesSkipped = cookies.skipped
        out.locked += cookies.failed
        return out
    }

    /// Parse a real Set-Cookie header through Foundation's public API so HttpOnly survives.
    /// Reject ambiguous header characters and unsupported partitioning rather than weakening
    /// a session's scope. SameSite's Chromium values are -1 unset, 0 None, 1 Lax, 2 Strict.
    nonisolated static func cookie(_ row: Vault.Cookie, value: String) -> HTTPCookie? {
        ChromiumCookies.cookie(row, value: value)
    }

    /// Keep existing credentials and the first successfully saved row for each origin/account.
    /// The reader orders Arc's rows by last password modification (creation in old schemas),
    /// so duplicates have a deterministic winner.
    static func importLogins(_ logins: [(origin: PasswordOrigin, account: String, password: String)],
                             existing: Set<String>, counts: inout Counts,
                             save: (PasswordOrigin, String, String) -> Bool) {
        var already = existing
        for login in logins {
            let id = login.origin.key(account: login.account)
            guard !already.contains(id) else { counts.passwordsAlready += 1; continue }
            if save(login.origin, login.account, login.password) {
                already.insert(id)
                counts.passwords += 1
            } else { counts.refused += 1 }
        }
    }

    @MainActor private static func write(logins: [(origin: PasswordOrigin, account: String, password: String)],
                                         into profileID: UUID, counts: inout Counts) async throws {
        guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else {
            counts.refused += logins.count; return
        }
        let destination = Store.store(for: profileID)
        let result = try await Passwords.perform {
            var imported = Counts()
            guard !destination.isRetired else { imported.refused += logins.count; return imported }
            importLogins(logins, existing: Set(Passwords.all(profileID: profileID).map(\.id)), counts: &imported) {
                guard !destination.isRetired else { return false }
                return Passwords.save(origin: $0, account: $1, password: $2, profileID: profileID, replacingExisting: false)
            }
            return imported
        }
        counts.passwords += result.passwords
        counts.passwordsAlready += result.passwordsAlready
        counts.refused += result.refused
    }

    @MainActor static func publishCookiesAfterCredentials(
        _ credentials: @MainActor () async throws -> Void,
        publishCookies: @MainActor () async throws -> Int
    ) async throws -> Int {
        try await credentials()
        try Task.checkCancellation()
        return try await publishCookies()
    }

    /// The whole import, in the order the design calls for: profiles, then spaces, then
    /// favourites, then passwords, then sessions, then history and bookmarks.
    ///
    /// One profile throwing never stops the next: a locked `History` in Arc's work profile
    /// must not cost the user the personal profile's spaces.
    @MainActor static func apply(_ scan: Scan) async throws -> Counts {
        try await ImportOperations.run { admission in try await applyAccepted(scan, admission: admission) }
    }

    @MainActor private static func applyAccepted(_ scan: Scan, admission: ImportOperations.Admission) async throws -> Counts {
        var counts = Counts()
        counts.sidebarWarnings = scan.sidebar.warnings
        let ids = profileIDs(for: scan, counts: &counts)
        let key: Data?
        if scan.requiresKey {
            key = await Task.detached(priority: .userInitiated) { safeStorageKey() }.value
        } else { key = nil }
        try Task.checkCancellation()
        counts.noKey = scan.requiresKey && key == nil

        // A fresh default profile is born with an empty first Space named after itself. Arc's
        // Spaces don't count it as a duplicate name, and it goes once they are written, so a
        // window showing it moves to an imported Space instead of being left with none.
        let placeholder = scan.sidebar.spaces.contains(where: { ids[$0.profileDirectory] == ProfileManager.defaultID })
            ? emptyPlaceholder(in: ProfileManager.defaultID) : nil
        var gained: Set<UUID> = []
        var spaceIDs: [String: UUID] = [:]
        defer { refreshSpaces(afterImporting: gained) }
        for space in scan.sidebar.spaces {
            try Task.checkCancellation()
            guard let profileID = ids[space.profileDirectory],
                  ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { continue }
            let ignoring = profileID == ProfileManager.defaultID ? placeholder : nil
            if let id = try await write(space, into: profileID, ignoring: ignoring, counts: &counts) {
                spaceIDs[space.id] = id
                gained.insert(profileID)
            }
        }
        // Still empty after the writes, with a real Space beside it: the placeholder goes.
        // A cancelled or fully skipped import keeps it, so the profile is never left bare.
        if let placeholder, gained.contains(ProfileManager.defaultID),
           emptyPlaceholder(in: ProfileManager.defaultID) == placeholder {
            Spaces.delete(placeholder, in: ProfileManager.defaultID)
        }
        importRouting(scan.routing, unavailable: scan.routingUnavailable, spaceIDs: spaceIDs, counts: &counts)
        for (directory, urls) in scan.sidebar.favourites.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard let profileID = ids[directory],
                  ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { continue }
            write(favourites: urls, into: profileID, counts: &counts)
        }
        for (directory, vault) in scan.vaults.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard let profileID = ids[directory],
                  ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { continue }
            counts.unreadable += vault.unreadable
            if let key {
                // Decryption and Keychain batches use workers; WebKit cookie publication stays on MainActor.
                let opened = await Task.detached(priority: .userInitiated) {
                    open(vault, key: key)
                }.value
                counts.passwordsSkipped += opened.skipped
                counts.locked += opened.locked
                counts.cookiesSkipped += opened.cookiesSkipped
                try Task.checkCancellation()
                let published = try await publishCookiesAfterCredentials({
                    try await write(logins: opened.logins, into: profileID, counts: &counts)
                }, publishCookies: {
                    guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { return 0 }
                    guard profileID != Profile.incognito.id else { return 0 }
                    let access = ChromiumCookies.Access(store: ProfileManager.dataStore(for: profileID).httpCookieStore)
                    let result = await ChromiumCookies.publish(opened.cookies, validate: {
                        ImportOperations.isActive(admission)
                            && ProfileManager.shared.profiles.contains(where: { $0.id == profileID })
                    }, fetch: access.fetch, set: access.set, remove: access.remove)
                    counts.cookiesSkipped += result.skipped
                    counts.cookiesFailed += result.failed
                    return result.imported
                })
                counts.cookies += published
            }
            guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { continue }
            do {
                let done: (history: Int, bookmarks: Int)
                if let library = scan.reviewedLibrary {
                    // Missing entries were unreadable at review time; don't silently
                    // import a previously undisclosed category if it becomes readable.
                    guard let source = library[directory] else { continue }
                    let imported = try await Store.store(for: profileID).importBrowserDataAsync(
                        visits: source.visits, bookmarks: source.bookmarks, admission: admission)
                    done = (imported.history, imported.bookmarks.imported)
                } else {
                    let (hasHistory, hasBookmarks) = await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        return (fm.fileExists(atPath: vault.path.appendingPathComponent("History").path),
                                fm.fileExists(atPath: vault.path.appendingPathComponent("Bookmarks").path))
                    }.value
                    guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { continue }
                    guard hasHistory || hasBookmarks else { continue }
                    let profile = BrowserProfile(browser: "Arc", profile: directory, path: vault.path,
                                                 hasHistory: hasHistory, hasBookmarks: hasBookmarks)
                    done = try await BrowserImport.importAllAsync(from: profile, profileID: profileID, admission: admission)
                }
                counts.history += done.history
                counts.bookmarks += done.bookmarks
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                counts.historyImportFailures.append("History and bookmarks for \(directory) could not be imported: \(error.localizedDescription)")
            }
        }
        // The selector reads every profile's spaces.json. Publish the import to every
        // ordinary window, including windows whose own profile gained no Spaces.
        return counts
    }

    /// Another browser's sidebar (Zen's, or one browser's open tabs), written into one chosen
    /// profile through the same Space and favourites writers Arc uses. Spaces whose name the
    /// profile has are skipped. `counts` stays filled with what was written if this throws.
    @MainActor static func write(sidebar: ArcSidebar, into profileID: UUID,
                                 validate: @MainActor () -> Bool, counts: inout Counts) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard validate(), ProfileManager.shared.profiles.contains(where: { $0.id == profileID })
            else { throw CancellationError() }
        }
        try check()
        let placeholder = profileID == ProfileManager.defaultID ? emptyPlaceholder(in: profileID) : nil
        var gained: Set<UUID> = []
        defer { refreshSpaces(afterImporting: gained) }
        for space in sidebar.spaces {
            try check()
            if try await write(space, into: profileID, ignoring: placeholder, counts: &counts) != nil {
                gained.insert(profileID)
            }
        }
        try check()
        if let placeholder, !gained.isEmpty, emptyPlaceholder(in: profileID) == placeholder {
            Spaces.delete(placeholder, in: profileID)
        }
        for urls in sidebar.favourites.values { write(favourites: urls, into: profileID, counts: &counts) }
    }

    /// Publish the imported Space list to the windows that draw its selector.
    @MainActor static func refreshSpaces(afterImporting profiles: Set<UUID>) {
        guard !profiles.isEmpty else { return }
        for store in TabStore.all where !store.isPrivate && !store.isLittle { store.spacesChanged() }
    }

    // MARK: UI

    /// The menu item. One panel, one summary, one toast.
    @MainActor static func chooseAndImport() {
        let root = LegacyData.realHome.appendingPathComponent("Library/Application Support/Arc", isDirectory: true)

        // A Task around the rest of it because the scan reads Arc's SQLite off the main
        // actor: the summary alert is only worth putting up once the counts in it are real.
        Task { @MainActor in
            guard let scan = await scan(root) else {
                let a = StyledAlert()
                a.symbol = "lock.shield"
                a.messageText = "Arc data isn’t available to import."
                a.informativeText = "Vane checks Arc’s data automatically. If macOS protects it, allow access in Privacy & Security and try again."
                a.runModal()
                return
            }

            let alert = StyledAlert()
            alert.symbol = "square.and.arrow.down"
            alert.messageText = "Import from Arc"
            alert.informativeText = "Vane found this in Arc:"
            alert.accessory = AnyView(VStack(alignment: .leading, spacing: 10) {
                StyledAlertRows(rows: summaryRows(scan))
                StyledAlertRows(rows: reassurance)
            })
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }

            // Said before the work rather than only after it: the sessions go in one cookie
            // at a time and a big Arc is a few seconds of nothing happening otherwise.
            Toasts.show("Importing from Arc…")
            do {
                let counts = try await apply(scan)
                Toasts.show(report(counts))
            } catch is CancellationError {
                Toasts.show("Arc import cancelled. Completed changes were kept.")
            } catch { Toasts.show("Could not import from Arc: \(error.localizedDescription)") }
            rebuild()                       // the History and Bookmarks menus are snapshots
            BookmarkManager.refresh(profileID: ProfileManager.activeProfileID)
        }
    }

    /// What the summary alert says it found. Pure, over the scan, so the sentence can be
    /// read without running an import.
    /// The alert's text, for checks: every row of `summaryRows`, in order.
    static func summary(_ scan: Scan) -> String {
        summaryRows(scan).map(\.text).joined(separator: " ")
    }

    /// What the scan found, one count per row, then anything the import will not carry.
    static func summaryRows(_ scan: Scan) -> [StyledAlertRows.Row] {
        func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(n.formatted()) \(n == 1 ? one : many)" }
        var rows: [StyledAlertRows.Row] = [
            // `directories`, not `vaults`: a profile whose folder Arc has lost still gets a
            // Vane profile and still brings its spaces, and the alert has to advertise what
            // the import will actually do.
            .init("person.2", plural(scan.directories.count, "profile", "profiles")),
            .init("square.stack", plural(scan.sidebar.spaces.count, "space", "spaces")),
            .init("pin", plural(scan.pinnedCount, "pinned tab", "pinned tabs")),
            .init("key", plural(scan.passwordCount, "password", "passwords")),
            .init("person.badge.key", plural(scan.cookieCount, "cookie", "cookies")),
        ]
        rows += scan.sidebar.warnings.messages.map { .init("exclamationmark.triangle", $0, tint: .orange) }
        if let routing = scan.routing { rows.append(.init("arrow.triangle.branch", routing.consent)) }
        if scan.routingUnavailable {
            rows.append(.init("exclamationmark.triangle",
                              "Arc's link routing file could not be read; existing link settings will be kept.",
                              tint: .orange))
        }
        return rows
    }

    /// What the import leaves alone, and the one keychain prompt and why it appears.
    static let reassurance: [StyledAlertRows.Row] = [
        .init("checkmark", "Nothing in Arc is changed, and Arc can stay open"),
        .init("key.viewfinder", "macOS asks once to let Vane read Arc's key from your keychain — "
            + "saved passwords and staying signed in need it"),
        .init("rectangle.stack", "Spaces you already have with the same name are left alone"),
    ]

    /// The toast: what happened, and then what did not.
    ///
    /// The second half is the point. A list of successes alone let a run that read the wrong
    /// key, or could not open `Login Data` at all, come back saying "Imported 3 spaces." —
    /// which reads as an Arc that had no passwords in it. A blocklist row is the one failure
    /// skipped separately: blocked rows, unsupported origins, and expired or unsupported
    /// cookies are reported without exposing their values.
    static func report(_ c: Counts) -> String {
        var parts: [String] = []
        if c.profiles > 0 { parts.append("\(c.profiles) profile\(c.profiles == 1 ? "" : "s")") }
        if c.spaces > 0 { parts.append("\(c.spaces) space\(c.spaces == 1 ? "" : "s")") }
        if c.liveFolders > 0 {
            parts.append("\(c.liveFolders) live folder\(c.liveFolders == 1 ? "" : "s")")
        }
        if c.routingRules > 0 { parts.append("\(c.routingRules) Air Traffic Control rule\(c.routingRules == 1 ? "" : "s")") }
        if c.routingDefault != nil { parts.append("link-opening preference") }
        if c.favourites > 0 { parts.append("\(c.favourites) favourite\(c.favourites == 1 ? "" : "s")") }
        if c.passwords > 0 { parts.append("\(c.passwords) password\(c.passwords == 1 ? "" : "s")") }
        if c.cookies > 0 { parts.append("\(c.cookies) cookie\(c.cookies == 1 ? "" : "s")") }
        if c.history > 0 { parts.append("\(c.history) history entr\(c.history == 1 ? "y" : "ies")") }
        if c.bookmarks > 0 { parts.append("\(c.bookmarks) bookmark\(c.bookmarks == 1 ? "" : "s")") }

        var tail = c.sidebarWarnings.messages
        if c.routingRulesSkipped > 0 { tail.append("\(c.routingRulesSkipped) Air Traffic Control rules were skipped (unsupported match or destination, or Space not imported).") }
        if c.routingRulesAlready > 0 { tail.append("\(c.routingRulesAlready) duplicate or existing Air Traffic Control rules were kept.") }
        if c.routingUnavailable { tail.append("Arc's link routing file could not be read; existing link settings were kept.") }
        if c.routingDefaultUnsupported { tail.append("Arc's default link destination was unsupported; Vane's default was kept.") }
        if c.noKey {
            tail.append("Passwords and sessions need Arc's keychain key.")
        } else if c.wrongKey {
            tail.append("Arc's keychain key opened none of them — nothing Arc had sealed "
                + "could be read.")
        } else if c.locked > 0 {
            tail.append("\(c.locked) could not be read.")
        }
        if c.refused > 0 {
            tail.append("\(c.refused) passwords could not be saved to Keychain; existing passwords were not changed.")
        }
        if c.passwordsSkipped > 0 { tail.append("\(c.passwordsSkipped) password rows were skipped (blocked, empty or unsupported origin).") }
        if c.passwordsAlready > 0 { tail.append("\(c.passwordsAlready) duplicate or existing passwords were kept.") }
        if c.cookiesSkipped > 0 { tail.append("\(c.cookiesSkipped) expired, existing or unsupported cookies were skipped safely.") }
        if c.cookiesFailed > 0 { tail.append("\(c.cookiesFailed) cookie writes could not be verified; they were not counted as imported.") }
        if c.unreadable > 0 {
            tail.append("\(c.unreadable) Arc data file\(c.unreadable == 1 ? "" : "s") could not be read.")
        }
        tail.append(contentsOf: c.historyImportFailures)
        guard !parts.isEmpty else {
            return tail.isEmpty ? "Arc had nothing left to import."
                : (["Nothing came across."] + tail).joined(separator: " ")
        }
        return (["Imported " + parts.joined(separator: ", ") + "."] + tail).joined(separator: " ")
    }

    // MARK: Offline checks

    /// Pure: JSON literals, a known-answer key derivation, an encrypt/decrypt round trip in
    /// memory, and epoch arithmetic. No Arc, no keychain, no panel, no filesystem.
    static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        // MARK: the sidebar
        //
        // A trimmed StorableSidebar.json in the shape this Mac's Arc actually writes: the
        // alternating id/object arrays, three spaces (one of them on a custom profile and one
        // with only a pinned container), a folder holding two tabs of which one is not a web
        // page, a renamed tab, an empty folder, Arc's automatic Pull Requests folder, a Today
        // folder, and a favourites container per profile.
        //
        // The two spaces list `containerIDs` in opposite orders. The real file does not — all
        // three of this Mac's spaces write `unpinned` first — but the flat list is a
        // compatibility spelling beside a structured `newContainerIDs` this parser does not
        // read, so the lookup is by label and this is what proves it.
        let sidebarJSON = """
        {"version": 3, "sidebar": {"containers": [
          {"global": {}},
          {"spaces": [
            "space-default", {"id": "space-default", "title": "Personal",
              "profile": {"default": true},
              "containerIDs": ["unpinned", "d-un", "pinned", "d-pin"],
              "customInfo": {"iconType": {}, "windowTheme": {"background": {},
                "primaryColorPalette": {"shadedDark": {"red": 0, "green": 0, "blue": 0},
                  "midTone": {"red": 1.0, "green": 0.5, "blue": 0.0, "alpha": 1,
                              "colorSpace": "extendedSRGB"}}}}},
            "space-work", {"id": "space-work", "title": "Work",
              "profile": {"custom": {"_0": {"directoryBasename": "Profile 1",
                                            "machineID": "A7EBB882"}}},
              "containerIDs": ["pinned", "w-pin", "unpinned", "w-un"],
              "customInfo": {}},
            "space-bare", {"id": "space-bare", "title": "Bare",
              "profile": {"default": true},
              "containerIDs": ["pinned", "b-pin"]}
          ],
          "items": [
            "d-pin", {"id": "d-pin", "parentID": null, "title": null,
              "childrenIds": ["t-apple", "f-reading", "f-empty", "f-live"],
              "data": {"itemContainer": {"containerType": {"spaceItems": {"_0": "space-default"}}}}},
            "t-apple", {"id": "t-apple", "parentID": "d-pin", "title": "Apple Newsroom",
              "childrenIds": [],
              "data": {"tab": {"savedURL": "https://apple.com/", "savedTitle": "Apple"}}},
            "f-reading", {"id": "f-reading", "parentID": "d-pin", "title": "Reading",
              "childrenIds": ["t-swift", "t-library"], "data": {"list": {}}},
            "t-swift", {"id": "t-swift", "parentID": "f-reading", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://swift.org/blog", "savedTitle": "Swift Blog"}}},
            "t-library", {"id": "t-library", "parentID": "f-reading", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "arc://library", "savedTitle": "Library"}}},
            "f-empty", {"id": "f-empty", "parentID": "d-pin", "title": "Empty",
              "childrenIds": [], "data": {"list": {}}},
            "f-live", {"id": "f-live", "parentID": "d-pin", "title": "Pull Requests",
              "childrenIds": [], "data": {"list": {"customInfo": {"iconType": {"icon": "github"}},
                "automaticLiveFolderData": {"hiddenItems": [], "dataSource": {"github": {}},
                  "lastFetch": {"timestamp": 811254387.940695}}}}},
            "d-un", {"id": "d-un", "parentID": null, "title": null,
              "childrenIds": ["t-today", "f-later"],
              "data": {"itemContainer": {"containerType": {"spaceItems": {"_0": "space-default"}}}}},
            "t-today", {"id": "t-today", "parentID": "d-un", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://example.com/today", "savedTitle": "Today"}}},
            "f-later", {"id": "f-later", "parentID": "d-un", "title": "Later",
              "childrenIds": ["t-later"], "data": {"list": {}}},
            "t-later", {"id": "t-later", "parentID": "f-later", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://example.com/later", "savedTitle": "Later Reading"}}},
            "w-pin", {"id": "w-pin", "parentID": null, "title": null, "childrenIds": ["t-github"],
              "data": {"itemContainer": {"containerType": {"spaceItems": {"_0": "space-work"}}}}},
            "t-github", {"id": "t-github", "parentID": "w-pin", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://github.com/", "savedTitle": "GitHub"}}},
            "w-un", {"id": "w-un", "parentID": null, "title": null, "childrenIds": [],
              "data": {"itemContainer": {"containerType": {"spaceItems": {"_0": "space-work"}}}}},
            "b-pin", {"id": "b-pin", "parentID": null, "title": null, "childrenIds": [],
              "data": {"itemContainer": {"containerType": {"spaceItems": {"_0": "space-bare"}}}}},
            "fav-default", {"id": "fav-default", "parentID": null, "title": null,
              "childrenIds": ["t-mail"],
              "data": {"itemContainer": {"containerType": {"topApps": {"_0": {"default": true}}}}}},
            "t-mail", {"id": "t-mail", "parentID": "fav-default", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://mail.example.com/", "savedTitle": "Mail"}}},
            "fav-work", {"id": "fav-work", "parentID": null, "title": null, "childrenIds": ["t-cal"],
              "data": {"itemContainer": {"containerType": {"topApps": {"_0": {"custom": {"_0":
                {"directoryBasename": "Profile 1"}}}}}}}},
            "t-cal", {"id": "t-cal", "parentID": "fav-work", "title": null, "childrenIds": [],
              "data": {"tab": {"savedURL": "https://calendar.example.com/", "savedTitle": "Cal"}}}
          ],
          "topAppsContainerIDs": [
            {"default": true}, "fav-default",
            {"custom": {"_0": {"directoryBasename": "Profile 1"}}}, "fav-work"]
          }]}}
        """
        guard let sidebar = ArcSidebar.parse(Data(sidebarJSON.utf8)) else {
            assert("arc sidebar: the fixture parses at all", false)
            return out
        }
        assert("arc sidebar: every space is found, in the order Arc lists them",
               sidebar.spaces.map(\.title) == ["Personal", "Work", "Bare"])
        assert("arc sidebar: a default-profile space names the Default directory",
               sidebar.spaces.first?.profileDirectory == "Default")
        assert("arc sidebar: a custom-profile space names its directory basename",
               sidebar.spaces.dropFirst().first?.profileDirectory == "Profile 1")
        assert("arc sidebar: an unknown theme style falls back to the midtone",
               sidebar.spaces.first?.themeHex == "#FF8000")
        assert("arc sidebar: a space with no theme asks for no colour",
               sidebar.spaces.dropFirst().first?.themeHex == nil)
        // Shaped as Arc 1.x writes them (Dec 2026): a picked colour, not the derived midtone.
        func arcTheme(_ style: String) -> Any? {
            try? JSONSerialization.jsonObject(with: Data(("""
            {"windowTheme": {"primaryColorPalette": {"midTone": {"red": 0.5, "green": 0.62, "blue": 0.48}},
              "background": {"single": {"_0": {"isVibrant": true, "contentOverBackgroundAppearance": "dark",
                "style": {"color": {"_0": {
            """ + style + "}}}}}}}}").utf8))
        }
        let solid = ArcSidebar.theme(arcTheme("""
            "blendedSingleColor": {"_0": {"translucencyStyle": "light",
              "color": {"colorSpace": "extendedSRGB", "red": 0, "green": 0, "blue": 0, "alpha": 1},
              "modifiers": {"overlay": "grain", "intensityFactor": 0.8, "noiseFactor": 0.75}}}
            """))
        assert("arc theme: the picked colour, not the midtone, with intensity, grain and dark",
               solid?.colors.map(\.hex) == ["#000000"] && solid?.tint == 0.8 && solid?.grain == 0.75
                   && solid?.appearance == "dark")
        let gradient = ArcSidebar.theme(arcTheme("""
            "blendedGradient": {"_0": {"wheel": {"analogous": {}}, "translucencyStyle": "light",
              "baseColors": [{"red": 1, "green": 0, "blue": 0, "alpha": 1}, {"red": 0, "green": 0, "blue": 1, "alpha": 1}],
              "overlayColors": [], "modifiers": {"overlay": "grain", "intensityFactor": 0.49, "noiseFactor": 0.6}}}
            """))
        assert("arc theme: a gradient keeps every base colour and its harmony",
               gradient?.colors.map(\.hex) == ["#FF0000", "#0000FF"] && gradient?.harmony == .analogous
                   && gradient?.tint == 0.49)
        assert("arc sidebar: pinned and unpinned are looked up by name, not by position",
               ArcSidebar.flatten(sidebar.spaces[1].pinned).map(\.title) == ["GitHub"]
                   && sidebar.spaces[1].today.isEmpty)
        assert("arc sidebar: a space whose containerIDs name only pinned still parses",
               sidebar.spaces.last?.pinned.isEmpty == true && sidebar.spaces.last?.today.isEmpty == true)
        assert("arc sidebar: Today tabs come from the unpinned container",
               ArcSidebar.flatten(sidebar.spaces[0].today).map(\.url.absoluteString)
                   == ["https://example.com/today", "https://example.com/later"])
        assert("arc sidebar: a folder keeps its name and its children's order",
               sidebar.spaces[0].pinned[1] == .folder(name: "Reading", rows: [
                   .tab(url: URL(string: "https://swift.org/blog")!, title: "Swift Blog")]))
        assert("arc sidebar: a tab that is not a web page is not imported",
               !ArcSidebar.flatten(sidebar.spaces[0].pinned).contains { $0.title == "Library" })
        assert("arc sidebar: a row Arc renamed comes across under the name the user gave it",
               ArcSidebar.flatten(sidebar.spaces[0].pinned).first?.customName == "Apple Newsroom")
        assert("arc sidebar: a row nobody renamed keeps the name the page came with",
               ArcSidebar.flatten(sidebar.spaces[0].pinned).map(\.title).contains("Swift Blog"))
        assert("arc sidebar: an empty folder nothing fills is not a row",
               !sidebar.spaces[0].pinned.contains { row in
                   if case .folder(let name, _, _) = row { name == "Empty" } else { false }
               })
        assert("arc sidebar: Arc's own live folder is kept, empty, with Vane's source on it",
               sidebar.spaces[0].pinned.last == .folder(name: "Pull Requests", rows: [],
                                                        live: .github(LiveFolders.defaultQuery)))
        assert("arc sidebar: a folder with no automatic data source is an ordinary one",
               ArcSidebar.liveSource(["customInfo": [:]]) == nil
                   && ArcSidebar.liveSource(nil) == nil)
        assert("arc sidebar: each profile's favourites land under its own directory",
               sidebar.favourites["Default"]?.map(\.absoluteString) == ["https://mail.example.com/"]
                   && sidebar.favourites["Profile 1"]?.map(\.absoluteString) == ["https://calendar.example.com/"])
        assert("arc sidebar: a file that is not a sidebar is nil, not an empty one",
               ArcSidebar.parse(Data(#"{"version": 3}"#.utf8)) == nil)
        assert("arc sidebar: junk is nil rather than a crash",
               ArcSidebar.parse(Data("not json".utf8)) == nil)
        assert("arc sidebar: an out-of-gamut channel is clamped, not wrapped",
               ArcSidebar.hex(red: 1.4, green: -0.2, blue: 0.5) == "#FF0080")

        // MARK: the folder shape
        let shaped = shape(sidebar.spaces[0].pinned)
        assert("arc shape: the flat url list is the section's tabs in drawing order",
               shaped.urls.map(\.absoluteString) == ["https://apple.com/", "https://swift.org/blog"])
        assert("arc shape: a tab inside a folder is parented to it",
               shaped.pins.folder(holding: "https://swift.org/blog")?.name == "Reading")
        assert("arc shape: a tab outside every folder has no parent",
               shaped.pins.folder(holding: "https://apple.com/") == nil)
        assert("arc shape: the shape names its rows by url, the way saveShape writes them",
               shaped.pins.tabs == shaped.urls.map(\.absoluteString))
        assert("arc shape: titles are filed under the url the row is pinned at",
               shaped.titles["https://swift.org/blog"] == "Swift Blog")
        assert("arc shape: a live folder arrives with its source on it, as newLiveFolder leaves one",
               shaped.pins.entries.compactMap(\.folder).first { $0.live != nil }
                   .map { ($0.name, $0.live) }.map { $0 == "Pull Requests"
                       && $1 == .github(LiveFolders.defaultQuery) } == true)
        assert("arc shape: Today's folders are written down like Pinned's rather than flattened",
               shape(sidebar.spaces[0].today).pins
                   .folder(holding: "https://example.com/later")?.name == "Later")
        // Deeper than the sidebar can draw: `Pins.maxDepth` folders of nesting, plus one.
        var tower = ArcRow.tab(url: URL(string: "https://deep.example/")!, title: "Deep")
        for level in 0...(Pins.maxDepth + 1) { tower = .folder(name: "L\(level)", rows: [tower]) }
        let deep = shape([tower])
        assert("arc shape: nesting past what the sidebar can draw keeps the tab",
               deep.urls.map(\.absoluteString) == ["https://deep.example/"])
        assert("arc shape: …and every folder it does keep is inside the cap",
               deep.pins.entries.indices.allSatisfy {
                   deep.pins.entries[$0].folder == nil || deep.pins.depth(of: $0) <= Pins.maxDepth
               })

        // MARK: profiles
        let localState = """
        {"profile": {"last_used": "Default", "info_cache": {
          "Profile 3": {"name": "sparc dev", "is_using_default_name": false},
          "Default": {"name": "Your Chromium", "is_using_default_name": true},
          "Profile 1": {"name": "school", "is_using_default_name": false},
          "Profile 9": {"is_using_default_name": true}}}}
        """
        let profiles = ArcProfiles.parse(Data(localState.utf8))
        assert("arc profiles: every profile directory is found",
               profiles.map(\.directory) == ["Default", "Profile 1", "Profile 3", "Profile 9"])
        assert("arc profiles: Default sorts first however the file orders it",
               profiles.first?.directory == "Default")
        assert("arc profiles: a renamed profile comes across under its name",
               profiles.first { $0.directory == "Profile 1" }?.name == "school")
        assert("arc profiles: a profile with no name falls back to its directory",
               profiles.last?.name == "Profile 9")
        assert("arc profiles: a file with no info_cache yields nothing, no crash",
               ArcProfiles.parse(Data("{}".utf8)).isEmpty)
        // And which of them the import actually mints a Vane profile for.
        assert("arc profiles: a space's profile is imported even with its folder gone",
               directories(in: sidebar, listed: profiles, onDisk: { _ in false })
                   == ["Default", "Profile 1"])
        assert("arc profiles: a directory only Local State remembers, pointed at by nothing, is left",
               !directories(in: sidebar, listed: profiles, onDisk: { _ in false })
                   .contains("Profile 3"))
        assert("arc profiles: a directory with a folder is imported whether or not anything points at it",
               directories(in: sidebar, listed: profiles, onDisk: { _ in true })
                   == ["Default", "Profile 1", "Profile 3", "Profile 9"])

        // MARK: Safe Storage
        //
        // The key derivation is pinned to a known answer computed outside Swift, so a change
        // to the rounds, the salt or the PRF fails here rather than silently decrypting every
        // password to nil. Everything below it round-trips: the ciphertext is built *in the
        // check* with CommonCrypto's encrypt half, and read back by the importer's decrypt.
        let key = SafeStorage.key(secret: "peanuts")
        assert("safe storage: the key is PBKDF2-SHA1(saltysalt, 1003) and 16 bytes long",
               key.map { String(format: "%02x", $0) }.joined() == "d9a09d499b4e1b7461f28e67972c6dbd")
        assert("safe storage: a different secret is a different key",
               SafeStorage.key(secret: "arc-secret") != key)

        let secret = "correct horse battery staple"
        assert("safe storage: a v10 value round-trips",
               SafeStorage.decrypt(seal(secret, key: key), key: key) == secret)
        assert("safe storage: a value exactly one block long round-trips",
               SafeStorage.decrypt(seal("0123456789abcdef", key: key), key: key) == "0123456789abcdef")
        assert("safe storage: the wrong key decrypts to nothing rather than to noise",
               SafeStorage.decrypt(seal(secret, key: key),
                                   key: SafeStorage.key(secret: "wrong")) == nil)
        assert("safe storage: a value with no v10 prefix is left alone",
               SafeStorage.decrypt(Data("plaintext".utf8), key: key) == nil)
        assert("safe storage: an empty value is nil, not a crash",
               SafeStorage.decrypt(Data(), key: key) == nil)
        assert("safe storage: a truncated value is nil, not a crash",
               SafeStorage.decrypt(SafeStorage.prefix + Data([1, 2, 3]), key: key) == nil)

        // The newer cookie format: SHA-256 of the host key in front of the value.
        let host = ".example.com"
        let hashed = seal(secret, key: key, hostKey: host)
        assert("safe storage: a cookie carrying its host hash gives up the value alone",
               SafeStorage.decrypt(hashed, key: key, hostKey: host) == secret)
        assert("safe storage: a cookie whose host does not match keeps its 32 bytes",
               SafeStorage.decrypt(hashed, key: key, hostKey: ".other.com") != secret)
        assert("safe storage: a login value has no host prefix and none is stripped",
               SafeStorage.decrypt(seal(secret, key: key), key: key, hostKey: host) == secret)

        // MARK: what one vault gives up
        //
        // The whole password and cookie half, short of the keychain and the writes: which
        // rows open, which are Arc's own dead weight and which the key will not touch.
        var vault = Vault(directory: "Default", path: URL(fileURLWithPath: "/tmp/Arc/Default"))
        vault.logins = [
            .init(origin: "https://example.com/login", account: "ada", value: seal("hunter2", key: key)),
            // Chromium writes a site you told it never to save as a login with no username.
            .init(origin: "https://blocked.example/", account: "", value: Data(), blocked: true),
            .init(origin: "not a url at all", account: "ada", value: seal("nowhere", key: key)),
            .init(origin: "https://other.example/", account: "bob", value: seal("s3cret", key: SafeStorage.key(secret: "other"))),
        ]
        vault.cookies = [
            .init(host: host, name: "sid", path: "/", value: seal(secret, key: key, hostKey: host), expires: 0, secure: true),
            .init(host: "", name: "sid", path: "/", value: Data(), expires: 0, secure: false),
        ]
        vault.cookieVersion = 24
        let opened = open(vault, key: key)
        assert("arc vault: a login opens into a host, an account and a password",
               opened.logins.map { $0.origin.host } == ["example.com"]
                   && opened.logins.first?.password == "hunter2")
        assert("arc vault: a blocklist row, an origin with no host and a nameless cookie are "
               + "counted apart from the ones already here",
               opened.skipped == 2 && opened.cookiesSkipped == 1)
        assert("arc vault: a row sealed with another key is one that would not open",
               opened.locked == 1)
        assert("arc vault: a cookie gives up its host hash and keeps its value",
               opened.cookies.map(\.value) == [secret])

        // MARK: the favourites grid
        //
        // `write(favourites:)` is this function over the profile's own list, so the cap the
        // toast counts against is the cap `Spaces.favourites` trims the key back to.
        let held = (0..<10).compactMap { URL(string: "https://held\($0).example/") }
        let fromArc = (0..<10).compactMap { URL(string: "https://arc\($0).example/") }
        assert("arc favourites: a grid that is nearly full takes what fits and no more",
               Spaces.mergedFavourites(existing: held, perSpace: [fromArc]).count
                   == Spaces.favouritesCap)
        assert("arc favourites: the tiles already there keep their places",
               Array(Spaces.mergedFavourites(existing: held, perSpace: [fromArc]).prefix(10))
                   == held)

        // MARK: what the user is told
        //
        // Both sentences are pure functions over counts, so what the alert and the toast say
        // is provable without a panel to raise or an Arc to read.
        let scan = Scan(root: URL(fileURLWithPath: "/tmp/Arc"), sidebar: sidebar,
                        profiles: profiles, directories: ["Default"],
                        vaults: ["Default": Vault(directory: "Default",
                                                  path: URL(fileURLWithPath: "/tmp/Arc"))])
        assert("arc summary: the counts are the ones the parse actually found",
               summary(scan) == "1 profile 3 spaces 3 pinned tabs 0 passwords 0 cookies")
        var counts = Counts()
        counts.spaces = 3; counts.passwords = 235; counts.cookies = 1
        assert("arc report: only what happened is named, and one of a thing is singular",
               report(counts) == "Imported 3 spaces, 235 passwords, 1 cookie.")
        assert("arc report: a run with nothing to say does not claim a success",
               report(Counts()) == "Arc had nothing left to import.")
        var locked = Counts()
        locked.spaces = 1; locked.noKey = true
        assert("arc report: a refused keychain says which half was skipped",
               locked.noKey && report(locked).hasSuffix("Passwords and sessions need Arc's keychain key."))
        var wrong = Counts()
        wrong.spaces = 2; wrong.locked = 340
        assert("arc report: a key that opened nothing says so rather than reporting no passwords",
               wrong.wrongKey
                   && report(wrong).hasSuffix("nothing Arc had sealed could be read."))
        var some = Counts()
        some.passwords = 3; some.locked = 2
        assert("arc report: rows that would not open are named beside the ones that did",
               !some.wrongKey && report(some) == "Imported 3 passwords. 2 could not be read.")
        var shut = Counts()
        shut.spaces = 1; shut.unreadable = 1
        assert("arc report: a file that would not open is not reported as an empty one",
               report(shut) == "Imported 1 space. 1 Arc data file could not be read.")
        var kept = Counts()
        kept.spaces = 1; kept.liveFolders = 1
        assert("arc report: a live folder is one of the things the toast counts",
               report(kept) == "Imported 1 space, 1 live folder.")
        var blocked = Counts()
        blocked.passwords = 2; blocked.passwordsSkipped = 40
        assert("arc report: skipped password rows are visible",
               report(blocked) == "Imported 2 passwords. 40 password rows were skipped (blocked, empty or unsupported origin).")

        // MARK: timestamps
        assert("chrome time: the FILETIME zero point is the unix epoch",
               chromeTime(11_644_473_600_000_000) == Date(timeIntervalSince1970: 0))
        assert("chrome time: zero is a session cookie, not a date in 1601",
               chromeTime(0) == nil)
        assert("chrome time: a real expiry lands on the right second",
               chromeTime(13_374_473_600_000_000).map { Int($0.timeIntervalSince1970) } == 1_730_000_000)
        return out
    }

    /// The encrypt half of Safe Storage, for `check()` and for nothing else: the importer
    /// only ever reads, so this lives here rather than beside `decrypt` where a future caller
    /// might think Vane is meant to write Chromium's format.
    private static func seal(_ text: String, key: Data, hostKey: String? = nil) -> Data {
        var plain = Data(text.utf8)
        if let hostKey { plain = Data(SHA256.hash(data: Data(hostKey.utf8))) + plain }
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var written = 0
        let status = out.withUnsafeMutableBytes { dst in
            plain.withUnsafeBytes { src in
                SafeStorage.iv.withUnsafeBytes { iv in
                    key.withUnsafeBytes { key in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                key.baseAddress, SafeStorage.keyLength, iv.baseAddress,
                                src.baseAddress, src.count,
                                dst.baseAddress, dst.count, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return Data() }
        return SafeStorage.prefix + out.prefix(written)
    }
}
