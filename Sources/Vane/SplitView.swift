import AppKit
import SwiftUI
import WebKit

// MARK: - The model

/// A split view: two to four tabs shown side by side inside one page card, and *one* row in
/// the sidebar. Arc's split is not a window arrangement — it is a tab that happens to hold
/// several pages, which is why it moves, closes and comes back as one thing.
///
/// Pure and id-only: no `Tab`, no view, no store. Everything that needs a live tab is in the `TabStore` extension
/// further down.
package struct Split: Equatable, Sendable {
    /// Arc's ceiling, and a real one: a fifth pane on a 1280pt card is 250pt of page, which
    /// is under most sites' own minimum width.
    package static let maxPanes = 4

    /// Every route that tries a fifth pane says no the same way: spoken, and the green
    /// top-right notice Battery Saver uses, in the window that asked.
    @MainActor static func refuseFull(in store: TabStore) {
        axAnnounce("Cannot add new pane. Split View holds up to \(maxPanes) tabs.")
        let id = UUID()
        store.splitFullNotice = id
        Task { @MainActor [weak store] in
            try? await Task.sleep(for: .seconds(3))
            if store?.splitFullNotice == id { store?.splitFullNotice = nil }
        }
    }
    /// The smallest share of the card a pane can be dragged down to.
    static let minimumPane = 0.15

    /// The panes, in the order they are drawn. Never fewer than two — one pane is a plain
    /// tab, and `removing` says so by handing back nil.
    package private(set) var tabs: [UUID]
    /// Top-and-bottom rather than side-by-side. Horizontal is Arc's default; a drop on the
    /// card's top or bottom edge is what asks for the other one.
    package var vertical: Bool
    /// The pane ⌘L, the address pill and the keyboard act on, as an index. Kept here rather
    /// than read off `TabStore.current` alone so that leaving the split for another tab and
    /// coming back lands on the pane the user was last in.
    package private(set) var active: Int
    /// Each pane's share of the card, in order, summing to 1.
    package private(set) var weights: [Double]

    /// Nil for anything that is not a split: fewer than two distinct panes. Duplicates are
    /// dropped rather than rejected — the same tab cannot be two panes of one split.
    package init?(tabs: [UUID], vertical: Bool = false) {
        var unique: [UUID] = []
        for id in tabs where !unique.contains(id) { unique.append(id) }
        guard unique.count >= 2 else { return nil }
        self.tabs = Array(unique.prefix(Split.maxPanes))
        self.vertical = vertical
        self.active = 0
        self.weights = Split.equal(self.tabs.count)
    }

    static func equal(_ n: Int) -> [Double] {
        guard n > 0 else { return [] }
        return Array(repeating: 1 / Double(n), count: n)
    }

    /// Weights that always sum to 1, whatever arithmetic produced them.
    package static func normalised(_ w: [Double]) -> [Double] {
        let sum = w.reduce(0, +)
        guard sum > 0 else { return equal(w.count) }
        return w.map { $0 / sum }
    }

    package var activeTab: UUID { tabs[min(max(active, 0), tabs.count - 1)] }
    var isFull: Bool { tabs.count >= Split.maxPanes }
    package func contains(_ id: UUID) -> Bool { tabs.contains(id) }

    /// Whose place in the strip a split's one row stands in: the first of its panes to
    /// appear there, skipping favourites (a tile, not a row — see `TabStore.leadPane`), and
    /// falling back to its first pane when every one of them is a favourite.
    ///
    /// Pure, and the only statement of the rule: `TabStore.leadPane` is the store's wrapper,
    /// `StripRow` draws the row for the id it returns, and `TabStore.hasRow` leaves every
    /// other pane out of a section's order. Three readers of one rule, held here rather than
    /// written out three times and left to drift — a pane a selection can reach but the
    /// sidebar never drew is a bulk action over pages the user was not shown.
    static func lead(of panes: [UUID], strip: [(id: UUID, kind: TabKind)]) -> UUID? {
        strip.first { panes.contains($0.id) && $0.kind != .favourite }?.id ?? panes.first
    }

    /// A pane joins beside `anchor` — the pane the user asked from — and takes focus, the
    /// way Arc slides the new page in next to the one it came from. `side` says which beside:
    /// dropping a tab on the left half of a row puts it in front of the anchor, the right
    /// half behind it. A full split, or a tab that is already a pane, changes nothing.
    func adding(_ id: UUID, after anchor: UUID? = nil, side: Landing.Side = .trailing) -> Split {
        guard !isFull, !tabs.contains(id) else { return self }
        var out = self
        let here = anchor.flatMap { tabs.firstIndex(of: $0) }
        let at = side == .leading ? here ?? 0 : here.map { $0 + 1 } ?? tabs.count
        out.tabs.insert(id, at: at)
        out.active = at
        out.weights = Split.equal(out.tabs.count)
        return out
    }


    /// A pane carried to another gap between panes, 0 the front and `tabs.count` the end.
    /// Its share of the card goes with it, and it keeps the focus.
    func moving(_ id: UUID, to gap: Int) -> Split {
        guard let i = tabs.firstIndex(of: id) else { return self }
        var out = self
        out.tabs.remove(at: i)
        let w = out.weights.remove(at: i)
        let at = min(max(0, gap > i ? gap - 1 : gap), out.tabs.count)
        out.tabs.insert(id, at: at)
        out.weights.insert(w, at: at)
        out.active = at
        return out
    }

    /// A pane carried to the card's other axis — its top or bottom edge of a side-by-side
    /// split, the side edges of a stacked one: the split turns over with that pane first or
    /// last, and the panes share the card evenly again.
    func restacking(_ id: UUID, first: Bool) -> Split {
        guard let i = tabs.firstIndex(of: id) else { return self }
        var out = self
        out.tabs.remove(at: i)
        if first { out.tabs.insert(id, at: 0) } else { out.tabs.append(id) }
        out.vertical.toggle()
        out.weights = Split.equal(out.tabs.count)
        out.active = first ? 0 : out.tabs.count - 1
        return out
    }

    /// One pane leaves. Nil when a single pane would be left: a split of one is a plain tab,
    /// and the caller is the one that has to make it one again.
    func removing(_ id: UUID) -> Split? {
        guard let i = tabs.firstIndex(of: id) else { return self }
        guard tabs.count > 2 else { return nil }
        var out = self
        out.tabs.remove(at: i)
        out.weights = Split.normalised(weights.enumerated().filter { $0.offset != i }.map(\.element))
        out.active = min(active > i ? active - 1 : active, out.tabs.count - 1)
        return out
    }

    package func focusing(_ id: UUID) -> Split {
        guard let i = tabs.firstIndex(of: id) else { return self }
        var out = self
        out.active = i
        return out
    }

    /// ⌃⇧N: the next pane along, wrapping round the end.
    func next() -> Split {
        var out = self
        out.active = (active + 1) % tabs.count
        return out
    }

    /// "Swap": the panes change places. With more than two it is a flip, which is the only
    /// reading of "swap" that needs no second argument — and it is what Arc's own Swap does
    /// to a three-pane split.
    func swapped() -> Split {
        var out = self
        out.tabs.reverse()
        out.weights.reverse()
        out.active = tabs.count - 1 - active
        return out
    }

    /// Dragging the divider between panes `i` and `i + 1`. `base` is the weights the drag
    /// started from, so a live drag stays absolute rather than accumulating its own rounding,
    /// and neither neighbour can be pushed under `minimumPane`.
    static func resized(_ base: [Double], divider i: Int, by delta: Double) -> [Double] {
        guard base.indices.contains(i), base.indices.contains(i + 1) else { return base }
        let d = min(max(delta, minimumPane - base[i]), base[i + 1] - minimumPane)
        var out = base
        out[i] += d
        out[i + 1] -= d
        return out
    }

    package func withWeights(_ weights: [Double]) -> Split {
        guard weights.count == tabs.count, weights.allSatisfy({ $0.isFinite && $0 > 0 }) else { return self }
        var out = self
        out.weights = Self.normalised(weights)
        return out
    }

    func resized(divider i: Int, from base: [Double], by delta: Double) -> Split {
        var out = self
        out.weights = Split.resized(base, divider: i, by: delta)
        return out
    }

    // MARK: Drop slots

    /// Where a tab dropped on the page card lands: the gap before pane `index`, along the
    /// axis `vertical` names (`index == tabs.count` is after the last pane).
    package struct Slot: Equatable, Sendable {
        package var vertical: Bool
        var index: Int
    }

    /// Every point of the page answers, as in Arc. A plain page splits side by side unless
    /// the point is in its top or bottom band; a split takes the pane boundary nearest the
    /// point along its own axis, ends included. Points are SwiftUI's (y down from the top).
    static func slot(at p: CGPoint, in size: CGSize, split: Split?) -> Slot? {
        guard size.width > 0, size.height > 0 else { return nil }
        let x = p.x / size.width, y = p.y / size.height
        guard let split else {
            let band = min(y, 1 - y)
            if band <= Look.splitDropBand && band < min(x, 1 - x) { return Slot(vertical: true, index: y < 0.5 ? 0 : 1) }
            return Slot(vertical: false, index: x < 0.5 ? 0 : 1)
        }
        let along = split.vertical ? y : x
        var edges: [Double] = [0]
        for w in split.weights { edges.append(edges[edges.count - 1] + w) }
        let index = edges.indices.min { abs(edges[$0] - along) < abs(edges[$1] - along) } ?? 0
        return Slot(vertical: split.vertical, index: index)
    }

    // MARK: Session

    /// How a split is written into the session. By url, not by id: a tab's id is made fresh
    /// on every launch, and the session file already keys everything it knows about a tab by
    /// its url. Same ceiling as `Session.parked` — the same page open in two windows' panes
    /// comes back once per window, which nobody has ever noticed.
    /// Consume each URL occurrence as it is matched, including duplicates inside one
    /// split. The caller commits reservations only after the split is valid.
    static func restoredIDs(urls: [String], candidates: [(id: UUID, url: String)],
                            taken: Set<UUID>) -> [UUID] {
        var used = taken
        return urls.compactMap { url in
            guard let match = candidates.first(where: { $0.url == url && !used.contains($0.id) }) else { return nil }
            used.insert(match.id)
            return match.id
        }
    }

    /// v4 names panes by the restored tab identities. Unknown or already-consumed ids are
    /// omitted so the caller's existing `Split` validation rejects an incomplete group.
    static func restoredIDs(ids: [String], candidates: Set<UUID>,
                            taken: Set<UUID>) -> [UUID] {
        var used = taken
        return ids.compactMap { value in
            guard let id = UUID(uuidString: value), candidates.contains(id), !used.contains(id)
            else { return nil }
            used.insert(id)
            return id
        }
    }

    package struct Saved: Codable, Equatable, Sendable {
        package var urls: [String]
        package var vertical: Bool
        package var active: Int
        package var ids: [String]?
        package var weights: [Double]?

        package init(urls: [String], vertical: Bool, active: Int, ids: [String]? = nil, weights: [Double]? = nil) {
            self.urls = urls
            self.vertical = vertical
            self.active = active
            self.ids = ids
            self.weights = weights
        }
    }
}

// MARK: - The store's splits

/// The window's splits. Kept as ids so a split survives a tab moving section, being renamed
/// or being suspended; `TabStore.splits` is the storage and this is everything done to it.
///
/// ponytail: a flat array searched linearly. A window with more than a handful of splits is
/// not a thing, and a dictionary keyed by tab id would need two entries per pane kept honest.
@MainActor extension TabStore {

    package func split(containing id: Tab.ID) -> Split? {
        splits.first { $0.contains(id) && $0.tabs.allSatisfy { !isTabLocked($0) } }
    }

    /// The split the user is in right now, if any: the one holding the selected tab.
    package var activeSplit: Split? { current.flatMap { split(containing: $0) } }

    /// Which of a split's panes owns its sidebar row — the first one in the strip, so the row
    /// stays where the user's eye already is when panes are added or swapped.
    ///
    /// A favourite is skipped: it is drawn as a tile in the grid rather than as a row, and a
    /// split led by one would have had its row swallowed by a tile that is already there.
    /// ponytail: the tile stays as it was, so a split holding a favourite reads as a tile
    /// *and* a row. That is the honest picture — a favourite is a place that is always in the
    /// grid, and it happens to also be a pane right now.
    /// A split of nothing but favourites falls back to its first pane, so the row exists
    /// beside the tiles rather than the split having no way back into it at all.
    func leadPane(_ split: Split) -> Tab.ID? {
        Split.lead(of: split.tabs, strip: tabs.map { ($0.id, $0.kind) })
    }

    /// Splits are disjoint, so any pane that was in the old one names it. `key` is a tab the
    /// caller knows is in both — the anchor a pane joined beside, or the pane it started from
    /// — because a grown split's own active pane is by definition not in the old one.
    private func replace(_ split: Split, keyedOn key: Tab.ID) {
        guard let i = splits.firstIndex(where: { $0.contains(key) }) else { return }
        splits[i] = split
    }

    /// ⌃⇧= "Add Split View": a new pane beside the current tab, with the command bar up in
    /// `.address` so the next thing typed loads *into the new pane*.
    package func addSplit(side: Landing.Side = .trailing) {
        // A Little Arc is one page in a window with no sidebar: it has nowhere to draw a
        // split's row and nothing to split with. The menu already targets `Windows.main`;
        // this is the same refusal said where every other route has to pass it too.
        guard !isLittle, let anchor = current else { return }
        guard split(containing: anchor)?.isFull != true else {
            Split.refuseFull(in: self)
            return
        }
        guard !splitLocked([anchor]) else { return }
        let fresh = newBlankTab()          // appends, and takes focus
        addPane(fresh.id, beside: anchor, side: side)
        palette = .address
    }

    /// Option-click on a webpage link. Check capacity before making a tab: a full
    /// split must not leave an unattached tab behind or navigate its source away.
    func openLinkInSplit(_ url: URL, beside anchor: Tab.ID) {
        guard !isLittle, tabs.contains(where: { $0.id == anchor }) else { return }
        guard split(containing: anchor)?.isFull != true else {
            Split.refuseFull(in: self)
            return
        }
        guard !splitLocked([anchor]) else { return }
        let fresh = newTabBeside(anchor, focus: false)
        fresh.go(url)
        addPane(fresh.id, beside: anchor)
    }

    /// Whether one of these is a pane of a split a locked folder hides; says so when it is.
    private func splitLocked(_ ids: [Tab.ID]) -> Bool {
        guard ids.contains(where: { pane in
            split(containing: pane) == nil && splits.contains { $0.contains(pane) }
        }) else { return false }
        Toasts.show("Unlock the folder with this tab’s split first", kind: .info, in: self)
        return true
    }

    /// The context menu's "Add Split View" / "Add to Split", ⌥-click on a row, and a drop on
    /// the page card: `id` becomes a pane beside the tab the user is looking at. `side` is
    /// which beside — the half of the row a drop landed on (see `Landing.side`); everything
    /// that has no pointer behind it takes the default and joins after the anchor.
    package func addPane(_ id: Tab.ID, beside anchor: Tab.ID? = nil, at end: Split.Slot? = nil,
                 side: Landing.Side = .trailing) {
        let anchor = anchor ?? current
        // A drag can bring a tab from another window: a pane this store does not hold draws nothing.
        guard tabs.contains(where: { $0.id == id }) else { return }
        // Nothing on screen to stand beside: it is shown by itself.
        guard let anchor else { current = id; focusPage(); return }
        guard anchor != id else { return }
        // Still a pane of a split hidden by a locked folder: leaving it would put the locked
        // pane on screen, and staying would leave the tab in two splits.
        guard !splitLocked([id, anchor]) else { return }
        if let existing = split(containing: anchor) {
            // Already a pane of this very split: the ask is only to look at it.
            guard !existing.contains(id) else { focusPane(id); return }
            guard !existing.isFull else {
                Split.refuseFull(in: self)
                return
            }
            // A pane that is already in *another* split leaves that one first.
            if split(containing: id) != nil { dropPane(id) }
            let grown = existing.adding(id, after: anchor, side: side)
            replace(grown, keyedOn: anchor)
            current = grown.activeTab
        } else {
            if split(containing: id) != nil { dropPane(id) }
            let front = end.map { $0.index == 0 } ?? (side == .leading)
            guard var made = Split(tabs: front ? [id, anchor] : [anchor, id]) else { return }
            // A drop on an edge of the card asked for an orientation; everything else takes
            // the one Settings ▸ General says new splits have.
            made.vertical = end?.vertical ?? Prefs.stackSplits
            made = made.focusing(id)
            splits.append(made)
            current = id
        }
        // The pane beside it stays on screen, so its page would keep the keyboard.
        let holder = window?.firstResponder as? NSView
        focusPage(from: tabs.first { tab in
            tab.existingWeb.map { holder?.isDescendant(of: $0) == true } ?? false
        }?.existingWeb)
        axAnnounce("Added to split view.")
    }

    /// A tab has gone — closed, or moved into another split. Its pane goes with it, and a
    /// split left holding one tab stops being a split at all. Returns the pane to focus when
    /// the tab that left was the one being shown, so `close` can prefer it to its own answer.
    @discardableResult
    func dropPane(_ id: Tab.ID) -> Tab.ID? {
        guard let i = splits.firstIndex(where: { $0.contains(id) }),
              let gone = splits[i].tabs.firstIndex(of: id) else { return nil }
        let vertical = splits[i].vertical
        touch([id])
        if let shrunk = splits[i].removing(id) {
            splits[i] = shrunk
            PageDropPreview.shared.close(Split.Slot(vertical: vertical, index: gone),
                                         leaving: shrunk.tabs, in: self)
            return shrunk.activeTab
        }
        // One pane left: it is a plain tab again, and it has been on screen the whole time.
        let survivor = splits[i].tabs.first { $0 != id }
        if let survivor { PageDropPreview.shared.reveal(survivor, from: splits[i], in: self) }
        splits.remove(at: i)
        touch([survivor].compactMap { $0 })
        return survivor
    }

    /// "Close Split View": the split goes, and every tab in it goes as a *pane* — a Today
    /// pane closes, a pinned pane leaves the split and stays a pinned row, exactly as the
    /// split row's × already does for a pane that is not the last one.
    ///
    /// The ids are snapshotted and each close is told it is a pane, because the split does
    /// not survive its own dissolution: `dropPane` folds a split back into a plain tab at
    /// two panes, so by the time the last id came round `split(containing:)` said no, and a
    /// pinned last pane unloaded — or, parked, unpinned itself with an Undo toast — and sat
    /// there in a split that was still on screen. Three panes had the same last step.
    func closeSplit(_ split: Split) {
        leaving(tabs.filter { split.contains($0.id) && closingDrops($0, asPane: true) }) { [weak self] in
            for id in split.tabs { self?.archiveNow(id, asPane: true) }
        }
    }

    /// ⌃⇧− "Remove Split": the pane you are in closes, exactly as ⌘W would close it.
    package func removeSplitPane() {
        guard !isLittle, let split = activeSplit, let id = current,
              split.contains(id) else { return }
        archive(id)
    }

    /// ⌃⇧N: focus moves to the next pane, wrapping.
    package func focusNextPane() {
        guard !isLittle, let split = activeSplit, let here = current else { return }
        let moved = split.focusing(here).next()
        focusPane(moved.activeTab)
        axAnnounce("Pane \(moved.active + 1) of \(moved.tabs.count).")
    }

    /// Clicking a pane, or the sidebar row coming back to the split it was last in. Cheap on
    /// purpose: the click monitor calls it on every mouse-down inside a pane, and setting
    /// `current` wakes a tab and re-syncs the extension host.
    package func focusPane(_ id: Tab.ID) {
        if let split = split(containing: id), split.activeTab != id {
            replace(split.focusing(id), keyedOn: id)
        }
        guard current != id else { return }
        // Both pages stay on screen, so the one being left would keep the keyboard.
        let previousPage = activePageResponder
        current = id
        focusPage(from: previousPage)
    }

    /// "Separate All Tabs": the split dissolves and its panes go back to being ordinary rows.
    /// Nothing closes — this is the opposite of Remove Split, not a tidier spelling of it.
    package func separateSplit(_ split: Split) {
        if let current, split.contains(current) { PageDropPreview.shared.reveal(current, from: split, in: self) }
        // The sidebar's split row comes apart into its rows rather than swapping at once.
        Motion.list { splits.removeAll { $0.tabs == split.tabs } }
        touch(split.tabs)
        axAnnounce("Separated \(split.tabs.count) tabs.")
    }

    /// A tab that has just stopped being a pane has been on screen all along, but its idle
    /// clock says otherwise — `lastActive` only moves when a tab is *selected*, and a pane
    /// beside the selected one is never selected. Without this the next sweep suspends it and
    /// the row the user is looking at goes blank.
    private func touch(_ ids: [Tab.ID]) {
        for id in ids { tabs.first { $0.id == id }?.lastActive = .now }
    }

    /// "Convert to Horizontal/Vertical Split": side by side becomes top and bottom, and back.
    /// Reads the split live: a menu can hold a copy from before the last turn, and toggling
    /// that copy would turn the split back rather than over.
    func rotateSplit(_ split: Split) {
        guard let live = self.split(containing: split.activeTab) else { return }
        var turned = live
        turned.vertical.toggle()
        replace(turned, keyedOn: split.activeTab)
        axAnnounce(turned.vertical ? "Vertical split." : "Horizontal split.")
    }

    /// "Swap": the panes change places. Named rather than assumed, so the sidebar row's own
    /// menu can swap a split the keyboard is not currently in.
    package func swapPanes(_ split: Split? = nil) {
        // Live, as in `rotateSplit`.
        guard let split = split ?? activeSplit, let live = self.split(containing: split.activeTab) else { return }
        replace(live.swapped(), keyedOn: split.activeTab)
    }

    func resizeSplit(divider: Int, from base: [Double], by delta: Double) {
        guard let split = activeSplit, let here = current else { return }
        replace(split.resized(divider: divider, from: base, by: delta), keyedOn: here)
    }

    /// A pane dragged by its strip to another gap in its own split.
    /// A pane dragged by its strip within its own split: to another gap, or to the far
    /// axis, which turns the split over.
    func movePane(_ id: Tab.ID, to slot: Split.Slot) {
        guard let split = split(containing: id) else { return }
        replace(slot.vertical == split.vertical ? split.moving(id, to: slot.index)
                : split.restacking(id, first: slot.index == 0), keyedOn: id)
        current = id
    }

    /// Install weights a buffered divider drag has already painted for.
    func setSplitWeights(_ weights: [Double]) {
        guard let split = activeSplit, let here = current else { return }
        replace(split.withWeights(weights), keyedOn: here)
    }

    // MARK: Session

    /// The window's splits as the session file holds them. A pane with no url of its own —
    /// the blank tab ⌃⇧= just made, never navigated — is left out rather than taking the
    /// whole split with it; a split of one is not a split, and that one is written down as
    /// the plain tab it will come back as.
    var savedSplits: [Split.Saved] { TabStore.saved(splits, of: tabs) }

    private static func saved(_ splits: [Split], of tabs: [Tab]) -> [Split.Saved] {
        splits.compactMap { split in
            // Kept as (pane index, url) pairs rather than urls alone: dropping a blank pane
            // shifts every pane after it, and `active` is an index into the panes.
            let kept: [(pane: Int, url: String)] = split.tabs.enumerated().compactMap { i, id in
                // Nor is a pane the session leaves out, or the rest would not fit it any more.
                // A pin on a page that can't come back is named by its home, as in the session.
                guard let tab = tabs.first(where: { $0.id == id }),
                      let url = pinURL(tab.currentURL) ?? (tab.stays ? pinURL(tab.homeURL) : nil) else { return nil }
                return (i, url)
            }
            guard kept.count >= 2 else { return nil }
            // The focused pane if it survived, else the first — never whatever tab happens to
            // have landed on that index once the blanks were taken out.
            let active = kept.firstIndex { $0.pane == split.active } ?? 0
            return Split.Saved(urls: kept.map(\.url), vertical: split.vertical, active: active,
                               ids: kept.map { split.tabs[$0.pane].uuidString },
                               weights: Split.normalised(kept.map { split.weights[$0.pane] }))
        }
    }

    /// Put the session's splits back, once the window's tabs exist. Panes are matched by url
    /// and each tab is used once, so two panes on the same page do not collapse into one.
    func applySplits(_ saved: [Split.Saved]) {
        // A restored window may inherit live splits; replace them with its saved layout.
        splits.removeAll()
        addSplits(saved, among: tabs)
    }

    /// The session file has the splits of the Space each window was showing and no other. These
    /// go with the Space, for when it is opened from disk: named by url, as its tabs are new.
    package nonisolated static func splitsKey(space: UUID, profileID: UUID) -> String {
        ProfileManager.defaultsKey("splits.\(space.uuidString)", profileID)
    }

    /// One with a favourite in it is not the Space's to keep: see `switchSpace`.
    static func saveSplits(_ splits: [Split], of tabs: [Tab], space: UUID, profileID: UUID) {
        let mine = tabs.filter { $0.kind != .favourite }, ids = Set(mine.map(\.id))
        var saved = TabStore.saved(splits.filter { $0.tabs.allSatisfy(ids.contains) }, of: mine)
        for i in saved.indices { saved[i].ids = nil }
        let key = splitsKey(space: space, profileID: profileID)
        if saved.isEmpty { UserDefaults.vaneState.removeObject(forKey: key) }
        else { UserDefaults.vaneState.set(try? JSONEncoder().encode(saved), forKey: key) }
    }

    static func savedSplits(in space: UUID, profileID: UUID) -> [Split.Saved] {
        UserDefaults.vane.data(forKey: splitsKey(space: space, profileID: profileID))
            .flatMap { try? JSONDecoder().decode([Split.Saved].self, from: $0) } ?? []
    }

    func restoreSplits(in space: UUID) {
        addSplits(TabStore.savedSplits(in: space, profileID: profileID), among: tabs.filter { $0.kind != .favourite })
    }

    private func addSplits(_ saved: [Split.Saved], among rows: [Tab]) {
        var taken: Set<Tab.ID> = []
        for entry in saved {
            let candidates = rows.compactMap { tab in
                tab.currentURL.map { (id: tab.id, url: $0.absoluteString) }
            }
            let ids: [Tab.ID]
            if let savedIDs = entry.ids {
                ids = Split.restoredIDs(ids: savedIDs, candidates: Set(candidates.map(\.id)),
                                        taken: taken)
            } else {
                ids = Split.restoredIDs(urls: entry.urls, candidates: candidates, taken: taken)
            }
            guard var split = Split(tabs: ids, vertical: entry.vertical) else { continue }
            if let weights = entry.weights, weights.count == split.tabs.count,
               weights.allSatisfy({ $0.isFinite && $0 > 0 }) {
                split = split.withWeights(weights)
            }
            split.tabs.forEach { taken.insert($0) }
            // By id when the file names them: a pane that did not come back shifts every
            // index after it, and `active` would land on its neighbour.
            if let savedIDs = entry.ids, savedIDs.indices.contains(entry.active),
               let want = UUID(uuidString: savedIDs[entry.active]), split.contains(want) {
                split = split.focusing(want)
            } else if split.tabs.indices.contains(entry.active) {
                split = split.focusing(split.tabs[entry.active])
            }
            splits.append(split)
        }
    }
}

// MARK: - The page card

/// The panes, side by side inside the card. One `WebView` each, a draggable hairline between
/// them, and an accent frame round the one the keyboard is in.
struct SplitPanes: View {
    @EnvironmentObject var store: TabStore
    @ObservedObject private var preview = PageDropPreview.shared
    @ObservedObject private var dragging = Dragging.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let split: Split

    var body: some View {
        GeometryReader { geo in
            // A tab held between two panes: each side slides away from the gap it opens.
            // A pane carried by its own strip: its place empties, and the panes between it
            // and where it would land slide over to show the order a drop would make.
            let carried = dragging.fromPane ? dragging.tab.flatMap { split.tabs.firstIndex(of: $0) } : nil
            let aimed = carried.flatMap { c in
                preview.target.flatMap { $0.store == ObjectIdentifier(store) && $0.tab == split.tabs[c] ? $0.slot : nil }
            }
            let landing = carried.flatMap { c in
                aimed.flatMap { $0.vertical == split.vertical ? ($0.index > c ? $0.index - 1 : $0.index) : nil }
            }
            // Aimed across the split: the half the pane would take once the split turns over.
            let across = aimed.flatMap { $0.vertical != split.vertical ? $0 : nil }
            let gap = carried != nil ? nil : (preview.slot(in: store) ?? preview.closing(in: store, tabs: split.tabs))
                .flatMap { slot in
                    slot.vertical == split.vertical && store.activeSplit == split
                        ? DropGap(slot: slot, size: geo.size, weights: split.weights) : nil
                }
            let extent = (split.vertical ? geo.size.height : geo.size.width)
                - Look.splitGap * CGFloat(split.tabs.count - 1)
            let reorder = { (i: Int) -> CGSize in
                guard let c = carried, let t = landing, t != c else { return .zero }
                let d = extent * weight(c) + Look.splitGap
                let by: CGFloat = t > c ? (i > c && i <= t ? -d : 0) : (i >= t && i < c ? d : 0)
                return split.vertical ? CGSize(width: 0, height: by) : CGSize(width: by, height: 0)
            }
            // AnyLayout so both orientations are one expression: the alternative is the same
            // twenty lines written twice with HStack swapped for VStack.
            let layout = split.vertical
                ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                ForEach(Array(split.tabs.enumerated()), id: \.element) { i, id in
                    if i > 0 {
                        SplitDivider(index: i - 1, vertical: split.vertical, extent: extent,
                                     weights: split.weights)
                            .offset(gap?.shift(pane: i) ?? .zero)
                            // No grip to grab while a pane is in flight.
                            .opacity(gap?.index == i || carried != nil ? 0 : 1)
                    }
                    pane(id, size: max(0, extent * weight(i)), leads: i == 0)
                        .offset(gap?.shift(pane: i) ?? .zero)
                        .offset(reorder(i))
                }
            }
            .overlay(alignment: across.map { s in
                s.vertical ? (s.index == 0 ? .top : .bottom) : (s.index == 0 ? .leading : .trailing)
            } ?? .center) {
                if let across {
                    RoundedRectangle(cornerRadius: Look.paneRadius)
                        .fill(chromeTheme.paneFrame.opacity(0.3))
                        .frame(width: across.vertical ? nil : geo.size.width / 2,
                               height: across.vertical ? geo.size.height / 2 : nil)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion || Motion.reduced ? nil : Look.list, value: landing)
            .animation(reduceMotion || Motion.reduced ? nil : Look.list, value: across)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Split View")
        .accessibilityValue("\(split.tabs.count) panes")
    }

    private func weight(_ i: Int) -> CGFloat {
        split.weights.indices.contains(i) ? CGFloat(split.weights[i]) : 0
    }

    @ViewBuilder private func pane(_ id: Tab.ID, size: CGFloat, leads: Bool) -> some View {
        if let tab = store.tabs.first(where: { $0.id == id }) {
            // A pane carried by its strip shrinks away and leaves its place empty until the
            // drop, as a sidebar row's place stays while the row is in flight.
            let carried = dragging.fromPane && dragging.tab == id
            Pane(tab: tab, active: store.current == id, leads: leads) { store.focusPane(id) }
                .scaleEffect(carried ? 0.9 : 1)
                .opacity(carried ? 0 : 1)
                .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: carried)
                .frame(width: split.vertical ? nil : size,
                       height: split.vertical ? size : nil)
        }
    }
}

/// One pane. The frame is the only thing that says which pane the address pill and ⌘L are
/// pointed at, so it is drawn inside the pane's own clip rather than around it.
private struct Pane: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject private var store: TabStore
    @ObservedObject var tab: Tab
    let active: Bool
    /// The first pane is the one in the card's top-leading corner.
    let leads: Bool
    let focus: () -> Void

    var body: some View {
        // Each pane has its own strip, about its own page, as in Arc — whether or not
        // View › Show Toolbar is on: a split always opens its panes' bars.
        VStack(spacing: 0) {
            if !store.isLittle {
                MainToolbarBar(tab: tab, leads: leads, pane: true, inactive: !active)
            }
            page
        }
        .modifier(BrowserPaneSurface(active: active))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TidyTitles.title(for: tab))
        .accessibilityValue(active ? "active pane" : "pane")
        .accessibilityAction(named: "Focus Pane", focus)
    }

    private var page: some View {
        TabPage(tab: tab, pane: true).id(tab.id)
            // A pane is on screen whether or not the keyboard is in it, so a pane that comes
            // back from the session parked has to wake up rather than sit there blank.
            .onAppear { tab.resume() }
            .background {
                if !tab.tornDown && !tab.suspended && tab.easelID == nil && tab.vanePage == nil
                    && !tab.needsRecovery {
                    PaneFocus(web: tab.web, focus: focus)
                }
            }
            .simultaneousGesture(TapGesture().onEnded {
                if tab.easelID != nil || tab.vanePage != nil { focus() }
            })
    }
}

/// Click-to-focus for a pane.
///
/// ponytail: a local mouse-down monitor rather than a tap gesture or a transparent overlay.
/// A WKWebView takes every click inside it before SwiftUI sees one, and anything that could
/// see the click would also have to swallow it from the page. The monitor watches, it does
/// not consume. Ceiling: it fires on the way *down*, so a click the page turns into a drag
/// still moves the focus — which is what Arc does too.
private struct PaneFocus: NSViewRepresentable {
    /// The pane's own page. Identity, not geometry: it is what says a click landed on *this*
    /// pane rather than on something drawn over it.
    let web: WKWebView
    let focus: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.watch(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.focus = focus
        context.coordinator.web = web      // a suspended tab comes back on a fresh web view
    }
    func makeCoordinator() -> Coordinator { Coordinator(web, focus) }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        MainActor.assumeIsolated { coordinator.stop() }
    }

    @MainActor final class Coordinator {
        var focus: () -> Void
        var web: WKWebView
        private weak var view: NSView?
        private var monitor: Any?

        init(_ web: WKWebView, _ focus: @escaping () -> Void) {
            self.web = web
            self.focus = focus
        }

        func watch(_ view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, self.owns(event) else { return event }
                self.focus()
                return event
            }
        }

        /// Whether the click landed *in the pane* — which is not the same as landing inside
        /// its rectangle. The find bar, the save-password prompt and the status capsule are
        /// drawn over the page, and refocusing the pane under one of them rebuilt the find
        /// field out from under the pointer. So the rectangle is only half of it: the view
        /// the window says was hit has to be this pane's own page as well.
        private func owns(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)),
                  let content = window.contentView else { return false }
            guard let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
            else { return false }
            return hit === web || hit.isDescendant(of: web)
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// The gap between two panes, with Arc's grip in its middle: a short pill that glows while
/// the pointer is on it or dragging. The whole `Look.splitGap` is the grab, so there is
/// something to aim at: a 4pt pill between two web views is not one.
private struct SplitDivider: View {
    @EnvironmentObject var store: TabStore
    let index: Int
    let vertical: Bool
    let extent: CGFloat
    let weights: [Double]
    /// The weights the drag started from, so every frame of it is measured from one place.
    @State private var base: [Double]?
    /// Resets on a cancelled drag too (a sheet or alert mid-drag), where `onEnded` never runs.
    @GestureState private var dragging = false
    @State private var even = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    /// How much of its two panes' room the first one has, which adjusting the divider changes.
    private var share: String {
        guard weights.indices.contains(index + 1), weights[index] + weights[index + 1] > 0 else { return "" }
        return "\(Int((weights[index] / (weights[index] + weights[index + 1]) * 100).rounded())) percent"
    }

    var body: some View {
        let lit = hovered || base != nil
        Capsule()
            .fill(Look.marker.opacity(lit ? 0.9 : 0.35))
            .shadow(color: Look.marker.opacity(lit ? 0.8 : 0), radius: lit ? 4 : 0)
            .frame(width: vertical ? (lit ? 48 : 36) : 4, height: vertical ? 4 : (lit ? 48 : 36))
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: lit)
            .frame(maxWidth: vertical ? .infinity : Look.splitGap,
                   maxHeight: vertical ? Look.splitGap : .infinity)
            .contentShape(.rect)
            .onHover { hovered = $0 }
            // The system's own resize pointer, as the sidebar's seam uses; nothing to pop.
            .pointerStyle(vertical ? .rowResize : .columnResize)
            .onDisappear {
                if base != nil { (store.window as? VaneWindow)?.endSplitResize() }
                // A divider that goes away mid-drag — a pane closing, an orientation flip —
                // must not come back holding the weights the last drag started from.
                base = nil
            }
            .onChange(of: dragging) {
                guard !dragging, base != nil else { return }
                base = nil
                (store.window as? VaneWindow)?.endSplitResize()
            }
            .gesture(
                // Global, not local: the divider moves under the drag, so a local translation
                // feeds each frame's move back into the next and the panes shudder.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { value in
                        let from = base ?? weights
                        let first = base == nil
                        let window = store.window as? VaneWindow
                        if first {
                            base = from
                            window?.beginSplitResize(store, from: from, extent: extent, vertical: vertical)
                        }
                        let moved = vertical ? value.translation.height : value.translation.width
                        var delta = Double(moved / max(extent, 1))
                        // A catch where the two neighbours are even (50/50 for two panes): 6pt
                        // to fall in, 12pt to pull out, like the sidebar's default width.
                        if from.indices.contains(index + 1) {
                            let evenDelta = (from[index + 1] - from[index]) / 2
                            even = abs(delta - evenDelta) * Double(extent) <= (even && !first ? 12 : 6)
                            if even { delta = evenDelta }
                        }
                        TrackpadHaptics.snap(to: even ? "split-even" : nil, quietly: first)
                        if window?.updateSplitResize(Split.resized(from, divider: index, by: delta)) != true {
                            store.resizeSplit(divider: index, from: from, by: delta)
                        }
                    }
                    .onEnded { _ in
                        base = nil
                        (store.window as? VaneWindow)?.endSplitResize()
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Split divider")
            .accessibilityValue(share)
            .accessibilityAdjustableAction { direction in
                store.resizeSplit(divider: index, from: weights, by: direction == .increment ? 0.05 : -0.05)
            }
    }
}

// MARK: - Dropping a tab onto the page

/// The edge band a dragged tab is held over, so the page can make room for it.
@MainActor final class PageDropPreview: ObservableObject {
    static let shared = PageDropPreview()
    /// The window's store it is shown in: one drag, but every window's card observes this.
    /// The window, the slot and the tab that a release now would land.
    @Published private(set) var target: (store: ObjectIdentifier, slot: Split.Slot, tab: Tab.ID)?
    func slot(in store: TabStore) -> Split.Slot? {
        target.flatMap { $0.store == ObjectIdentifier(store) ? $0.slot : nil }
    }
    /// True when what is shown changed.
    @discardableResult func show(_ slot: Split.Slot?, tab: Tab.ID? = nil, in store: TabStore) -> Bool {
        // Every window's well polls during a drag; one with nothing to show only clears its own.
        guard slot != nil || target?.store == ObjectIdentifier(store),
              target?.slot != slot || target?.tab != tab else { return false }
        target = slot.flatMap { slot in tab.map { (ObjectIdentifier(store), slot, $0) } }
        return true
    }
    /// When the tab being dragged is on screen, the page it would join is the one viewed
    /// before it, shown in its place while the tab is held (as Arc does). `returnTo` is the
    /// dragged tab, put back on screen when the drag ends anywhere but on the page.
    var anchor: Tab.ID?
    var returnTo: Tab.ID?
    /// The window whose page `anchor` and `returnTo` swapped.
    var swappedIn: ObjectIdentifier?

    /// A pane has just left a split: the panes left behind are laid out at once, but start
    /// where they were and slide shut over the gap it leaves — `DropGap` run backwards.
    @Published private(set) var closing: (store: ObjectIdentifier, slot: Split.Slot, tabs: [Tab.ID])?
    func closing(in store: TabStore, tabs: [Tab.ID]) -> Split.Slot? {
        closing.flatMap { $0.store == ObjectIdentifier(store) && $0.tabs == tabs ? $0.slot : nil }
    }
    func close(_ slot: Split.Slot, leaving tabs: [Tab.ID], in store: TabStore) {
        guard !Motion.reduced else { return }
        let shown = (ObjectIdentifier(store), slot, tabs)
        settle({ self.closing = shown }) { self.closing.map { $0.store == shown.0 && $0.tabs == tabs } == true ? self.closing = nil : () }
    }

    /// A split has dissolved (Separate All Tabs, or its last partner left): the page left
    /// on screen is laid out full size at once and slides from where its pane began.
    /// ponytail: an offset, not a growing clip — SwiftUI never re-applies an animated clip
    /// to the WKWebView, so the page stayed cut off at its old pane. A leading pane has
    /// nowhere to slide from and simply widens.
    @Published private(set) var revealing: (store: ObjectIdentifier, tab: Tab.ID, from: CGRect)?
    func revealing(in store: TabStore, tab: Tab.ID) -> CGRect? {
        revealing.flatMap { $0.store == ObjectIdentifier(store) && $0.tab == tab ? $0.from : nil }
    }
    func reveal(_ tab: Tab.ID, from split: Split, in store: TabStore) {
        guard !Motion.reduced, let i = split.tabs.firstIndex(of: tab), split.weights.indices.contains(i) else { return }
        let start = CGFloat(split.weights.prefix(i).reduce(0, +)), share = CGFloat(split.weights[i])
        let unit = split.vertical ? CGRect(x: 0, y: start, width: 1, height: share)
            : CGRect(x: start, y: 0, width: share, height: 1)
        let shown = (ObjectIdentifier(store), tab, unit)
        settle({ self.revealing = shown }) { self.revealing.map { $0.store == shown.0 && $0.tab == tab } == true ? self.revealing = nil : () }
    }

    /// The start drawn at once, then a beat later — so it is on screen first — animated away.
    private func settle(_ start: () -> Void, _ finish: @escaping @MainActor () -> Void) {
        Motion.instant(start)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            MainActor.assumeIsolated { Motion.list(finish) }
        }
    }
}

/// Where the page's panes go while a tab is held over a slot, and the empty pane between.
/// The new pane is sized as it will be once it lands (equal weights); the panes before the
/// slot slide one way and the ones after it the other, by shares that add up to its room.
struct DropGap {
    let vertical: Bool
    let index: Int
    let before: CGFloat
    let after: CGFloat
    let frame: CGRect

    package init(slot: Split.Slot, size: CGSize, weights: [Double]) {
        let length = slot.vertical ? size.height : size.width
        let n = CGFloat(max(1, weights.count)), g = Look.splitGap
        let room = (length - g * n) / (n + 1) + g
        vertical = slot.vertical
        index = slot.index
        before = room * CGFloat(slot.index) / n
        after = room - before
        let extent = length - g * (n - 1)
        let start = extent * CGFloat(weights.prefix(slot.index).reduce(0, +))
            + g * CGFloat(slot.index) - before
        let span = max(0, room - g)
        frame = vertical ? CGRect(x: 0, y: start, width: size.width, height: span)
            : CGRect(x: start, y: 0, width: span, height: size.height)
    }

    func shift(pane i: Int) -> CGSize {
        let d = i < index ? -before : after
        return vertical ? CGSize(width: 0, height: d) : CGSize(width: d, height: 0)
    }
}

/// Arc's page drop: while a tab is held over the page, the page (one tab, or a split's
/// panes — `SplitPanes` slides those itself) makes room and an empty pane opens there.
struct PageDropGap<Content: View>: View {
    /// The split on the page, nil for a plain tab.
    let split: Split?
    @ViewBuilder let content: Content
    @EnvironmentObject private var store: TabStore
    @ObservedObject private var preview = PageDropPreview.shared
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let slot = preview.slot(in: store)
        GeometryReader { geo in
            // A pane reordering its own split opens no new pane; its neighbours slide instead.
            let reorder = preview.target.map { split?.contains($0.tab) == true } ?? false
            let gap = reorder ? nil : slot.flatMap { slot in
                split.map { $0.vertical == slot.vertical } ?? true
                    ? DropGap(slot: slot, size: geo.size, weights: split?.weights ?? [1]) : nil
            }
            // ponytail: slid, not squeezed. Resizing the WKWebView every frame of the
            // animation stuttered; an offset only moves layers already drawn. The far edge
            // runs under the card's clip until the drop lays the split out for real.
            content
                .offset(split == nil ? gap?.shift(pane: 0) ?? .zero : .zero)
                .offset(split == nil ? store.current.flatMap { preview.revealing(in: store, tab: $0) }
                    .map { CGSize(width: $0.minX * geo.size.width, height: $0.minY * geo.size.height) } ?? .zero : .zero)
                .overlay(alignment: .topLeading) {
                    if let gap {
                        RoundedRectangle(cornerRadius: Look.paneRadius)
                            .fill(chromeTheme.paneFrame.opacity(0.3))
                            .frame(width: gap.frame.width, height: gap.frame.height)
                            .offset(x: gap.frame.minX, y: gap.frame.minY)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.list, value: slot)
    }
}

/// The page card while a sidebar tab is in flight: every point of it offers a slot.
///
/// ponytail: a real NSView that polls the pointer (see `DropWellView`) rather than SwiftUI's
/// `.onDrop`, which never sees the sidebar's drag over the page. It is only in the tree while
/// a tab is being dragged, so it never comes between the pointer and the page.
struct SplitDropWell: View {
    @EnvironmentObject var store: TabStore
    @ObservedObject private var dragging = Dragging.shared

    var body: some View {
        if dragging.tab != nil {
            DropWell(hover: hover, release: release, end: end)
                .accessibilityHidden(true)      // dragging is a pointer gesture; the menu is the rest
        }
    }

    /// Nil off the page, and wherever a drop would add nothing.
    private func slot(_ p: CGPoint?, in size: CGSize) -> Split.Slot? {
        let preview = PageDropPreview.shared
        // Only the window the tab belongs to: a drop into another window's page would make it
        // a pane of a split in a store that does not hold it.
        guard let p, let id = dragging.tab, store.tabs.contains(where: { $0.id == id }) else { return nil }
        // A pane carried by its own strip reorders its split: it takes the place of the pane
        // under the pointer. Written as the gap it lands in, which is what `movePane` takes.
        if dragging.fromPane, let split = store.activeSplit, let i = split.tabs.firstIndex(of: id) {
            // The card's edges across the split, as for a tab from the sidebar: the split
            // turns over, with this pane first or last.
            let x = p.x / max(size.width, 1), y = p.y / max(size.height, 1)
            let cross = split.vertical ? x : y, run = split.vertical ? y : x
            if min(cross, 1 - cross) <= Look.splitDropBand, min(cross, 1 - cross) < min(run, 1 - run) {
                return Split.Slot(vertical: !split.vertical, index: cross < 0.5 ? 0 : split.tabs.count)
            }
            let along = Double(split.vertical ? p.y / max(size.height, 1) : p.x / max(size.width, 1))
            var edge = 0.0
            let j = split.weights.firstIndex { edge += $0; return along < edge } ?? split.tabs.count - 1
            guard j != i else { return nil }
            return Split.Slot(vertical: split.vertical, index: j > i ? j + 1 : j)
        }
        if preview.anchor == nil, id == store.current || store.activeSplit?.contains(id) == true {
            guard let anchor = previous(before: id) else { return nil }
            preview.swappedIn = ObjectIdentifier(store)
            preview.anchor = anchor
            preview.returnTo = store.current
            store.current = anchor
        }
        let split = store.activeSplit
        guard id != store.current, split.map({ !$0.contains(id) && !$0.isFull }) ?? true else { return nil }
        return Split.slot(at: p, in: size, split: split)
    }

    private func hover(_ p: CGPoint?, in size: CGSize) {
        let slot = slot(p, in: size)
        if PageDropPreview.shared.show(slot, tab: dragging.tab, in: store) {
            TrackpadHaptics.snap(to: slot.map { "split-\($0.vertical)-\($0.index)" })
        }
    }

    private func release(_ p: CGPoint?, in size: CGSize) {
        let pane = Dragging.shared.fromPane
        hover(p, in: size)
        if !land(), p != nil, let split = store.activeSplit, split.isFull,
           let id = dragging.tab, !split.contains(id) {
            Split.refuseFull(in: store)
        }
        end(nil, in: size)
        // Let go with nothing to land — a pane dropped back where it was — no `performDrop`
        // ever runs, so end the drag here, or the carried pane stays hidden. Over the page
        // nothing else can take a pane's drop, so at once; elsewhere a real drop gets its turn.
        if pane, p != nil {
            if Dragging.shared.active { Dragging.shared.cancel() }
        } else {
            Dragging.shared.endIfReleased()
        }
    }

    /// The tab joins the page at the slot last shown in this window, if any.
    @discardableResult private func land() -> Bool {
        let preview = PageDropPreview.shared
        guard let target = preview.target, target.store == ObjectIdentifier(store),
              store.tabs.contains(where: { $0.id == target.tab }) else { return false }
        // A pane reordering its own split: its neighbours are already drawn where they
        // land, so they settle at once rather than sliding back; only the pane itself grows
        // back in, at its new place, on the next turn.
        if let split = store.activeSplit, split.contains(target.tab) {
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
                preview.show(nil, in: store)
                store.movePane(target.tab, to: target.slot)
            }
            DispatchQueue.main.async {
                if Dragging.shared.tab == target.tab { _ = Dragging.shared.take() }
            }
            return true
        }
        preview.show(nil, in: store)
        if Dragging.shared.tab == target.tab { _ = Dragging.shared.take() }
        // Landed: the page shown for it stays, with the tab joining it.
        preview.returnTo = nil
        preview.anchor = nil
        preview.swappedIn = nil
        if let split = store.activeSplit {
            store.addPane(target.tab, beside: split.tabs[max(0, target.slot.index - 1)],
                          side: target.slot.index == 0 ? .leading : .trailing)
        } else {
            store.addPane(target.tab, at: target.slot)
        }
        return true
    }

    /// The drag is over, wherever it ended. `p` is where the pointer was over the page as the
    /// well left: a release the mouse-up cancel reached before the poll still lands there.
    /// Otherwise a page swapped in for the dragged tab gives way to it again — unless
    /// something else (a sidebar drop) has already chosen what is on screen.
    private func end(_ p: CGPoint?, in size: CGSize) {
        let preview = PageDropPreview.shared
        if let p, NSEvent.pressedMouseButtons & 1 == 0, let shown = preview.slot(in: store),
           Split.slot(at: p, in: size, split: store.activeSplit) == shown, land() { return }
        if preview.show(nil, in: store) { TrackpadHaptics.snap(to: nil) }
        guard preview.swappedIn == ObjectIdentifier(store) else { return }
        let anchor = preview.anchor
        preview.swappedIn = nil
        preview.anchor = nil
        if let back = preview.returnTo {
            preview.returnTo = nil
            if store.current == anchor, store.tabs.contains(where: { $0.id == back }) { store.current = back }
        }
    }

    /// The tab looked at most recently before `id`, outside `id`'s own split.
    private func previous(before id: Tab.ID) -> Tab.ID? {
        let own = Set(store.split(containing: id)?.tabs ?? [id])
        return store.accessibleTabs.filter { !own.contains($0.id) }.max { $0.lastActive < $1.lastActive }?.id
    }
}

private struct DropWell: NSViewRepresentable {
    let hover: (CGPoint?, CGSize) -> Void
    let release: (CGPoint?, CGSize) -> Void
    let end: (CGPoint?, CGSize) -> Void

    func makeNSView(context: Context) -> DropWellView {
        let view = DropWellView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: DropWellView, context: Context) {
        view.onHover = hover
        view.onRelease = release
        view.onEnd = end
    }
}

/// The sidebar drag is a SwiftUI `onDrag`, and AppKit never offers it to a drag destination
/// over the page — the view is under the pointer and registered for the drag's own types,
/// and `draggingEntered` still never comes. So the well reads the pointer and the button
/// itself while it is mounted, which is exactly as long as a sidebar drag is in flight.
fileprivate final class DropWellView: NSView {
    var onHover: ((CGPoint?, CGSize) -> Void)?
    var onRelease: ((CGPoint?, CGSize) -> Void)?
    var onEnd: ((CGPoint?, CGSize) -> Void)?
    private var timer: Timer?
    /// Where the pointer was over the page as the well was taken away.
    private var leftAt: CGPoint?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { leftAt = pointer() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else {
            // Unmounted: the drag ended, here or anywhere else. Next turn, not inside the
            // view update that took this view away.
            let end = onEnd, at = leftAt, size = bounds.size
            leftAt = nil
            DispatchQueue.main.async { MainActor.assumeIsolated { end?(at, size) } }
            return
        }
        let next = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    /// AppKit's y runs up from the bottom; `Split.slot` is written in SwiftUI's y-down space.
    /// Nil unless the pointer is over the page itself: in the key window (a window behind can
    /// have its page under the same point) and with nothing above it — a peeked sidebar
    /// floats over the card's leading edge.
    private func pointer() -> CGPoint? {
        guard let window, window.isKeyWindow else { return nil }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let p = convert(inWindow, from: nil)
        guard bounds.contains(p), window.contentView?.superview?.hitTest(inWindow) === self else { return nil }
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    private func poll() {
        if Dragging.shared.endIfEscaped() { return }
        let point = pointer()
        if NSEvent.pressedMouseButtons & 1 == 0 {
            timer?.invalidate()
            timer = nil
            onRelease?(point, bounds.size)
        } else {
            onHover?(point, bounds.size)
        }
    }
}

extension Split {
    /// The menu item that turns this split the other way.
    var rotateTitle: String { vertical ? "Convert to Horizontal Split View" : "Convert to Vertical Split View" }
}

/// "Convert to Horizontal/Vertical Split", titled from the split as it is now: the rows that
/// hold these menus are not redrawn when only a split's orientation changes.
struct RotateSplitButton: View {
    @ObservedObject var store: TabStore
    let tab: Tab.ID

    var body: some View {
        if let split = store.split(containing: tab) {
            Button(split.rotateTitle) { store.rotateSplit(split) }
        }
    }
}

// MARK: - check
