import SwiftUI

/// A folder in Arc's Pinned section: a name, a glyph and whether it is folded shut. It holds
/// no children — see `Pins` for why.
// An extension, so the struct keeps its memberwise initializer for vane's own callers.
extension Folder {
    package init(id: UUID, name: String) { self.init(id: id, name: name, collapsed: false) }
    /// What the memberwise initializer took before `live` became two stored fields.
    init(id: UUID = UUID(), name: String, live: LiveSource?, owned: [String]? = nil) {
        self.init(id: id, name: name, owned: owned)
        self.live = live
    }
}

package struct Folder: Identifiable, Codable, Equatable, Sendable {
    package var id = UUID()
    package var name: String
    /// An SF Symbol name, or a single emoji the user picked with ⌃⌘Space. Which of the two
    /// it is, is decided by looking at the string (`isEmoji`) rather than by a second field:
    /// a symbol name is always ASCII and an emoji never is.
    package var icon = Folder.defaultIcon
    package var collapsed = false
    /// Optional so sessions saved before folder locks continue to decode.
    package var requiresAuthentication: Bool? = nil
    /// What fills the folder, when something other than the user does. Absent on every
    /// ordinary folder and on every folder saved before Live Folders existed — which is why
    /// it is an Optional with a default rather than a `kind` every folder has to answer.
    /// See LiveFolders.swift.
    ///
    /// Stored under two keys. Pull requests stay under `live`, the one key every build reads.
    /// Every newer kind goes under `liveSource`, which older builds ignore. An older build
    /// decodes `live` with a plain enum, so an unknown case there would fail the folder and,
    /// through `Pins`' `try?`, the whole Pinned section. Under its own key, the same folder
    /// reaches an older build as a plain folder that keeps its rows. This build reads an
    /// unknown kind under `liveSource` as nil for the same reason (`LenientLiveSource`).
    package var live: LiveSource? {
        get { legacyLive ?? newLive?.source }
        set {
            if case .github? = newValue {
                legacyLive = newValue; newLive = nil
            } else {
                legacyLive = nil; newLive = newValue.map(LenientLiveSource.init)
            }
        }
    }
    var legacyLive: LiveSource? = nil
    var newLive: LenientLiveSource? = nil
    /// The rows the live source put here, by the url each stands for. Written down with the
    /// folder, and the *only* thing that says which rows are the folder's own work: a page
    /// you dragged into a live folder is not in here, so a refresh never closes it, never
    /// reorders it, and never counts it as a pull request that has gone.
    ///
    /// It has to be on disk. Guessing it back after a relaunch — "a pull request page in a
    /// live folder must be the folder's" — is wrong exactly once, on the pull request you
    /// put there by hand, and being wrong there means closing a tab nobody asked to close.
    /// Optional for the same reason `live` is, and it is not decoration: Swift's synthesized
    /// decoder falls back to the property's default only for an Optional, so a non-optional
    /// `[String] = []` here would make every folder saved before today fail to decode — the
    /// whole Pinned section with it. nil and [] both mean "this folder has put nothing
    /// anywhere"; `GitHub.mine` takes it as a list and never sees the difference.
    package var owned: [String]? = nil
    /// The pull requests this folder has been told to stop showing, by url: the ones whose
    /// row the user took out by hand — unpinned, dragged elsewhere, archived, its tab closed.
    /// Without it the next refresh finds the pull request still open, sees no row for it, and
    /// puts it straight back; with it a row taken out stays out until the pull request itself
    /// closes, or until "Show Hidden Again" in Edit Live Folder.
    ///
    /// Optional for exactly the reason `owned` is — a non-optional default would make every
    /// folder saved before today fail to decode — and nil and [] both mean "nothing hidden".
    /// See `GitHub.dismissed`.
    package var dismissed: [String]? = nil
    /// The extension that made this folder through `chrome.tabs.group`, by its base URL's
    /// host. Only such a folder is an extension's to change or empty away; a folder the
    /// user made stays theirs. See ExtensionTabGroups.swift. Optional for the reason above.
    package var extensionOwner: String? = nil
    /// The `chrome.tabGroups.Color` an extension gave the folder. Vane folders have no
    /// colour of their own, so it is kept only to be read back.
    package var groupColor: String? = nil

    package static let defaultIcon = "folder"

    // Spelled out only to put `legacyLive` and `newLive` under their keys (see `live`).
    enum CodingKeys: String, CodingKey {
        case id, name, icon, collapsed, requiresAuthentication, owned, dismissed
        case extensionOwner, groupColor
        case legacyLive = "live", newLive = "liveSource"
    }

    /// The synthesized encoding, except that both live keys are always written, as `null`
    /// when not in use. iCloud merges a folder key by key and never removes one, so a key
    /// left out would leave another Mac's stale value standing: a folder switched from pull
    /// requests to issues would stay a pull-request folder there. Older builds read a `null`
    /// `live` as no source.
    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(icon, forKey: .icon)
        try c.encode(collapsed, forKey: .collapsed)
        try c.encodeIfPresent(requiresAuthentication, forKey: .requiresAuthentication)
        try c.encodeIfPresent(owned, forKey: .owned)
        try c.encodeIfPresent(dismissed, forKey: .dismissed)
        try c.encodeIfPresent(extensionOwner, forKey: .extensionOwner)
        try c.encodeIfPresent(groupColor, forKey: .groupColor)
        try c.encode(legacyLive, forKey: .legacyLive)
        try c.encode(newLive, forKey: .newLive)
    }

    /// True when `icon` is something to draw as text rather than to look up in SF Symbols.
    package var iconIsEmoji: Bool { !icon.allSatisfy(\.isASCII) }

    /// What Claude writes at the head of its group's title: working, needs you, finished.
    package enum ExtensionStatus: Unicode.Scalar { case working = "\u{231B}", attention = "\u{1F514}", done = "\u{2705}" }
    /// An extension's group's status, which the sidebar shows on the icon instead of in the name.
    package var extensionStatus: ExtensionStatus? {
        guard extensionOwner != nil, let first = name.unicodeScalars.first else { return nil }
        return ExtensionStatus(rawValue: first)
    }
    /// The name less that status; the extension still reads the title it set.
    package var shownName: String {
        guard extensionStatus != nil else { return name }
        let rest = String(name.dropFirst()).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? name : rest
    }
    /// The stored name for a rename typed over `shownName`: the status stays at its head,
    /// so a rename can neither show nor delete it.
    package func named(_ shown: String) -> String {
        extensionStatus.map { "\(Character($0.rawValue)) \(shown)" } ?? shown
    }
}

/// The whole shape of a sidebar section: folders, the tabs in them, and the order they are
/// drawn in. Pinned has one and Today has one (`TabStore.pins` and `TabStore.todayShape`) —
/// two instances of the same value, deliberately, rather than one array with a section field
/// on every row: nothing here has ever had to know which section it is, so every drag, drop
/// and reorder already works in both.
///
/// ponytail: **one flat array with parent pointers**, not a tree of `children`. The sidebar
/// draws a flat list and `TabStore.tabs` is already a flat strip, so a tree would mean two
/// orderings to keep in step and a recursive rewrite of every drag, drop and reorder that
/// already works. Here a folder simply owns the rows that follow it — exactly the way an
/// outline view flattens one — so reordering stays the `remove`/`insert` pair it always was
/// and "delete the folder, keep the tabs" is one re-parenting loop.
///
/// A row names its tab with a `String` and never looks inside it: at runtime that is the
/// `Tab.ID`, on disk it is the tab's url, which is what a pin has always been written down
/// as. `mapped` is the translation, and it is why the same code runs in `check()`.
///
/// ponytail: nesting is capped at `maxDepth` (three levels). Arc allows deeper; three is
/// what fits a 250pt sidebar once each level is indented, and the cap lives in one constant
/// — raising it is changing that number, because nothing else counts levels.
package struct Pins: Codable, Equatable, Sendable {
    /// What a row is. A folder carries its own record; a tab carries only its identity.
    package enum Row: Codable, Equatable, Sendable {
        case folder(Folder)
        case tab(String)
    }

    package struct Entry: Codable, Equatable, Sendable, Identifiable {
        package var row: Row
        /// The folder this row sits in, nil at the top of the Pinned section. Always a
        /// folder that appears *earlier* in the array, which is what makes every walk up
        /// the parent chain terminate.
        package var parent: UUID?
        /// A new live row previewed until its folder is opened. Stored on the entry so
        /// duplicate URLs keep their own arrival state through save and restoration.
        /// Optional keeps shapes saved before arrival previews decodable.
        var liveArrival: Bool? = nil
        /// A row its live folder made, rather than one that was already there when the
        /// folder found its page. Only these follow the source's renames. Cleared when the
        /// row leaves the folder; optional for the same reason as `liveArrival`.
        package var liveMade: Bool? = nil
        // Independent of tab IDs: shape persistence rewrites those as (possibly duplicate) URLs.
        var branch: UUID?
        var openedFrom: UUID?
        var folded: Bool?
        /// Projection-only: invalidate cached parent rows when hidden descendants change.
        var hiddenTabCount = 0

        private enum CodingKeys: String, CodingKey {
            case row, parent, liveArrival, liveMade, branch, openedFrom, folded
        }

        package init(row: Row, parent: UUID? = nil, liveArrival: Bool? = nil) {
            self.row = row; self.parent = parent; self.liveArrival = liveArrival
        }

        package var id: String {
            switch row {
            case .folder(let f): f.id.uuidString
            case .tab(let t): t
            }
        }
        package var folder: Folder? {
            if case .folder(let f) = row { return f }
            return nil
        }
        package var tab: String? {
            if case .tab(let t) = row { return t }
            return nil
        }
    }

    package var entries: [Entry] = []
    package init(entries: [Entry] = []) { self.entries = entries }

    /// Three levels of folder. See the type's own note.
    package static let maxDepth = 2

    // MARK: Reading

    package var isEmpty: Bool { entries.isEmpty }

    package func index(of id: String) -> Int? { entries.firstIndex { $0.id == id } }
    package func index(of folder: UUID) -> Int? { index(of: folder.uuidString) }
    package func folder(_ id: UUID) -> Folder? { index(of: id).flatMap { entries[$0].folder } }

    /// The folders a row sits inside, innermost first. Bounded by the array's length so a
    /// corrupt file cannot spin here.
    package func ancestors(of i: Int) -> [UUID] {
        var out: [UUID] = []
        var next = entries[i].parent
        while let p = next, out.count <= entries.count, let j = index(of: p) {
            out.append(p)
            next = entries[j].parent
        }
        return out
    }

    package func depth(of i: Int) -> Int { ancestors(of: i).count }

    /// The row at `i` together with everything nested under it. A tab is its own subtree.
    func subtree(at i: Int) -> Range<Int> {
        guard let f = entries[i].folder else { return i..<(i + 1) }
        var end = i + 1
        while end < entries.count, ancestors(of: end).contains(f.id) { end += 1 }
        return i..<end
    }

    /// Whether every row sits directly in or under its folder's rows, with no other row between.
    package var isNested: Bool { TraversalIndex(entries).order == Array(entries.indices) }

    /// Every row put back directly under its folder, in the order the rows stand in. For an
    /// outline that two Macs' changes, each fine alone, broke apart.
    package mutating func nest() {
        let rows = entries
        entries = TraversalIndex(rows).order.map { rows[$0] }
    }

    /// Where a new tab row goes to have `rank` tabs above it, in `parent`'s own rows. When no
    /// such place exists, the nearest end of the folder, or of the one in the way.
    package func slot(rank: Int, parent: UUID?) -> Int {
        let tabs = entries.indices.filter { entries[$0].tab != nil }
        let rank = min(max(0, rank), tabs.count)
        let low = rank == 0 ? 0 : tabs[rank - 1] + 1, high = rank == tabs.count ? entries.count : tabs[rank]
        let area = parent.flatMap(index(of:)).map { ($0 + 1)...subtree(at: $0).upperBound } ?? 0...entries.count
        func fits(_ at: Int) -> Bool {
            area.contains(at) && (at == area.upperBound || entries[at].parent == parent)
        }
        if let at = (low...high).last(where: fits) { return at }
        return high < area.lowerBound ? area.lowerBound : (high...entries.count).first(where: fits) ?? area.upperBound
    }

    /// The rows sitting directly in a folder that keeps itself filled — ids at runtime, urls
    /// on disk. A parked one may be wearing the text its source gave it, so a restore does
    /// not freeze its saved title as the page's name (`Tab.restore`).
    package var inLiveFolders: Set<String> {
        let live = Set(entries.compactMap { $0.folder?.live == nil ? nil : $0.folder?.id })
        return Set(entries.compactMap { entry in
            entry.parent.map(live.contains) == true ? entry.tab : nil
        })
    }

    /// Every tab id in the section, in drawing order — what the strip is re-sorted to and
    /// what is written down.
    package var tabs: [String] { entries.compactMap(\.tab) }

    /// The folder a row sits directly in, nil at the top of the section. What a tab's
    /// accessibility value says after "pinned".
    package func folder(holding id: String) -> Folder? {
        guard let i = index(of: id), let parent = entries[i].parent else { return nil }
        return folder(parent)
    }

    /// `folder(holding:)` for every row at once, with the same first-match rules.
    func foldersByRow() -> [String: Folder] {
        var first: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where first[entry.id] == nil { first[entry.id] = index }
        var out: [String: Folder] = [:]
        for (id, index) in first {
            if let parent = entries[index].parent, let owner = first[parent.uuidString],
               let folder = entries[owner].folder { out[id] = folder }
        }
        return out
    }

    /// Whether a new folder would fit beside `to`. False at the deepest level, where
    /// `newFolder` refuses rather than quietly putting one somewhere else.
    package func canNestFolder(next to: String?) -> Bool {
        guard let to, let t = index(of: to) else { return true }
        return (entries[t].parent.flatMap { index(of: $0).map { depth(of: $0) + 1 } } ?? 0)
            <= Pins.maxDepth
    }

    /// The tabs sitting *directly* in a folder, in order — not the ones inside a folder
    /// nested in it. What a live folder reconciles against: a sub-folder's rows belong to
    /// the sub-folder, whoever filled it.
    package func children(of folder: UUID) -> [String] {
        entries.filter { $0.parent == folder }.compactMap(\.tab)
    }

    /// The tabs inside a folder, however deeply. "Archive all tabs in folder" is this list.
    package func tabs(in folder: UUID) -> [String] {
        guard let i = index(of: folder) else { return [] }
        return entries[subtree(at: i)].compactMap(\.tab)
    }

    /// Whether a folder is live or is carrying a live folder somewhere under it. Asked of the
    /// whole subtree because a drag takes the whole subtree: a live folder that crossed the
    /// divider inside a plain one would stop being refilled and be swept up when its rows go.
    func holdsLive(_ folder: UUID) -> Bool {
        guard let i = index(of: folder) else { return false }
        return entries[subtree(at: i)].contains { $0.folder?.live != nil }
    }

    /// The tabs that are in some folder, however deeply — as opposed to loose at the top of
    /// the section. What "already tidy" means to `TidyTabs.candidates`, which is the one
    /// caller: a tab the shape has never heard of is not in a folder either, so the question
    /// is asked this way round rather than as "which rows are loose".
    package var filed: Set<String> { Set(entries.filter { $0.parent != nil }.compactMap(\.tab)) }

    /// One drawable row: the entry and how far to indent it.
    package struct Visible: Identifiable {
        let entry: Entry
        let depth: Int
        package var id: String { entry.id }
    }

    /// One index for a topology pass. Parent lookup and ancestry queries stay constant
    /// time even in wide shapes. A corrupt cycle is cut deterministically; missing
    /// parents become roots, and every row is still considered exactly once.
    package struct TraversalIndex {
        let parents: [Int?]
        let depths: [Int]
        private let starts: [Int]
        private let ends: [Int]
        let order: [Int]
        private let cycles: [[Int]]

        package init(_ entries: [Entry]) {
            var byID: [UUID: Int] = [:]
            for i in entries.indices {
                if let folder = entries[i].folder, byID[folder.id] == nil { byID[folder.id] = i }
            }
            var parents = entries.map { $0.parent.flatMap { byID[$0] } }
            var cycles: [[Int]] = []
            var state = [UInt8](repeating: 0, count: entries.count)
            for first in entries.indices where state[first] == 0 {
                var path: [Int] = []
                var next: Int? = first
                while let i = next, state[i] == 0 {
                    state[i] = 1; path.append(i); next = parents[i]
                }
                if let i = next, state[i] == 1 {
                    if let start = path.firstIndex(of: i) { cycles.append(Array(path[start...])) }
                    parents[i] = nil
                }
                for i in path { state[i] = 2 }
            }
            var children = [[Int]](repeating: [], count: entries.count)
            var roots: [Int] = []
            for i in entries.indices {
                if let p = parents[i] { children[p].append(i) } else { roots.append(i) }
            }
            var depths = [Int](repeating: 0, count: entries.count)
            var starts = depths, ends = depths, order: [Int] = []
            var stack = roots.reversed().map { ($0, false) }
            while let (i, leaving) = stack.popLast() {
                if leaving { ends[i] = order.count; continue }
                starts[i] = order.count; order.append(i)
                stack.append((i, true))
                for child in children[i].reversed() {
                    depths[child] = depths[i] + 1
                    stack.append((child, false))
                }
            }
            self.parents = parents; self.depths = depths
            self.starts = starts; self.ends = ends; self.order = order; self.cycles = cycles
        }

        func contains(_ row: Int, under folder: Int) -> Bool {
            row != folder && starts[row] >= starts[folder] && starts[row] < ends[folder]
        }

        package func lockedRows(in entries: [Entry], unlocked: Set<UUID>) -> Set<String> {
            var blocked = [Bool](repeating: false, count: entries.count)
            var protectedCycleRoots = Set<Int>()
            for cycle in cycles where cycle.contains(where: {
                entries[$0].folder.map { $0.requiresAuthentication == true && !unlocked.contains($0.id) } == true
            }) {
                if let root = cycle.first(where: { parents[$0] == nil }) { protectedCycleRoots.insert(root) }
            }
            var result = Set<String>()
            for i in order {
                let folder = entries[i].folder
                blocked[i] = protectedCycleRoots.contains(i) || parents[i].map { blocked[$0] } == true
                    || (folder?.requiresAuthentication == true && !unlocked.contains(folder!.id))
                if blocked[i] { result.insert(entries[i].id) }
            }
            // A cycle cut above must never remove an authentication boundary. A
            // malformed shape is conservative: all members of a protected cycle lock.
            return result
        }
    }

    /// What the sidebar draws: unfolded rows, and under a collapsed folder the rows it keeps
    /// showing: a live folder's arrivals, and the tabs in `open` (see `TabStore.openPins`).
    package var visible: [Visible] { visible(unlocked: []) }

    func visible(unlocked: Set<UUID>, open: Set<String> = []) -> [Visible] {
        let index = TraversalIndex(entries)
        let locked = index.lockedRows(in: entries, unlocked: unlocked)
        var out: [Visible] = []
        var i = 0
        while i < entries.count {
            if entries[i].tab != nil, locked.contains(entries[i].id) { i += 1; continue }
            out.append(Visible(entry: entries[i], depth: index.depths[i]))
            if let f = entries[i].folder, f.collapsed || (f.requiresAuthentication == true && !unlocked.contains(f.id)) {
                var end = i + 1
                while end < entries.count, index.contains(end, under: i) { end += 1 }
                // `locked` covers this folder's own lock too. One step in, however deep the
                // tab sits: the folders between are not drawn.
                for child in (i + 1)..<end {
                    guard let tab = entries[child].tab, !locked.contains(tab) else { continue }
                    let arrived = f.live != nil && entries[child].parent == f.id && entries[child].liveArrival == true
                    if arrived || open.contains(tab) {
                        out.append(Visible(entry: entries[child], depth: index.depths[i] + 1))
                    }
                }
                i = end
            } else { i += 1 }
        }
        return out
    }

    // MARK: Writing

    /// The one move behind every drag: take `id` and everything under it out, and put it
    /// back at `raw` (an index into the array *before* the removal) inside `parent`.
    /// Refused — rather than clamped — when it would nest a folder inside itself or push
    /// anything past `maxDepth`: a drop that cannot mean what it looks like should do
    /// nothing, not something else.
    private mutating func relocate(_ id: String, to raw: Int, parent: UUID?) {
        guard let i = index(of: id) else { return }
        let range = subtree(at: i)
        // Into itself, or into one of its own children.
        if let p = parent, let pi = index(of: p), range.contains(pi) { return }
        // The cap counts *folders*, not rows: a tab is welcome at the bottom of the
        // deepest folder, which is the whole point of the deepest folder.
        if entries[i].folder != nil {
            let base = parent.flatMap { index(of: $0).map { depth(of: $0) + 1 } } ?? 0
            let here = depth(of: range.lowerBound)
            let deepest = range.filter { entries[$0].folder != nil }.map { depth(of: $0) }.max()
            guard base + ((deepest ?? here) - here) <= Pins.maxDepth else { return }
        }

        var moved = Array(entries[range])
        moved[0].openedFrom = nil
        if moved[0].parent != parent { moved[0].liveArrival = nil; moved[0].liveMade = nil }
        moved[0].parent = parent       // the rows under it still point at folders inside it
        entries.removeSubrange(range)
        var at = raw
        if raw > range.lowerBound { at = max(range.lowerBound, raw - range.count) }
        entries.insert(contentsOf: moved, at: min(max(at, 0), entries.count))
    }

    /// A drop on the top or bottom half of another row: land beside it, in its folder.
    package mutating func move(_ id: String, next to: String, after: Bool) {
        guard id != to, let s = index(of: id), let t = index(of: to),
              !subtree(at: s).contains(t) else { return }
        let target = subtree(at: t)
        relocate(id, to: after ? target.upperBound : target.lowerBound, parent: entries[t].parent)
    }

    /// A row that has just joined the section beside another — a ⌘-click, a popup, Peek's
    /// ⌘O. It lands after `next` and in whatever folder `next` is in, and with nothing to be
    /// beside it goes to the very head of the section, outside every folder, which is where
    /// the strip puts a tab opened from a pinned row or a favourite. See `TabStore
    /// .placeBeside`.
    package mutating func insert(_ id: String, after next: String?) {
        // The first row is always at the top level — a parent is always written down before
        // the rows in it — so landing in front of it is landing in no folder.
        guard let to = next ?? entries.first?.id, to != id else { return }
        move(id, next: to, after: next != nil)
    }

    /// A drop on the middle of a folder row: in it, at the end, which is where Arc puts one.
    package mutating func move(_ id: String, into folder: UUID) {
        guard let f = index(of: folder), let s = index(of: id),
              !subtree(at: s).contains(f) else { return }
        relocate(id, to: subtree(at: f).upperBound, parent: folder)
    }

    /// A new folder at the top of the section, or beside `next` and in the same folder it
    /// is in. Returns nil when it would be too deep to nest, so the caller can say so
    /// rather than silently making a folder somewhere else.
    @discardableResult
    package mutating func newFolder(named name: String = "New Folder", next to: String? = nil) -> Folder? {
        let folder = Folder(name: name)
        guard let to, let t = index(of: to) else {
            entries.append(Entry(row: .folder(folder), parent: nil))
            return folder
        }
        guard canNestFolder(next: to) else { return nil }
        entries.insert(Entry(row: .folder(folder), parent: entries[t].parent),
                       at: subtree(at: t).lowerBound)
        return folder
    }

    /// Arc's "Delete Folder": the folder goes, its tabs do not. Direct children take the
    /// folder's own parent and stay exactly where they were sitting, so the list does not
    /// reshuffle under a menu click.
    package mutating func remove(folder id: UUID) {
        guard let i = index(of: id) else { return }
        let up = entries[i].parent
        for j in entries.indices where entries[j].parent == id { entries[j].parent = up }
        entries.remove(at: i)
    }

    /// A tab that stopped being pinned. Tabs have nothing under them, so this is one line.
    package mutating func remove(tab id: String) { removeTabs { $0 == id } }

    /// A folder and everything under it, taken out of the section — half of dragging one
    /// across the divider. The rows keep their order and their nesting, and the folder itself
    /// comes out parentless, because whatever it was sitting in is not going with it. The
    /// other half is `entries += rows` and then a `put`, which is `relocate` doing the
    /// depth check it always does. See `TabStore.moved`.
    package mutating func lift(folder id: UUID) -> [Entry] {
        guard let i = index(of: id) else { return [] }
        let range = subtree(at: i)
        var rows = Array(entries[range])
        rows[0].parent = nil
        entries.removeSubrange(range)
        return rows
    }

    /// Where one row sits, and nothing else: the folder it is in — nil at the top of the
    /// section — and how many of that folder's own rows come before it. Enough to put the
    /// row back, and, unlike a copy of the whole section, it says nothing at all about any
    /// other row. `TabStore.unpin`'s Undo carries one of these: a snapshot of `pins` would
    /// take back the folder the user made and the row they dragged while the toast was up,
    /// and write that over the file too.
    package struct Spot: Equatable, Sendable {
        var parent: UUID?
        var index: Int
        package init(parent: UUID? = nil, index: Int) { self.parent = parent; self.index = index }
    }

    package func spot(of id: String) -> Spot? {
        guard let i = index(of: id) else { return nil }
        let parent = entries[i].parent
        let siblings = entries.indices.filter { entries[$0].parent == parent }
        return Spot(parent: parent, index: siblings.firstIndex(of: i) ?? 0)
    }

    /// Where a row let go beside `to` would sit: in whatever folder `to` is in, in front of
    /// it or behind it. A drop on a row's top or bottom edge, said as a `Spot` — which is
    /// what a row arriving from the *other* section is placed by, having no place here yet
    /// for `move(_:next:after:)` to move it from.
    func spot(next to: String, after: Bool) -> Spot? {
        spot(of: to).map { Spot(parent: $0.parent, index: $0.index + (after ? 1 : 0)) }
    }

    /// The same spot, unless the folder it names has gone since it was taken — then the end
    /// of the section, which is where `put` lands a row whose folder is missing. The toast's
    /// Undo asks: the drag can leave the folder it emptied to be swept up while the toast is
    /// still on screen, and "back where it was" then means back in the section.
    package func landing(for spot: Spot) -> Spot {
        guard let p = spot.parent, index(of: p) == nil else { return spot }
        return Spot(parent: nil, index: .max)
    }

    /// Put one row back where a `Spot` says it was, and leave every other row exactly as it
    /// is. A folder that has gone in the meantime is not brought back with it: the row lands
    /// at the end of the section, which is where a freshly pinned tab lands anyway.
    package mutating func put(_ id: String, at spot: Spot) {
        guard let i = index(of: id) else { return }
        // An index inside a folder means nothing outside it, so a folder that has gone since
        // sends the row to the end of the top level rather than to that many rows down it.
        let parent = spot.parent
        if let p = parent, index(of: p) == nil {
            relocate(id, to: entries.count, parent: nil)
            return
        }
        // The row's own place among them is the one being decided, so it is not a sibling
        // of itself — at the top level it is very much in this list already.
        let siblings = entries.indices.filter { $0 != i && entries[$0].parent == parent }
        let raw: Int
        if spot.index < siblings.count {
            raw = siblings[spot.index]                       // in front of the one it preceded
        } else if let last = siblings.last {
            raw = subtree(at: last).upperBound               // behind the last of them
        } else if let p = parent, let pi = index(of: p) {
            raw = subtree(at: pi).upperBound                 // an emptied folder: first row in
        } else {
            raw = entries.count
        }
        relocate(id, to: raw, parent: parent)
    }

    package mutating func edit(folder id: UUID, _ change: (inout Folder) -> Void) {
        guard let i = index(of: id), var f = entries[i].folder else { return }
        change(&f)
        if !f.collapsed || f.live == nil {
            for child in entries.indices where entries[child].parent == id {
                entries[child].liveArrival = nil
            }
        }
        entries[i].row = .folder(f)
    }

    package mutating func toggle(folder id: UUID) { edit(folder: id) { $0.collapsed.toggle() } }

    /// Opens every folder around a row, for one dropped beside a tab its closed folder keeps
    /// showing: the row would vanish into the folder otherwise.
    mutating func unfold(around id: String) {
        guard let i = index(of: id) else { return }
        for folder in ancestors(of: i) where self.folder(folder)?.collapsed == true {
            edit(folder: folder) { $0.collapsed = false }
        }
    }

    /// Bring the section in line with the tabs that are actually pinned: forget rows whose
    /// tab has gone, and take in any pinned tab nothing knows about yet — at the top level,
    /// at the end, which is where `TabStore.move` drops one.
    package mutating func sync(tabs live: [String]) {
        let known = Set(live)
        removeTabs { !known.contains($0) }
        let have = Set(tabs)
        for id in live where !have.contains(id) {
            entries.append(Entry(row: .tab(id), parent: nil))
        }
    }

    /// The rows re-laid in `order`, each staying in the folder it is in and each folder
    /// arriving with the first of its tabs. The other direction from `TabStore.applyOrder`:
    /// there the strip is put in the shape's order, here the shape is put in the strip's.
    /// Today needs both — a tidy lays the folders out and the strip follows, while a tidy's
    /// undo hands the strip a whole order back at once and the shape follows that.
    ///
    /// A folder `order` names no tab for is dropped, which is `removeEmptyFolders` said as a
    /// side effect rather than as a second pass.
    package mutating func relay(_ order: [String]) {
        var out: [Entry] = []
        var placed = Set<String>()
        for id in order {
            // `placed` is the guard, not a note: an order that names the same tab twice —
            // which `TidyTabs.order` cannot make but a caller handing over two runs can —
            // would otherwise write the row down twice and draw the tab twice.
            guard let i = index(of: id), entries[i].tab != nil,
                  placed.insert(id).inserted else { continue }
            // Outermost first, so a nested folder is written down inside the one it is in.
            for f in ancestors(of: i).reversed() where placed.insert(f.uuidString).inserted {
                if let j = index(of: f) { out.append(entries[j]) }
            }
            out.append(entries[i])
        }
        entries = out
    }

    /// Today's rule, which Pinned's is not: a folder with nothing left in it goes.
    ///
    /// ponytail: no empty-folder state in Today. A Today folder is a grouping of tabs that
    /// are still auto-archiving, so the last one leaving — swept, closed, cleared — is the
    /// end of the group, and there is nothing left for the row to be about. Pinned keeps its
    /// empty folders, because an empty folder there is a thing the user made on purpose.
    /// Ceiling: you cannot make an empty folder in Today and fill it later.
    package mutating func removeEmptyFolders() {
        for f in entries.compactMap(\.folder) where tabs(in: f.id).isEmpty { remove(folder: f.id) }
    }

    /// The same shape with every tab renamed — ids to urls on the way to disk, urls to ids
    /// on the way back. A tab the mapping has no answer for is dropped; an empty folder is
    /// kept, because an empty folder is a thing the user made on purpose.
    package func mapped(_ name: (String) -> String?) -> Pins {
        var out = Pins()
        for entry in entries {
            switch entry.row {
            case .folder: out.entries.append(entry)
            case .tab(let t):
                guard let renamed = name(t) else { continue }
                var translated = entry
                translated.row = .tab(renamed)
                out.entries.append(translated)
            }
        }
        return out
    }
}

// MARK: - The store's side

extension TabStore {
    /// Which shape a section's rows are arranged by. Two sections have one; Favourites is a
    /// grid of tiles, and there is nowhere in a grid for a folder row to go.
    ///
    /// A key path rather than a `switch` at every call site: the folder row, its menu, its
    /// drop target and every store action below are written once and told which instance to
    /// read and write.
    package static func shape(of kind: TabKind) -> ReferenceWritableKeyPath<TabStore, Pins>? {
        switch kind {
        case .pinned:    \.pins
        case .today:     \.todayShape
        case .favourite: nil
        }
    }

    /// Take in any tab that has just joined a section with a shape, and forget any that has
    /// left one. Called after every move, drop and close, so neither shape ever names a tab
    /// that is not in its section any more.
    package func syncShapes() {
        var nextPins = pins, nextToday = todayShape
        nextPins.sync(tabs: tabs.filter { $0.kind == .pinned }.map(\.id.uuidString))
        nextToday.sync(tabs: tabs.filter { $0.kind == .today }.map(\.id.uuidString))
        // Today only. See `Pins.removeEmptyFolders`.
        nextToday.removeEmptyFolders()
        if nextPins != pins { pins = nextPins }
        if nextToday != todayShape { todayShape = nextToday }
    }

    /// Put a section's run of the strip in the order the sidebar draws it. The section is
    /// drawn from its shape, but ⌃⇥, ⌘1…9 and "tab 3 of 9" all read `tabs`, and a list that
    /// tabs through in a different order from the one on screen is a bug you cannot see.
    package func applyOrder(_ kind: TabKind) {
        guard let shape = TabStore.shape(of: kind) else { return }
        // Every Today mutation ends here — a drop, a drag out of a folder, a tidy — so this
        // is where Today's own rule is settled: a folder with nothing left in it goes.
        // `syncShapes` says the same thing for the moves that do not come through here.
        if kind == .today {
            var pruned = todayShape
            pruned.removeEmptyFolders()
            if pruned != todayShape { todayShape = pruned }
        }
        // `uniquingKeysWith`, not `uniqueKeysWithValues`: an id the section somehow names
        // twice is a bug to survive, not one to trap the whole app on.
        let order = Dictionary(self[keyPath: shape].tabs.enumerated().map { ($0.element, $0.offset) },
                               uniquingKeysWith: { a, _ in a })
        let section = tabs.enumerated().filter { $0.element.kind == kind }
        let sorted = section.sorted {
            let a = order[$0.element.id.uuidString] ?? Int.max, b = order[$1.element.id.uuidString] ?? Int.max
            return a == b ? $0.offset < $1.offset : a < b          // sort() is not stable
        }
        // @Published emits even when a subscript is assigned the same tab. Building the
        // finished order locally avoids one sidebar invalidation per row on every drag
        // crossing, and an already ordered section needs no notification at all.
        var ordered = tabs
        for (slot, tab) in zip(section.map(\.offset), sorted.map(\.element)) { ordered[slot] = tab }
        guard ordered.map(\.id) != tabs.map(\.id) else { return }
        tabs = ordered
    }

    /// A drop on the strip, told to the section it landed in: a tab dropped on a row joins
    /// whatever folder that row is in, and one dragged out of a folder leaves it.
    func placeInShape(_ id: Tab.ID, onto target: Tab.ID, after: Bool) {
        guard !isTabLocked(id), !isTabLocked(target) else { return }
        syncShapes()
        guard let kind = tabs.first(where: { $0.id == id })?.kind,
              let shape = TabStore.shape(of: kind) else { return }
        var moved = self[keyPath: shape]
        let from = moved.folder(holding: id.uuidString)?.id
        moved.move(id.uuidString, next: target.uuidString, after: after)
        if moved.folder(holding: id.uuidString)?.id != from { moved.unfold(around: id.uuidString) }
        self[keyPath: shape] = moved
        applyOrder(kind)
    }

    /// The shape's half of "beside the opener". The strip move is `insertionIndexBeside`;
    /// this is the same move told to the section that is drawn from its shape, so the row
    /// lands after the opener and in whatever folder the opener sits in — and at the head of
    /// Today when the opener is a pinned row or a favourite, which is where the strip puts
    /// it. Without this the new tab draws at the bottom of the sidebar while ⌘1…9 has it
    /// beside its opener, and the next `applyOrder(.today)` drags the tab down to the bottom
    /// for real.
    ///
    /// Which of the three it is — including "leave it where `syncShapes` put it" for an
    /// opener that is nil or gone from this window — is `TabStore.rowBeside`, so the rule
    /// is proved beside `insertionIndexBeside` rather than trusted to a live window.
    func placeBeside(_ id: Tab.ID, opener: Tab.ID?) {
        syncShapes()        // the tab may be brand new to the shape; the opener never is
        switch TabStore.rowBeside(openerKind: tabs.first { $0.id == opener }?.kind) {
        case .leaveIt: break
        case .headOfToday: todayShape.insert(id.uuidString, after: nil)
        case .afterOpener:
            guard let opener else { return }
            if TabBranches.enabled,
               split(containing: opener) == nil, !isTabLocked(opener) {
                todayShape.insert(id.uuidString, after: opener.uuidString)
                todayShape.attachLink(id.uuidString, to: opener.uuidString)
            } else {
                let anchor = ungroupedAnchor(for: opener)
                todayShape.insert(id.uuidString, after: anchor)
                if anchor != opener.uuidString { applyOrder(.today) }
            }
        }
    }

    /// The section a shape stands for — what a tab dropped into one of its folders becomes.
    private func kind(of shape: ReferenceWritableKeyPath<TabStore, Pins>) -> TabKind {
        shape == \TabStore.todayShape ? .today : .pinned
    }

    /// Which section a folder is in — where a drag of it started. Nil for an id neither
    /// section knows, which is every folder of every other window. The `TabKind` version of
    /// the same question is `TabStore.shape(of:)`.
    func holder(of folder: UUID) -> ReferenceWritableKeyPath<TabStore, Pins>? {
        [\TabStore.pins, \TabStore.todayShape].first { self[keyPath: $0].folder(folder) != nil }
    }

    /// Whether a dragged folder may land in a section at all: its own always, the other one
    /// only when nothing else is filling it, or filling anything nested in it. Asked by the
    /// drop targets before they light up, so a live folder offers no target rather than
    /// landing and then explaining itself. Nor does an empty one over Today, which keeps no
    /// empty folders: the drop would delete it. See `Pins.removeEmptyFolders`.
    func canDrag(folder id: UUID, into shape: ReferenceWritableKeyPath<TabStore, Pins>) -> Bool {
        guard !isFolderLocked(id), let from = holder(of: id) else { return false }
        return from == shape || !self[keyPath: from].holdsLive(id)
            && (kind(of: shape) != .today || !self[keyPath: from].tabs(in: id).isEmpty)
    }

    /// A folder taken out of one section and put into the other: the folder, the tabs in it
    /// and the folders nested in it, in the order they were in. Nil when the drop cannot mean
    /// what it looks like — and then neither section is touched.
    ///
    /// ponytail: a live folder does not cross, and says nothing about it — nor does a plain
    /// folder carrying one. Its source is what fills it, and a copy of it in Today would be
    /// swept into the Library under the refresh that keeps putting the rows back.
    ///
    /// Pure, over the two values, so `selfcheck --pure` proves the whole move without a
    /// window: `move(folder:from:to:at:)` is this plus the tabs' kinds, the strip and the
    /// two saves.
    package nonisolated static func moved(folder id: UUID, from source: Pins, to dest: Pins,
                                  at spot: Pins.Spot) -> (from: Pins, to: Pins)? {
        guard !source.holdsLive(id) else { return nil }
        var from = source, to = dest
        var rows = from.lift(folder: id)
        // Pinned has no tree controls. Preserve the folder, not hidden Today rows.
        for i in rows.indices {
            rows[i].branch = nil
            rows[i].openedFrom = nil
            rows[i].folded = nil
        }
        guard !rows.isEmpty else { return nil }
        to.entries += rows              // at the end, at the top level; the `put` places it
        to.put(id.uuidString, at: spot)
        // `Pins` refuses a spot too deep for what the folder is carrying rather than clamping
        // it, and the refused row is left where it was grafted. Asked after the fact, because
        // refusing is what the value already knows how to do — and a folder that did not land
        // where it was let go is a drop that did not happen.
        guard let i = to.index(of: id), to.entries[i].parent == spot.parent else { return nil }
        return (from, to)
    }

    /// A whole folder dragged across the divider: from Today up into Pinned, or from Pinned
    /// back down into Today. The record and its rows change section together, and every tab in
    /// it takes the new kind — pinned it stops auto-archiving, un-pinned it starts again. The
    /// folder keeps its name, its glyph and whether it is folded.
    ///
    /// The toast's Undo is this same move, back to the spot the folder came out of: one folder
    /// undone rather than a snapshot of two whole sections written back over everything the
    /// user has done since. `TabStore.unpin` puts one row back the same way.
    @discardableResult
    package func move(folder id: UUID, from source: ReferenceWritableKeyPath<TabStore, Pins>,
              to dest: ReferenceWritableKeyPath<TabStore, Pins>, at spot: Pins.Spot,
              saying: Bool = true) -> Bool {
        guard canDrag(folder: id, into: dest), spot.parent.map({ !isFolderLocked($0) }) ?? true else { return false }
        let back = self[keyPath: source].spot(of: id.uuidString)
        let name = self[keyPath: source].folder(id)?.name ?? "folder"
        let moving = Set(self[keyPath: source].tabs(in: id))
        guard let shapes = TabStore.moved(folder: id, from: self[keyPath: source],
                                          to: self[keyPath: dest], at: spot) else { return false }
        let want = kind(of: dest)
        Motion.list {
            for tab in tabs where moving.contains(tab.id.uuidString) {
                tab.kind = want
            }
            // The rows have changed section, so the strip is grouped by section again before
            // either order is read off the shapes.
            normaliseSections()
            self[keyPath: source] = shapes.from
            self[keyPath: dest] = shapes.to
            for tab in tabs where moving.contains(tab.id.uuidString) && !isTabLocked(tab.id) {
                TidyHooks.refreshTitle(tab)
            }
            applyOrder(kind(of: source))
            applyOrder(want)
        }
        extensions.setNeedsSync()   // `pinned` changed
        savePins()
        guard saying else { return true }
        Toasts.show(want == .pinned ? "Folder pinned" : "Folder unpinned",
                    icon: .symbol(want == .pinned ? "pin" : "pin.slash"),
                    spoken: (want == .pinned ? "Pinned " : "Unpinned ") + name,
                    action: ("Undo", { [weak self] in
                        guard let self, let back else { return }
                        self.move(folder: id, from: dest, to: source,
                                  at: self[keyPath: source].landing(for: back), saying: false)
                    }), in: self)
        return true
    }

    /// A folder let go on a *section* rather than on a row of one: the space's name, the
    /// divider under Pinned, the New Tab row. It lands where a tab crossing the same divider
    /// lands — the end of Pinned, the head of Today. A folder let go on its own section has
    /// nowhere new to be and stays put.
    package func move(folder id: UUID, to shape: ReferenceWritableKeyPath<TabStore, Pins>) {
        guard let from = holder(of: id), from != shape else { return }
        move(folder: id, from: from, to: shape,
             at: Pins.Spot(parent: nil, index: kind(of: shape) == .today ? 0 : .max))
    }

    /// A tab dragged onto a folder row — or sent there by "Move to Folder", which is the
    /// same move without a drag.
    package func move(_ id: Tab.ID, into folder: UUID,
              in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isTabLocked(id), !isFolderLocked(folder) else { return }
        move(id, to: kind(of: shape))   // a Today tab pins itself into a pinned folder
        syncShapes()
        Motion.list {
            // Dropped into a folded folder the tab would simply vanish. Arc opens the
            // folder instead, so you can see where the thing you just moved went.
            self[keyPath: shape].edit(folder: folder) { $0.collapsed = false }
            self[keyPath: shape].move(id.uuidString, into: folder)
            applyOrder(kind(of: shape))
        }
        savePins()
        axAnnounce("Moved to \(self[keyPath: shape].folder(folder)?.name ?? "folder").")
    }

    /// Section headings and "Remove from Folder" land outside every folder, even when
    /// the tabs already belong to this section. Today takes the run at its head; Pinned
    /// takes it at its end. The whitespace below Today also takes the run at its end.
    /// Placing a run at the head backwards keeps its visible order.
    func dropAtSectionRoot(_ ids: [Tab.ID], into kind: TabKind, atEnd: Bool = false) {
        if sharingReady { SharedTabs.flush() }
        let live = ids.filter { id in !isTabLocked(id) && tabs.contains { $0.id == id } }
        guard !live.isEmpty else { return }
        movingTogether {
            live.forEach { move($0, to: kind) }
            guard let shape = TabStore.shape(of: kind) else { return }
            syncShapes()
            let atHead = kind == .today && !atEnd
            for id in atHead ? Array(live.reversed()) : live {
                self[keyPath: shape].put(id.uuidString,
                                        at: Pins.Spot(parent: nil, index: atHead ? 0 : .max))
            }
            applyOrder(kind)
            savePins()
        }
        axAnnounce("Moved to \(TabMenu.name(kind)).")
    }

    /// A tab dropped on the top or bottom edge of a folder row: beside the folder, not in
    /// it — and after it means after everything the folder holds.
    func drop(_ id: Tab.ID, beside folder: UUID, after: Bool,
              in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isTabLocked(id), !isFolderLocked(folder) else { return }
        move(id, to: kind(of: shape))
        syncShapes()
        Motion.list {
            self[keyPath: shape].move(id.uuidString, next: folder.uuidString, after: after)
            applyOrder(kind(of: shape))
        }
        savePins()
    }

    /// A folder row dragged among a section's rows — its own, or the other one, which is the
    /// move that crosses the divider.
    package func move(folder id: UUID, next to: String, after: Bool,
              in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isFolderLocked(id), lockedFolders(for: to).isEmpty else { return }
        // Dragged in from the other section: this shape has never heard of the folder, so
        // there is no row here to move and it is placed by where the drop was instead.
        if let from = holder(of: id), from != shape,
           let spot = self[keyPath: shape].spot(next: to, after: after) {
            if move(folder: id, from: from, to: shape, at: spot) {
                Motion.list { self[keyPath: shape].unfold(around: id.uuidString) }
                savePins()
            }
            return
        }
        Motion.list {
            var moved = self[keyPath: shape]
            moved.move(id.uuidString, next: to, after: after)
            moved.unfold(around: id.uuidString)
            self[keyPath: shape] = moved
            applyOrder(kind(of: shape))
        }
        savePins()
    }

    package func move(folder id: UUID, into parent: UUID,
              in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isFolderLocked(id), !isFolderLocked(parent) else { return }
        // From the other section: in at the end, which is where a drop on a folder's middle
        // lands anything. See `move(folder:next:after:in:)`. Opened only once something has
        // arrived — a drop the depth cap refuses leaves the folder as the drag found it.
        if let from = holder(of: id), from != shape {
            if move(folder: id, from: from, to: shape,
                    at: Pins.Spot(parent: parent, index: .max)) {
                Motion.list { self[keyPath: shape].edit(folder: parent) { $0.collapsed = false } }
                savePins()   // the fold is written down too
            }
            return
        }
        var moved = self[keyPath: shape]
        moved.move(id.uuidString, into: parent)
        guard moved.folder(holding: id.uuidString)?.id == parent else {
            axAnnounce("Folders nest \(Pins.maxDepth + 1) deep at most.")
            return
        }
        Motion.list {
            moved.edit(folder: parent) { $0.collapsed = false }   // see above
            self[keyPath: shape] = moved
            applyOrder(kind(of: shape))
        }
        savePins()
        axAnnounce("Moved to \(self[keyPath: shape].folder(parent)?.name ?? "folder").")
    }

    /// Arc's "New Folder": made where the click was, named in place. With a tab, that tab
    /// moves into it — right-clicking a pinned tab and asking for a folder means "put this
    /// in one", not "make an empty one somewhere".
    @discardableResult
    package func newFolder(from tab: Tab.ID? = nil, beside folder: UUID? = nil,
                   in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) -> Folder? {
        // Where the new folder goes: beside the row that was right-clicked, at that row's
        // own level, or at the end of the section when nothing was.
        let next = tab?.uuidString ?? folder?.uuidString
        guard next.map({ lockedFolders(for: $0).isEmpty }) ?? true else { return nil }
        // Asked before anything moves: pinning the tab and *then* finding there is no room
        // for a folder around it would leave the tab moved with nothing to show for it.
        guard self[keyPath: shape].canNestFolder(next: next) else {
            axAnnounce("Folders nest \(Pins.maxDepth + 1) deep at most.")
            return nil
        }
        if let tab { move(tab, to: kind(of: shape)) }
        syncShapes()
        let folder = Motion.list { () -> Folder? in
            let made = self[keyPath: shape].newFolder(next: next)
            if let made { self[keyPath: shape].unfold(around: made.id.uuidString) }
            if let made, let tab { self[keyPath: shape].move(tab.uuidString, into: made.id) }
            applyOrder(kind(of: shape))
            return made
        }
        savePins()
        renamingFolder = folder?.id
        if let folder { axAnnounce("New folder \(folder.name).") }
        return folder
    }

    /// The pinned tabs a closed folder keeps showing, as Arc does: the one on screen and every
    /// one with its page loaded. The current Space's pinned tabs never go to sleep, so a page
    /// left behind a closed folder would hold its memory with nothing to show for it. A split
    /// is one row, so one open pane shows it.
    static func openPins(_ tabs: [Tab], current: Tab.ID?, splits: [Split]) -> Set<String> {
        let pinned = tabs.filter { $0.kind == .pinned }
        var open = Set(pinned.filter { !$0.suspended || $0.id == current }.map(\.id))
        for split in splits where split.tabs.contains(where: open.contains) { open.formUnion(split.tabs) }
        return Set(open.map(\.uuidString))
    }
    var openPins: Set<String> { TabStore.openPins(tabs, current: current, splits: splits) }

    /// A pinned page loaded or went: its row comes out from under a closed folder, or goes
    /// back in. A tab does not publish to the sidebar by itself, and a swipe's captured
    /// preview of another Space draws the same rows.
    static func pinnedPageChanged(_ tab: Tab) {
        for store in all {
            let shape = store.tabs.contains { $0 === tab } ? store.pins
                : store.stashes.values.first { $0.tabs.contains { $0 === tab } }?.pins
            guard let shape, let i = shape.index(of: tab.id.uuidString),
                  shape.ancestors(of: i).contains(where: { shape.folder($0)?.collapsed == true }) else { continue }
            // Never in an animation of its own: this runs partway through `current`'s didSet,
            // where opening one makes SwiftUI draw the half-made switch. The list glides by
            // itself; see `SidebarRows.movedUnderClosedFolders`.
            store.sidebarPreviewInvalidated.send()
            store.dropFoldedSelection()
        }
    }

    /// Folding is a list change like any other, so the rows under it collapse and the ones
    /// below slide up rather than blinking out.
    package func toggleFolder(_ id: UUID, in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        if isFolderLocked(id) {
            unlockFolder(id) { [weak self] success in
                guard let self else { return }
                guard success, let currentShape = holder(of: id) else {
                    Toasts.show("Folder still locked", icon: .symbol("lock"), kind: .error, in: self); return
                }
                postponeFolderPreparation()
                Motion.list { self[keyPath: currentShape].edit(folder: id) { $0.collapsed = false } }
                savePins()
            }
            return
        }
        postponeFolderPreparation()
        Motion.list {
            self[keyPath: shape].toggle(folder: id)
            dropFoldedSelection()
        }
        savePins()
        // Unfolding a live folder refreshes it: what you are about to look at is the one
        // thing worth being up to date. Folding it does not — nobody is looking.
        if self[keyPath: shape].folder(id)?.collapsed == false {
            LiveFoldersHooks.expanded(profileID, id)
        }
    }

    /// Preview hosting trees share the input thread. Keep both their teardown and
    /// replacement outside disclosure, including the list spring's settling tail.
    func postponeFolderPreparation() {
        let settle = Motion.reduced ? 0 : Look.listSeconds * 2
        folderDisclosureSettles = ProcessInfo.processInfo.systemUptime + settle
        spaceGesture.monitor.postponePreparation(in: self, by: settle)
    }

    /// Arc's "Delete Folder": the folder goes, the tabs stay where they were sitting and
    /// simply become ordinary pinned rows. Nothing is closed — deleting a folder full of
    /// pages the user pinned on purpose is not something a menu item gets to do silently.
    package func deleteFolder(_ id: UUID, in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isFolderLocked(id) else { return }
        let name = self[keyPath: shape].folder(id)?.name ?? "folder"
        let kept = self[keyPath: shape].tabs(in: id).count
        let wasLive = self[keyPath: shape].folder(id)?.live != nil
        // In every window showing this Space, not just this one. Each holds its own copy of
        // the shape and each writes it back, so a window left holding the folder would put
        // it back on its next `savePins` — and a live folder that came back would start
        // filling itself again.
        for other in TabStore.all where other !== self && other.profileID == profileID
            && !other.isPrivate && !other.isLittle && other[keyPath: shape].folder(id) != nil {
            Motion.list {
                other[keyPath: shape].remove(folder: id)
                other.applyOrder(kind(of: shape))
            }
            other.savePins()
        }
        Motion.list {
            self[keyPath: shape].remove(folder: id)
            applyOrder(kind(of: shape))
        }
        savePins()
        // The one event that means a live folder is not coming back. Its rows stay, as
        // ordinary pinned tabs; what goes is the glyphs, so the map does not grow by one
        // entry per live folder ever made.
        if wasLive { LiveFoldersHooks.forgetFolder(profileID, id) }
        axAnnounce("Dissolved \(name). \(kept) tab\(kept == 1 ? "" : "s") kept in "
                   + TabMenu.name(kind(of: shape)) + ".")
    }

    /// "Archive all tabs in folder": the pages go to the Library and the folder is left
    /// empty. They have to leave Pinned first — a pinned tab is never archived, which is
    /// the whole difference between the sections.
    func archiveFolder(_ id: UUID, in shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins) {
        guard !isFolderLocked(id) else { return }
        leaving(self[keyPath: shape].tabs(in: id).compactMap(UUID.init(uuidString:))) { [weak self] in
            self?.archiveFolderNow(id, in: shape)
        }
    }

    private func archiveFolderNow(_ id: UUID, in shape: ReferenceWritableKeyPath<TabStore, Pins>) {
        guard !isFolderLocked(id), self[keyPath: shape].tabs(in: id).allSatisfy({
            lockedFolders(for: $0).isEmpty
        }) else { return }
        // A live folder stops being one. Archiving its tabs empties it, and a folder that
        // keeps itself filled would put every one of them straight back on the next refresh
        // — which is not something "Archive All Tabs in Folder" can be made to mean. The
        // folder stays, with its name and its place; it simply stops being told what to hold.
        if self[keyPath: shape].folder(id)?.live != nil {
            LiveFoldersHooks.stopKeepingFilled(profileID, id, false)
        }
        // Only what is still open: the shape is synced on every change, but a tab named here
        // and gone by the time the menu item is clicked must not be counted or announced.
        let live = self[keyPath: shape].tabs(in: id).compactMap(UUID.init(uuidString:))
            .filter { want in tabs.contains { $0.id == want } }
        // One animation and one write for the lot. `move(_:to:)` per tab would be one of
        // each per tab, and the rows would leave Pinned in separate frames. A Today folder's
        // rows are already in Today and simply stay where they are — what archives them is
        // the sweep below, exactly as for any other Today tab.
        Motion.list {
            for want in live where kind(of: shape) == .pinned {
                guard let i = tabs.firstIndex(where: { $0.id == want }) else { continue }
                let tab = tabs.remove(at: i)
                tab.kind = .today
                TidyHooks.refreshTitle(tab)
                tabs.insert(tab, at: TabStore.clampedDestination(
                    others: tabs.map(\.kind), moving: .today, to: 0))
            }
            syncShapes()
            // The rows that just left Pinned went to the *head* of the Today strip, and
            // `sync` takes a row it has not seen at the end of the section. Today is drawn
            // from its shape, so the shape follows the strip here — otherwise the next line
            // reads the shape back and drags them to the bottom.
            todayShape.relay(tabs.filter { $0.kind == .today }.map(\.id.uuidString))
            applyOrder(.pinned)
            applyOrder(.today)
        }
        savePins()
        archiveToday(live)
        announceArchived(live.count)
    }

    // MARK: Persistence

    /// ponytail: the section's shape in UserDefaults beside the urls it orders, one key per
    /// Space. A sidecar file (the way `Suspension.SpaceState` does it) would be the tidier
    /// home, but this is one `Data` of a few hundred bytes and the flat url list it belongs
    /// to already lives here. `forgetShape` is what takes a deleted Space's key with it.
    package nonisolated static func shapeKey(_ kind: TabKind = .pinned, space: UUID?, profileID: UUID) -> String {
        let name = kind == .today ? "todayShape" : "pinShape"
        return ProfileManager.defaultsKey(space.map { "\(name).\($0.uuidString)" } ?? name,
                                          profileID)
    }

    /// Both sections' shapes exactly as they sit in the defaults. Bytes rather than folders,
    /// because the one caller is `TabStore.fingerprint`, which has to notice *any* edit —
    /// see `Stash`.
    static func shapeData(space: UUID?, profileID: UUID) -> [Data?] {
        [TabKind.pinned, .today].map {
            UserDefaults.vane.data(forKey: shapeKey($0, space: space, profileID: profileID))
        }
    }

    /// A Space being deleted takes its folders with it; the key would otherwise sit in the
    /// defaults for the life of the profile, waiting for a Space id that will never come back.
    package static func forgetShape(space: UUID, profileID: UUID) {
        for key in spaceKeys(space, profileID: profileID) { UserDefaults.vaneState.removeObject(forKey: key) }
    }

    /// Everything the defaults hold about how a Space's tabs are arranged.
    package nonisolated static func spaceKeys(_ space: UUID, profileID: UUID) -> [String] {
        [shapeKey(.pinned, space: space, profileID: profileID), shapeKey(.today, space: space, profileID: profileID),
         splitsKey(space: space, profileID: profileID)]
    }

    /// Whether a window whose own Pinned section is empty is allowed to clear the saved
    /// shape. The same ownership test `restorePins` makes, said from the writing end:
    ///
    /// - a saved shape that still names tabs belongs to a window that has them. This one was
    ///   never handed the profile's rows — a second Space-less window — and clearing would
    ///   take that window's folders with it.
    /// - a saved shape naming no tabs is folders and nothing else. The last pinned tab has
    ///   left the Space, and leaving the key behind would have `adoptPins` rebuild those
    ///   folders, empty, at the next launch.
    /// - no saved shape at all is a fresh profile, and clearing nothing is what it wants.
    ///
    /// Pure, so `selfcheck --pure` can drive it without a defaults suite.
    package nonisolated static func clearsShape(saved: Pins?) -> Bool { saved?.tabs.isEmpty ?? true }

    /// nil for a Space that has never had folders in that section — and for junk in the key,
    /// which loads as "no folders" rather than as a failure to bring the Space up at all.
    package static func savedShape(_ kind: TabKind = .pinned, space: UUID?, profileID: UUID) -> Pins? {
        if kind != .favourite, let space,
           let saved = ProfileManager.shared.spaces(for: profileID).first(where: { $0.id == space }),
           let layout = saved.layout, layout.matches(saved), (try? layout.validate()) != nil {
            let urls = Dictionary(uniqueKeysWithValues: layout.tabs.map { ($0.id.uuidString, $0.savedURL.absoluteString) })
            return (kind == .pinned ? layout.pins : layout.today).mapped { urls[$0] }
        }
        guard let data = UserDefaults.vane.data(forKey: shapeKey(kind, space: space,
                                                                 profileID: profileID))
        else { return nil }
        return try? JSONDecoder().decode(Pins.self, from: data)
    }

    /// Both sections' folders, and the splits, written down beside the urls they arrange. Today's key is a
    /// second one of exactly the same shape, so a Space saved before Today had folders comes
    /// back with none — see `savedShape`.
    func saveShape() {
        guard !isPrivate, !isLittle else { return }
        saveShape(.pinned, \.pins)
        saveShape(.today, \.todayShape)
        if let id = currentSpaceID { TabStore.saveSplits(splits, of: tabs, space: id, profileID: profileID) }
    }

    /// The shape as it goes to disk: the same folders, with every tab named by the page it
    /// is on rather than by a `Tab.ID` that will not exist after a relaunch.
    private func saveShape(_ kind: TabKind, _ shape: ReferenceWritableKeyPath<TabStore, Pins>) {
        guard let id = currentSpaceID else { return }
        TabStore.saveShape(self[keyPath: shape], from: tabs, kind: kind, space: id,
                           profileID: profileID)
    }

    /// The same writer serves the visible strip and a Space kept alive in a stash. The
    /// latter may have navigated since it was put away, so its Today folder rows must be
    /// renamed to the current URLs before a profile move tears the stash down.
    static func saveShape(_ shape: Pins, from tabs: [Tab], kind: TabKind,
                          space: UUID, profileID: UUID, ownsSection: Bool = false) {
        let key = TabStore.shapeKey(kind, space: space, profileID: profileID)
        // A window whose Pinned section is empty may have nothing to say about the shape —
        // it can be one that was never handed the profile's rows — so it is asked whether
        // it is allowed to speak first. It used to be told to say nothing at all, and the
        // cost of that was the last pinned tab leaving a Space with the folders it was in
        // still written down: `adoptPins` rebuilt them, empty, at the next launch. Undoing a
        // tidy on a window that had no pins to begin with hit it every time.
        if shape.entries.isEmpty {
            if ownsSection || TabStore.clearsShape(saved: TabStore.savedShape(kind, space: space,
                                                                              profileID: profileID)) {
                UserDefaults.vaneState.removeObject(forKey: key)
            }
            return
        }
        let byID = Dictionary(tabs.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        // `pinnedURL`, like `savePins`: the shape and the list must name a row by the same url,
        // or `pinOrder` cannot put a wandered row back in its folder. See `Tab.homeURL`.
        let named = shape.mapped { byID[$0].flatMap { TabStore.pinURL($0.pinnedURL) } }
        // Nothing but loose tabs is nothing worth writing: an empty shape is what a fresh
        // profile has, and leaving the key absent keeps `savedShape` honest about that.
        guard named.entries.contains(where: { $0.folder != nil || $0.openedFrom != nil }) else {
            UserDefaults.vaneState.removeObject(forKey: key)
            return
        }
        UserDefaults.vaneState.set(try? JSONEncoder().encode(named), forKey: key)
    }

    /// The pinned urls in the order the saved shape draws them, with anything the shape has
    /// never heard of after — a tab another window moved into this Space while it was shut.
package nonisolated static func pinOrder(shape: Pins?, urls: [URL]) -> [URL] {
        guard let shape else { return urls }
        // Counted, not a Set: two pinned tabs can sit on the same page, and matching by
        // membership alone either drops the second one or invents one the window has not got.
        var left: [String: Int] = [:]
        for u in urls { left[u.absoluteString, default: 0] += 1 }
        var ordered: [URL] = []
        for name in shape.tabs {
            guard let n = left[name], n > 0, let url = URL(string: name) else { continue }
            left[name] = n - 1
            ordered.append(url)
        }
        var tail: [URL] = []
        for u in urls {
            guard let n = left[u.absoluteString], n > 0 else { continue }
            left[u.absoluteString] = n - 1
            tail.append(u)
        }
        return ordered + tail
    }

    /// The saved shape with every url replaced by the tab restored for it, in order, and any
    /// tab the shape has never heard of taken in at the end.
    ///
    /// The name is the url the tab was **opened with**, not the one it has now. A restored
    /// tab is normally parked, and a parked tab answers `currentURL` before it has loaded
    /// anything — but with `Prefs.suspendTabs` off it is handed straight to `go(url)`, and
    /// `WKWebView.url` is still nil when this runs. Keying on `currentURL` there matched
    /// nothing and dropped every folder in the section, on every launch.
    ///
    /// Pure, over strings, so `selfcheck --pure` can prove that without a window or a `Tab`.
    package nonisolated static func adopted(_ saved: Pins?, opened: [(url: String, id: String)]) -> Pins {
        var byURL: [String: [String]] = [:]
        for o in opened { byURL[o.url, default: []].append(o.id) }
        // Counted off one at a time, so two tabs on the same page land in the folders they
        // were each in rather than both in the first one's.
        var out = (saved ?? Pins()).mapped { url in
            guard var waiting = byURL[url], !waiting.isEmpty else { return nil }
            let id = waiting.removeFirst()
            byURL[url] = waiting
            return id
        }
        out.sync(tabs: opened.map(\.id))
        return out
    }

    /// Rebuild the live shape once the tabs exist, each named by the url it was opened with.
    func adopt(_ shape: ReferenceWritableKeyPath<TabStore, Pins>, saved: Pins?,
               tabs made: [(url: URL, tab: Tab)]) {
        self[keyPath: shape] = TabStore.adopted(
            saved, opened: made.map { ($0.url.absoluteString, $0.tab.id.uuidString) })
    }

    /// The Today section's folders, once its tabs exist. The urls came back in the order the
    /// Space wrote them — which is the order the shape drew them — so there is no `pinOrder`
    /// to do here, only the names to translate and the rows to take in.
    ///
    /// A Space with nothing under the Today key loads as loose tabs and no folders, and so
    /// does one whose key holds junk: `savedShape` hands back nil for both.
    func adoptTodayShape(tabs made: [(url: URL, tab: Tab)]) {
        let saved = isPrivate || isLittle ? nil
            : TabStore.savedShape(.today, space: currentSpaceID, profileID: profileID)
        adopt(\.todayShape, saved: saved, tabs: made)
        // A folder whose every tab has gone from the Space since it was written down.
        todayShape.removeEmptyFolders()
        applyOrder(.today)
    }

    /// Everything a window has to do to bring the Pinned section up: the tabs, in the saved
    /// order, and the folders around them.
    @discardableResult
    func restorePins(urls: [URL], parked: [String: Parked], reusing open: [Tab] = []) -> [Tab] {
        // Only a window that was actually handed the pinned rows owns the section. A private
        // window and a Little Arc are handed none by design, and so is the second Space-less
        // window of a profile — reading the shape in any of them would draw the folders as
        // empty rows, and the next `saveShape` would write that folder-only shape back over
        // the real one, losing every membership in it.
        let saved = isPrivate || isLittle ? nil
            : TabStore.savedShape(space: currentSpaceID, profileID: profileID)
        let shape = urls.isEmpty && saved?.tabs.isEmpty == false ? nil : saved
        let order = TabStore.pinOrder(shape: shape, urls: urls)
        let made = restore(order, as: .pinned, parked: parked,
                           unnamed: shape?.inLiveFolders ?? [], reusing: open)
        adopt(\.pins, saved: shape, tabs: zip(order, made).map { (url: $0, tab: $1) })
        return made
    }
}

// MARK: - Views

/// A folder's name while it is being renamed. The tab version lives in `Rename.swift` and is
/// tied to a `Tab`'s page title; a folder has no page, so the rule is shorter: what is typed
/// is the name, and nothing typed keeps the one it had.
struct FolderNameField: View {
    @ObservedObject var store: TabStore
    let folder: Folder
    /// Which section's shape the name is written into — Pinned's or Today's.
    var shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins
    @State private var draft = ""
    @State private var done = false
    /// Whether this field ever held the caret. A field that never did holds the name the
    /// folder had when it was built, and committing that would quietly undo a rename made
    /// in the meantime — which is exactly what happened when the collapse animation left a
    /// second, stale field behind.
    @State private var armed = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Folder name", text: $draft)
            .textFieldStyle(.plain)
            .font(Look.folderTitle)
            .foregroundStyle(Look.inkPrimary)
            .focused($focused)
            .onSubmit { commit() }
            .onExitCommand { cancel() }
            .onAppear { draft = folder.shownName }
            // Focus on the *next* turn, not inside `onAppear`. A click on a folder row also
            // folds it, so the rename starts while the list animation that click began is
            // still running — and a focus request made in that frame is dropped, leaving a
            // field nothing can be typed into. `RenameField` has no such race: clicking a
            // tab row only selects it.
            .task { focused = true }
            .onChange(of: focused) { _, now in
                if now { armed = true } else if armed { commit() }
            }
            .onDisappear { if armed { commit() } }
            .accessibilityLabel("Folder name")
            .accessibilityHint("Return renames the folder, Escape keeps its current name.")
    }

    private func commit() {
        guard !done else { return }
        done = true
        defer { leave() }
        guard let name = TabActions.cleanName(draft), name != folder.shownName else { return }
        store[keyPath: shape].edit(folder: folder.id) { $0.name = folder.named(name) }
        store.savePins()
        axAnnounce("Renamed to \(name).")
    }

    private func cancel() {
        done = true
        leave()
    }

    private func leave() {
        guard store.renamingFolder == folder.id else { return }
        store.renamingFolder = nil
        store.focusPage()
    }
}

/// Arc's "Change Icon": popover content, built only while it is open. The grid and emoji
/// field live in VaneSpaceTools (`SidebarToolsHooks.folderIcons`).
struct FolderIcons: View {
    let store: TabStore
    let folder: Folder
    /// See `FolderNameField.shape`.
    var shape: ReferenceWritableKeyPath<TabStore, Pins> = \.pins

    var body: some View { SidebarToolsHooks.folderIcons(store, folder, shape) }
}
