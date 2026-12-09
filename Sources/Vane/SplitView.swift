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
struct Split: Equatable, Sendable {
    /// Arc's ceiling, and a real one: a fifth pane on a 1280pt card is 250pt of page, which
    /// is under most sites' own minimum width.
    static let maxPanes = 4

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
    private(set) var tabs: [UUID]
    /// Top-and-bottom rather than side-by-side. Horizontal is Arc's default; a drop on the
    /// card's top or bottom edge is what asks for the other one.
    var vertical: Bool
    /// The pane ⌘L, the address pill and the keyboard act on, as an index. Kept here rather
    /// than read off `TabStore.current` alone so that leaving the split for another tab and
    /// coming back lands on the pane the user was last in.
    private(set) var active: Int
    /// Each pane's share of the card, in order, summing to 1.
    private(set) var weights: [Double]

    /// Nil for anything that is not a split: fewer than two distinct panes. Duplicates are
    /// dropped rather than rejected — the same tab cannot be two panes of one split.
    init?(tabs: [UUID], vertical: Bool = false) {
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
    static func normalised(_ w: [Double]) -> [Double] {
        let sum = w.reduce(0, +)
        guard sum > 0 else { return equal(w.count) }
        return w.map { $0 / sum }
    }

    var activeTab: UUID { tabs[min(max(active, 0), tabs.count - 1)] }
    var isFull: Bool { tabs.count >= Split.maxPanes }
    func contains(_ id: UUID) -> Bool { tabs.contains(id) }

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

    /// A pane joins at one end, which is what a drop on an edge of the card asks for.
    func adding(_ id: UUID, at end: Zone) -> Split {
        guard !isFull, !tabs.contains(id) else { return self }
        var out = self
        let at = end.leads ? 0 : tabs.count
        out.tabs.insert(id, at: at)
        out.active = at
        out.weights = Split.equal(out.tabs.count)
        out.vertical = end.isVertical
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

    func focusing(_ id: UUID) -> Split {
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

    func withWeights(_ weights: [Double]) -> Split {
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

    // MARK: Drop zones

    /// Where a tab dropped on the page card lands. `centre` is deliberately not a drop: Arc
    /// has no gesture for "replace this page", and a whole-card target would swallow every
    /// miss of the sidebar.
    enum Zone: String, Sendable, CaseIterable {
        case leading, trailing, top, bottom, centre
        /// Top and bottom make a vertical split; the sides make the horizontal one.
        var isVertical: Bool { self == .top || self == .bottom }
        /// Whether the new pane goes in front of the ones already there.
        var leads: Bool { self == .leading || self == .top }
    }

    /// Which edge band of a card of `size` the point is in, in SwiftUI's coordinates (y down
    /// from the top). The nearest edge wins, so a corner resolves to something rather than to
    /// two things at once.
    static func zone(at p: CGPoint, in size: CGSize, band: CGFloat = Look.splitDropBand) -> Zone {
        guard size.width > 0, size.height > 0 else { return .centre }
        let x = p.x / size.width, y = p.y / size.height
        let edges: [(Zone, CGFloat)] = [(.leading, x), (.trailing, 1 - x), (.top, y), (.bottom, 1 - y)]
        guard let near = edges.min(by: { $0.1 < $1.1 }), near.1 <= band, near.1 >= 0 else {
            return .centre
        }
        return near.0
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

    struct Saved: Codable, Equatable, Sendable {
        var urls: [String]
        var vertical: Bool
        var active: Int
        var ids: [String]?
        var weights: [Double]?

        init(urls: [String], vertical: Bool, active: Int, ids: [String]? = nil, weights: [Double]? = nil) {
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

    func split(containing id: Tab.ID) -> Split? {
        splits.first { $0.contains(id) && $0.tabs.allSatisfy { !isTabLocked($0) } }
    }

    /// The split the user is in right now, if any: the one holding the selected tab.
    var activeSplit: Split? { current.flatMap { split(containing: $0) } }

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
    func addSplit() {
        // A Little Arc is one page in a window with no sidebar: it has nowhere to draw a
        // split's row and nothing to split with. The menu already targets `Windows.main`;
        // this is the same refusal said where every other route has to pass it too.
        guard !isLittle, let anchor = current else { return }
        guard split(containing: anchor)?.isFull != true else {
            Split.refuseFull(in: self)
            return
        }
        let fresh = newBlankTab()          // appends, and takes focus
        addPane(fresh.id, beside: anchor)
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
        let fresh = newTabBeside(anchor, focus: false)
        fresh.go(url)
        addPane(fresh.id, beside: anchor)
    }

    /// The context menu's "Add Split View" / "Add to Split", ⌥-click on a row, and a drop on
    /// the page card: `id` becomes a pane beside the tab the user is looking at. `side` is
    /// which beside — the half of the row a drop landed on (see `Landing.side`); everything
    /// that has no pointer behind it takes the default and joins after the anchor.
    func addPane(_ id: Tab.ID, beside anchor: Tab.ID? = nil, at end: Split.Zone? = nil,
                 side: Landing.Side = .trailing) {
        let anchor = anchor ?? current
        guard let anchor, anchor != id else { return }
        if let existing = split(containing: anchor) {
            // Already a pane of this very split: the ask is only to look at it.
            guard !existing.contains(id) else { focusPane(id); return }
            guard !existing.isFull else {
                Split.refuseFull(in: self)
                return
            }
            // A pane that is already in *another* split leaves that one first.
            if split(containing: id) != nil { dropPane(id) }
            let grown = end.map { existing.adding(id, at: $0) }
                ?? existing.adding(id, after: anchor, side: side)
            replace(grown, keyedOn: anchor)
            current = grown.activeTab
        } else {
            if split(containing: id) != nil { dropPane(id) }
            let front = end?.leads ?? (side == .leading)
            guard var made = Split(tabs: front ? [id, anchor] : [anchor, id]) else { return }
            // A drop on an edge of the card asked for an orientation; everything else takes
            // the one Settings ▸ General says new splits have.
            made.vertical = end?.isVertical ?? Prefs.stackSplits
            made = made.focusing(id)
            splits.append(made)
            current = id
        }
        axAnnounce("Added to split view.")
    }

    /// A tab has gone — closed, or moved into another split. Its pane goes with it, and a
    /// split left holding one tab stops being a split at all. Returns the pane to focus when
    /// the tab that left was the one being shown, so `close` can prefer it to its own answer.
    @discardableResult
    func dropPane(_ id: Tab.ID) -> Tab.ID? {
        guard let i = splits.firstIndex(where: { $0.contains(id) }) else { return nil }
        if let shrunk = splits[i].removing(id) {
            splits[i] = shrunk
            return shrunk.activeTab
        }
        // One pane left: it is a plain tab again, and it has been on screen the whole time.
        let survivor = splits[i].tabs.first { $0 != id }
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
        for id in split.tabs { archive(id, asPane: true) }
    }

    /// ⌃⇧− "Remove Split": the pane you are in closes, exactly as ⌘W would close it.
    func removeSplitPane() {
        guard !isLittle, let split = activeSplit, let id = current,
              split.contains(id) else { return }
        archive(id)
    }

    /// ⌃⇧N: focus moves to the next pane, wrapping.
    func focusNextPane() {
        guard !isLittle, let split = activeSplit, let here = current else { return }
        let moved = split.focusing(here).next()
        replace(moved, keyedOn: here)
        current = moved.activeTab
        axAnnounce("Pane \(moved.active + 1) of \(moved.tabs.count).")
    }

    /// Clicking a pane, or the sidebar row coming back to the split it was last in. Cheap on
    /// purpose: the click monitor calls it on every mouse-down inside a pane, and setting
    /// `current` wakes a tab and re-syncs the extension host.
    func focusPane(_ id: Tab.ID) {
        if let split = split(containing: id), split.activeTab != id {
            replace(split.focusing(id), keyedOn: id)
        }
        guard current != id else { return }
        current = id
    }

    /// "Separate All Tabs": the split dissolves and its panes go back to being ordinary rows.
    /// Nothing closes — this is the opposite of Remove Split, not a tidier spelling of it.
    func separateSplit(_ split: Split) {
        splits.removeAll { $0.tabs == split.tabs }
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

    /// "Swap": the panes change places. Named rather than assumed, so the sidebar row's own
    /// menu can swap a split the keyboard is not currently in.
    func swapPanes(_ split: Split? = nil) {
        guard let split = split ?? activeSplit else { return }
        replace(split.swapped(), keyedOn: split.activeTab)
    }

    func resizeSplit(divider: Int, from base: [Double], by delta: Double) {
        guard let split = activeSplit, let here = current else { return }
        replace(split.resized(divider: divider, from: base, by: delta), keyedOn: here)
    }

    // MARK: Session

    /// The window's splits as the session file holds them. A pane with no url of its own —
    /// the blank tab ⌃⇧= just made, never navigated — is left out rather than taking the
    /// whole split with it; a split of one is not a split, and that one is written down as
    /// the plain tab it will come back as.
    var savedSplits: [Split.Saved] {
        splits.compactMap { split in
            // Kept as (pane index, url) pairs rather than urls alone: dropping a blank pane
            // shifts every pane after it, and `active` is an index into the panes.
            let kept: [(pane: Int, url: String)] = split.tabs.enumerated().compactMap { i, id in
                guard let url = tabs.first(where: { $0.id == id })?.currentURL else { return nil }
                return (i, url.absoluteString)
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
        var taken: Set<Tab.ID> = []
        for entry in saved {
            let candidates = tabs.compactMap { tab in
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
            if split.tabs.indices.contains(entry.active) {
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
    let split: Split

    var body: some View {
        GeometryReader { geo in
            let extent = (split.vertical ? geo.size.height : geo.size.width)
                - Look.splitGap * CGFloat(split.tabs.count - 1)
            // AnyLayout so both orientations are one expression: the alternative is the same
            // twenty lines written twice with HStack swapped for VStack.
            let layout = split.vertical
                ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                ForEach(Array(split.tabs.enumerated()), id: \.element) { i, id in
                    if i > 0 {
                        SplitDivider(index: i - 1, vertical: split.vertical, extent: extent,
                                     weights: split.weights)
                    }
                    pane(id, size: max(0, extent * weight(i)), leads: i == 0)
                }
            }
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
            Pane(tab: tab, active: store.current == id, leads: leads) { store.focusPane(id) }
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
    @AppStorage(MainToolbar.prefKey, store: .vane) private var showsToolbar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        // View › Show Toolbar: each pane has its own strip, about its own page, as in Arc.
        VStack(spacing: 0) {
            if showsToolbar && !store.isLittle {
                MainToolbarBar(tab: tab, leads: leads).transition(.move(edge: .top))
            }
            page
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: showsToolbar)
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

/// The line between two panes, and the grab that moves it. `Look.splitGap` wide so there is
/// something to aim at: a 1pt target between two web views is not one.
private struct SplitDivider: View {
    @EnvironmentObject var store: TabStore
    let index: Int
    let vertical: Bool
    let extent: CGFloat
    let weights: [Double]
    /// The weights the drag started from, so every frame of it is measured from one place.
    @State private var base: [Double]?
    /// Whether this view is the one holding the resize cursor. `NSCursor.push` is a stack,
    /// and a divider that goes away while hovered — a pane closing under the pointer — would
    /// otherwise leave the resize cursor on the whole app.
    @State private var pushed = false
    @State private var even = false

    var body: some View {
        Rectangle()
            .fill(Look.hairline)
            .frame(width: vertical ? nil : Look.splitDivider,
                   height: vertical ? Look.splitDivider : nil)
            .frame(width: vertical ? nil : Look.splitGap,
                   height: vertical ? Look.splitGap : nil)
            .contentShape(.rect)
            .onHover { inside in
                if inside, !pushed {
                    pushed = true
                    (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push()
                } else if !inside, pushed {
                    pushed = false
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if pushed { pushed = false; NSCursor.pop() }
                // A divider that goes away mid-drag — a pane closing, an orientation flip —
                // must not come back holding the weights the last drag started from.
                base = nil
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let from = base ?? weights
                        let first = base == nil
                        if first { base = from }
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
                        store.resizeSplit(divider: index, from: from, by: delta)
                    }
                    .onEnded { _ in base = nil }
            )
            .accessibilityHidden(true)      // the panes' own actions are the accessible route
    }
}

// MARK: - Dropping a tab onto the page

/// The page card while a sidebar tab is in flight: its four edge bands take the tab as a new
/// pane, the middle takes nothing.
///
/// ponytail: a real NSView registered for the drag rather than SwiftUI's `.onDrop`. AppKit
/// hands a drag to the deepest registered view under the pointer and that is the WKWebView,
/// which has its own ideas about a dropped string. A view mounted after the page in the
/// ZStack sits above it and wins. It is only in the tree while a tab is being dragged, so it
/// never comes between the pointer and the page.
struct SplitDropWell: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject var store: TabStore
    @ObservedObject private var dragging = Dragging.shared
    @State private var zone: Split.Zone?

    var body: some View {
        if dragging.tab != nil {
            ZStack {
                band
                DropWell(zone: { zone = $0 }, drop: drop)
            }
            .accessibilityHidden(true)      // dragging is a pointer gesture; the menu is the rest
        }
    }

    /// Where the pane will land, shown as a band on that edge — the page's own version of
    /// the sidebar's drop line.
    @ViewBuilder private var band: some View {
        if let zone, zone != .centre {
            GeometryReader { geo in
                let across = zone.isVertical ? geo.size.height : geo.size.width
                Rectangle()
                    .fill(chromeTheme.paneFrame)
                    .frame(width: zone.isVertical ? nil : across * Look.splitDropBand,
                           height: zone.isVertical ? across * Look.splitDropBand : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(zone))
            }
        }
    }

    private func alignment(_ zone: Split.Zone) -> Alignment {
        switch zone {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom, .centre: .bottom
        }
    }

    /// The drag ends here whatever the answer is, including "not on an edge, so nothing".
    private func drop(_ zone: Split.Zone) -> Bool {
        guard let id = Dragging.shared.take().tab, zone != .centre else { return false }
        store.addPane(id, at: zone)
        return true
    }
}

private struct DropWell: NSViewRepresentable {
    let zone: (Split.Zone?) -> Void
    let drop: (Split.Zone) -> Bool

    func makeNSView(context: Context) -> DropWellView {
        let view = DropWellView()
        view.onZone = zone
        view.onDrop = drop
        return view
    }

    func updateNSView(_ view: DropWellView, context: Context) {
        view.onZone = zone
        view.onDrop = drop
    }
}

private final class DropWellView: NSView {
    var onZone: ((Split.Zone?) -> Void)?
    var onDrop: ((Split.Zone) -> Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The sidebar's own drag carries the tab's id as a string; `Dragging.shared` is what
        // actually says which tab, so the type only has to be the one the drag advertises.
        registerForDraggedTypes([.string])
    }
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// AppKit's y runs up from the bottom; `Split.zone` is written in SwiftUI's y-down space.
    private func zone(_ sender: any NSDraggingInfo) -> Split.Zone {
        let p = convert(sender.draggingLocation, from: nil)
        return Split.zone(at: CGPoint(x: p.x, y: bounds.height - p.y), in: bounds.size,
                          band: Look.splitDropBand)
    }

    private func update(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let where_ = zone(sender)
        onZone?(where_)
        TrackpadHaptics.snap(to: where_ == .centre ? nil : "split-\(where_)")
        return where_ == .centre ? [] : .move
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { onZone?(nil); TrackpadHaptics.snap(to: nil) }

    /// Released over the middle of the card: `update` answered `[]` there, so AppKit refuses
    /// the drop and `performDragOperation` never runs — but the drag is over all the same,
    /// and the flag that says otherwise is what keeps this very view mounted over the page.
    /// Next turn, not now, so a drop AppKit is still delivering elsewhere can read it first.
    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onZone?(nil)
        DispatchQueue.main.async { MainActor.assumeIsolated { Dragging.shared.cancel() } }
    }

    /// `onDrop` ends the drag first and answers afterwards — a delegate that reads the flag
    /// and then refuses leaves the drag running for ever, and this one refuses the whole
    /// middle of the card.
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let where_ = zone(sender)
        onZone?(nil)
        return onDrop?(where_) ?? false
    }
}

// MARK: - check
