import Foundation

/// Arc's "Tidy Tabs": once a window has more open tabs than anyone is actually reading,
/// offer to sort them into named folders.
///
/// **Nothing is closed and nothing is renamed**, and every move is undone exactly by one
/// press of Undo — a feature whose first move is "let me reorganise your windows" has to be
/// trivially reversible or nobody dares press it twice. What it does do is make a folder per
/// group and put the group's tabs in it. It used to only *reorder*, and that was the bug:
/// on a window whose tabs already sat beside their siblings the reorder was a no-op, so the
/// user pressed Tidy, waited out a twelve-second model call and saw nothing at all. A folder
/// carries the group's name, which is the only part of a grouping worth showing.
///
/// Two ways to get a grouping, in this order:
///
/// 1. `AppleAI.group` — the on-device model, which actually reads the titles and can tell
///    that "Swift Concurrency" and "Sendable, explained" are the same piece of work even
///    though one is on apple.com and the other is on a blog. Costs 3–10s.
/// 2. `plan(candidates:)`'s pure fallback — registrable domain first, then shared title
///    tokens. No model, no availability check, no latency. A Mac that cannot run Apple
///    Intelligence (or a user who switched it off) still gets a real grouping, because
///    "six tabs on github.com belong together" needs no language model to notice.
///
/// The fallback is not a stub: it is what runs whenever the model is off, times out,
/// refuses, or hands back something absurd. So it is a pure function over a plain struct
/// and `check()` drives all of it with no browser, no window server and no model.
@MainActor package enum TidyTabs {

    // MARK: - Types

    /// A named run of tabs. Ids, not tabs — so every ordering rule below is testable
    /// without constructing a `Tab`, which would mean a WKWebView and a WebContent process.
    package struct Group: Equatable {
        package var name: String
        package var tabIDs: [Tab.ID]

        package init(name: String, tabIDs: [Tab.ID]) {
            self.name = name
            self.tabIDs = tabIDs
        }
    }

    /// Everything grouping needs to know about one tab. Same trick `Suspension.Facts`
    /// plays: gather the browser-shaped inputs in one place so the decision itself is pure.
    package struct Candidate: Equatable {
        package var id: Tab.ID
        package var title: String
        /// `URL.host`, or "" for about:blank and friends. Not the registrable domain —
        /// folding to that is `registrableDomain`'s job and is asserted separately.
        package var host: String

        package init(id: Tab.ID, title: String = "", host: String = "") {
            self.id = id
            self.title = title
            self.host = host
        }
    }

    // MARK: - Settings

    /// Six is Arc's number and it is a good one: five tabs fit in a strip and you can still
    /// point at the one you want; past six you start hunting. Clamped, because a junk value
    /// in defaults should not be able to offer at every second tab or never offer at all.
    ///
    /// One number, for one question — **Tidy's** question, both halves of it. It used to be
    /// two: this decided whether Tidy was *enabled* and `Look.tidyThreshold` decided whether
    /// it was *drawn*, with different counts behind each, so the sidebar showed a greyed-out
    /// Tidy from the sixth tab to the ninth and the user could see the feature and not use
    /// it. Now Tidy is shown and pressable on this one count, which defaults to
    /// `Look.tidyThreshold`.
    ///
    /// Clear is not on this number. It is not an AI feature, it has no setting of its own,
    /// and it appears at the fixed `Look.tidyThreshold` or on hover — see `offersClear(today:hovering:)`.
    package static var threshold: Int {
        get {
            let v = UserDefaults.vane.object(forKey: "tidyTabsThreshold") as? Int ?? Look.tidyThreshold
            return min(max(v, 2), 50)
        }
        set { UserDefaults.vane.set(min(max(newValue, 2), 50), forKey: "tidyTabsThreshold") }
    }

    /// Defaults on. Unlike the AI features this one has no hardware or privacy story to gate
    /// on — the fallback works everywhere — and it never acts on its own: `shouldOffer` only
    /// says "there is something to offer", the user still has to say yes.
    package static var enabled: Bool {
        get { UserDefaults.vane.object(forKey: "tidyTabs") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "tidyTabs") }
    }

    /// Keep review as the default; users can opt into applying a Tidy proposal directly.
    static var previewEnabled: Bool {
        get { UserDefaults.vane.object(forKey: "tidyPreview") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "tidyPreview") }
    }

    /// A name longer than this is not a group name, it is a sentence. Deliberately tighter
    /// than `AppleAI.titleLimit` (28) because this lands on a strip header, not in a tab.
    package static let nameLimit = 24
    /// More than this and the "grouping" is just the tab list with extra steps.
    package static let maxGroups = 8

    // MARK: - Offering

    /// The tabs this feature is allowed to touch: the loose ones in Today.
    ///
    /// Pinned tabs are excluded because a pinned tab is one the user has already put away by
    /// hand, in whatever folder they chose; regrouping it would take a row out of that
    /// folder. Favourites are out for the same reason and one more: a favourite is a tile in
    /// a grid, not a row in a list, and there is nowhere in a grid for a folder to go.
    ///
    /// A tab already inside a *Today* folder is out for that first reason exactly: it is
    /// filed, so it is already tidy. That is also what keeps a folder the user made by hand
    /// out of a tidy's way — no group names the tabs in it, so `Pins.relay` never empties it,
    /// and the undo, which takes back only `Done.folders`, has nothing of the user's to
    /// restore.
    package static func candidates(in store: TabStore) -> [Candidate] {
        let filed = store.todayShape.filed
        return store.tabs.filter {
            $0.kind == .today && !filed.contains($0.id.uuidString)
                && !store.isTabLocked($0.id) && store.split(containing: $0.id) == nil
        }.map {
            Candidate(id: $0.id, title: $0.title, host: $0.currentURL?.host ?? "")
        }
    }

    /// **The one rule.** Whether this window's Today section is a pile: enough tabs in it
    /// that two housekeeping actions over them are worth the room they take.
    ///
    /// It counts the Today section and nothing else, because that is the section the actions
    /// act on. Pinned tabs and favourites are not counted — they are not tidyable at all
    /// (see `candidates`), and a window whose only mess is a row of pins the user arranged
    /// on purpose is not messy. Nor is the tab being read discounted: it used to be, and the
    /// result was a sidebar that showed Tidy from the sixth Today tab and only let you press
    /// it at the ninth. A control that is on screen and refuses to work reads as broken,
    /// and there is no reading of "tidy my tabs" under which the one on screen is exempt.
    /// It is grouped like any other — grouping cannot dethrone it, because `TabStore.current`
    /// is an id and reordering an array does not change which id is in it.
    package nonisolated static func offersHousekeeping(today: Int, threshold: Int) -> Bool {
        today >= threshold
    }

    /// The fixed threshold used by the command bar, independent of Tidy's preference.
    static func offersHousekeeping(_ store: TabStore) -> Bool {
        offersHousekeeping(today: todayCount(store), threshold: Look.tidyThreshold)
    }

    /// Clear stays visible for a pile and is revealed on hover for any nonempty Today.
    /// Its availability is independent of Tidy's preference and threshold.
    package nonisolated static func offersClear(today: Int, hovering: Bool = false) -> Bool {
        today > 0 && (hovering || offersHousekeeping(today: today, threshold: Look.tidyThreshold))
    }

    /// Tidy specifically: the pile, plus the preference being on. Clear does not ask the
    /// second question — it is not an AI feature and has nothing to switch off.
    package nonisolated static func shouldOffer(today: Int, threshold: Int, enabled: Bool) -> Bool {
        enabled && offersHousekeeping(today: today, threshold: threshold)
    }

    package static func shouldOffer(_ store: TabStore) -> Bool {
        // The same windows `apply` refuses: a private window writes nothing down, so a
        // folder made in one would be a control that only ever says "Nothing to tidy".
        !store.isPrivate && !store.isLittle
            && shouldOffer(today: todayCount(store), threshold: threshold, enabled: enabled)
    }

    static func todayCount(_ store: TabStore) -> Int {
        store.tabs.filter { $0.kind == .today }.count
    }

    /// What the sidebar's Tidy control is, at this moment. Pure, so the row, the command bar
    /// and `check()` cannot disagree about when a spinner is showing.
    package enum Control: Equatable, Sendable {
        /// Not drawn at all: no pile, or the preference is off.
        case hidden
        /// Drawn, pressable.
        case tidy
        /// Drawn as a spinner and not pressable: a tidy is in flight for this window.
        case tidying
    }

    package nonisolated static func control(today: Int, threshold: Int, enabled: Bool,
                                    running: Bool) -> Control {
        // A tidy that is already running keeps its spinner even as its own work empties the
        // Today section past the threshold — otherwise the control vanishes mid-run and the
        // click looks like it did nothing, which is the whole complaint this is fixing.
        if running { return .tidying }
        return shouldOffer(today: today, threshold: threshold, enabled: enabled) ? .tidy : .hidden
    }

    static func control(_ store: TabStore) -> Control {
        control(today: todayCount(store), threshold: threshold, enabled: enabled,
                running: TidyProgress.shared.isRunning(store))
    }

    /// eTLD+1, approximately.
    ///
    /// ponytail: no public suffix list. Last two labels, unless the second-to-last is one of
    /// the handful of registry labels the world actually uses under a ccTLD, in which case
    /// three. Ceiling, stated plainly: this gets `bbc.co.uk` and `example.com.au` right and
    /// gets `foo.github.io` wrong — it says `github.io`, so two unrelated GitHub Pages sites
    /// would be grouped together. The cost of that error is two tabs sitting next to each
    /// other in a group the user can ignore. The cost of shipping and updating a 10,000-line
    /// suffix list for tab grouping is not worth paying.
    ///
    /// `nonisolated` because it is arithmetic on a string.
    package nonisolated static func registrableDomain(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("www.") { h.removeFirst(4) }
        let parts = h.split(separator: ".").map(String.init)
        // An IP address has no domain in it: every part counts.
        guard parts.count > 2, !parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return parts.joined(separator: ".") }
        let secondLevel: Set<String> = ["co", "com", "org", "net", "ac", "gov", "edu", "or", "ne"]
        let take = secondLevel.contains(parts[parts.count - 2]) ? 3 : 2
        return parts.suffix(take).joined(separator: ".")
    }



    /// One line, collapsed whitespace, no wrapping punctuation, capped at `nameLimit`.
    /// nil when there is nothing readable left.
    package static func tidy(_ name: String) -> String? {
        let line = name.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
        var s = words.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'`.,:;-–—()[]{}"))
        s = capped(s, at: nameLimit)
        return s.isEmpty ? nil : s
    }

    /// Cut to `limit` between words, or inside the first one when it alone is longer.
    package nonisolated static func capped(_ s: String, at limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = s.prefix(limit)
        guard s.dropFirst(limit).first != " ", let space = head.lastIndex(of: " ") else {
            return head.trimmingCharacters(in: .whitespaces)
        }
        return head[..<space].trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Applying, and taking it back

    /// The new strip order.
    ///
    /// Pure, and the reason every ordering assertion in `check()` needs no `Tab`:
    /// - pinned tabs come first, in exactly the order they were already in (the `TabStore`
    ///   invariant, which this must not be the thing that breaks)
    /// - then the tabs that were **already filed** when the tidy started, in their own
    ///   relative order, so a folder the user made by hand stays exactly where it was
    /// - then each group as one contiguous run, in group order
    /// - then the leftovers — claimed by nothing, filed nowhere — in their own relative
    ///   order, underneath the folders
    /// - **within** a group, tabs keep their current relative order, not the order the model
    ///   listed them in. That is what makes this idempotent: re-running on an already-tidy
    ///   strip reproduces it exactly.
    ///
    /// **The tidy's folders land at the head of Today, under anything the user filed there
    /// themselves.** With no hand-made folder that is the head outright, which is where
    /// Arc's Tidy puts them; with one, it stays put and the new folders queue under it. Both
    /// halves matter. Sweeping *everything* unclaimed to the tail sank a "Research" folder
    /// the user made to the bottom of the sidebar on every single tidy — a filed tab is
    /// unclaimed by definition (see `candidates`) — and keeping everything unclaimed where
    /// it was buried the tidy's own folders under every loose tab instead.
    ///
    /// Total in both directions: ids the groups invented are ignored, tabs the groups forgot
    /// are kept. The output is always a permutation of the input.
    package static func order(_ ids: [Tab.ID], pinned: Set<Tab.ID>, groups: [Group],
                      filed: Set<String> = []) -> [Tab.ID] {
        let rest = ids.filter { !pinned.contains($0) }
        var placed = Set<Tab.ID>()
        var runs: [Tab.ID] = []
        for g in groups {
            let members = Set(g.tabIDs)
            for id in rest where members.contains(id) && placed.insert(id).inserted {
                runs.append(id)
            }
        }
        let loose = rest.filter { !placed.contains($0) }
        return ids.filter { pinned.contains($0) }
            + loose.filter { filed.contains($0.uuidString) }
            + runs
            + loose.filter { !filed.contains($0.uuidString) }
    }

    /// Which groups become a folder, and in what order their tabs go into it.
    ///
    /// A group of one is not a folder, it is a label on a tab: singletons stay loose. Within
    /// a folder the tabs are laid down in `placement` order — the order `order(_:pinned:
    /// groups:)` decided — rather than the order the model listed them in, which is what
    /// makes tidying an already-tidy window reproduce exactly what is there.
    ///
    /// Pure, over ids, so `check()` can prove the whole shape of a tidy without a window,
    /// a folder or a `Tab`.
    package static func folders(for groups: [Group], placement: [Tab.ID],
                        live: Set<Tab.ID>) -> [(name: String, tabIDs: [Tab.ID])] {
        let rank = Dictionary(placement.enumerated().map { ($0.element, $0.offset) },
                              uniquingKeysWith: { a, _ in a })
        var claimed = Set<Tab.ID>()
        var out: [(name: String, tabIDs: [Tab.ID])] = []
        for g in groups {
            let members = g.tabIDs
                .filter { live.contains($0) && claimed.insert($0).inserted }
                .sorted { rank[$0, default: .max] < rank[$1, default: .max] }
            guard members.count >= 2 else {
                claimed.subtract(members)          // a singleton stays loose and unclaimed
                continue
            }
            out.append((name: g.name, tabIDs: members))
        }
        return out
    }

    /// What one tidy did, so undo can take all of it back. ponytail: a dictionary keyed on
    /// object identity rather than a property on `TabStore`, and stale entries for closed
    /// windows are pruned on the next apply.
    private struct Done {
        /// The whole strip's order before the tidy.
        var order: [Tab.ID]
        /// The folders this tidy made, in the order it made them.
        var folders: [UUID]
        var space: UUID?
    }
    // ponytail: no `kinds` any more. A tidy moves nothing between sections, so there is no
    // section to put back — the whole of what it did is the folders and the order.

    /// A stack per window, undone last-in-first-out. It used to be one record, and a second
    /// tidy silently wrote over it — so the first one's folders and moves became permanent
    /// without anybody being told. Each record holds the whole strip's order as it was, so
    /// unwinding them newest-first lands exactly where the window started.
    private static var saved: [ObjectIdentifier: [Done]] = [:]

    /// The preview and apply share this gate. A proposal cannot claim a tab twice,
    /// take a tab filed since planning, or disturb a split or a protected section.
    package static func reviewed(_ groups: [Group], in store: TabStore) -> [Group] {
        let eligible = Set(candidates(in: store).map(\.id))
        var claimed = Set<UUID>()
        return groups.prefix(maxGroups).compactMap { group in
            guard let name = tidy(group.name) else { return nil }
            let ids = group.tabIDs.filter { eligible.contains($0) && !claimed.contains($0) }
            let unique = ids.reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }
            guard unique.count >= 2 else { return nil }
            claimed.formUnion(unique)
            return Group(name: name, tabIDs: unique)
        }
    }

    /// Do it: each group of two or more becomes a named folder holding its tabs, and
    /// anything no group claimed is left exactly where it is.
    ///
    /// **This used to be a reorder and nothing else**, which is why "Tidy does nothing" was
    /// the honest report: on a window whose tabs already sat beside their siblings — which
    /// is most windows, most of the time, because tabs are opened from the page next to
    /// them — the new order equalled the old one and the whole thing was a no-op with no
    /// name, no folder and no toast to say so. Arc's Tidy Tabs makes folders, and a folder
    /// is the only outcome a user can actually see: it has the group's *name* on it.
    ///
    /// **The folders go in Today, where the tabs already are.** They used to go in Pinned,
    /// which meant a tidy quietly stopped every tab it touched from auto-archiving and made
    /// Clear skip them — a housekeeping feature whose side effect was to cancel the other
    /// housekeeping. Nothing here changes a tab's section any more: a tidied tab is an
    /// ordinary Today tab that happens to sit under a named row, so the sweep still takes it
    /// at twelve hours, ⌘W still archives it, and Clear still clears it. See
    /// `TabStore.todayShape`, which is the same `Pins` value the Pinned section uses.
    ///
    /// Returns how many folders it made. Zero means nothing happened and the caller should
    /// say so out loud rather than leaving the click in silence.
    @discardableResult
    static func apply(_ groups: [Group], to store: TabStore) -> Int {
        // A private window and a Little Vane have no Today shape written down and no tidy
        // offered; neither may be given folders that would vanish on the next relaunch.
        guard !store.isPrivate, !store.isLittle else { return 0 }
        let groups = reviewed(groups, in: store)
        let before = store.tabs.map(\.id)
        // `filed` is read before a thing has been filed, so it holds only what the *user* put
        // in a folder: those are the rows that keep their places, the new folders under them.
        let placement = order(before, pinned: Set(store.tabs.filter(\.stays).map(\.id)),
                              groups: groups, filed: store.todayShape.filed)
        // Only Today tabs are tidyable, and only ones that are still open.
        let live = Set(store.tabs.filter { $0.kind == .today }.map(\.id))
        let named = deduped(groups,
                            existing: store.todayShape.entries.compactMap(\.folder).map(\.name))
        let plan = folders(for: named, placement: placement, live: live)
        guard !plan.isEmpty else { return 0 }

        var done = Done(order: before, folders: [], space: store.currentSpaceID)
        // Build off-store: mutating a @Published value for each member publishes
        // every intermediate folder, even inside a single animation transaction.
        var shape = store.todayShape
        shape.sync(tabs: store.tabs.filter { $0.kind == .today }.map(\.id.uuidString))
        shape.removeEmptyFolders()

        // `Pins.newFolder` rather than `TabStore.newFolder`: the store's one is ⌘⇧N — it
        // opens the name field on the folder it just made and announces it — which is right
        // for one folder the user asked for and wrong for eight arriving at once, already
        // named by the plan.
        var arrival: [String] = []
        for group in plan {
            guard let folder = shape.newFolder(named: group.name) else { continue }
            done.folders.append(folder.id)
            arrival.append(folder.id.uuidString)
            for id in group.tabIDs {
                shape.move(id.uuidString, into: folder.id)
                arrival.append(id.uuidString)
            }
        }
        // Preserve the user's existing folders, followed by the new groups and
        // unclaimed tabs. The strip then follows the completed sidebar shape.
        shape.relay(placement.map(\.uuidString))
        Motion.list {
            store.sidebarObservation.withCompletedChanges {
                store.todayShape = shape
                store.applyOrder(.today)
                store.feedback.tidied(arrival)
            }
        }
        store.savePins()
        // And the rows' names, once each and only for the tabs that have not got one — being
        // filed in a folder is not a navigation, so a tab that already has a tidy title for
        // the page it is on needs nothing asked about it. See `TidyTitles.refresh`.
        let tidied = Set(plan.flatMap(\.tabIDs))
        for tab in store.tabs where tidied.contains(tab.id) { TidyHooks.refreshTitle(tab) }
        // `store.current` is untouched on purpose: it is an id, so the active tab is still
        // the active tab even if it has just moved into a folder, and assigning it would
        // re-fire the didSet that resumes tabs.
        let liveWindows = Set(TabStore.all.map(ObjectIdentifier.init))
        saved = saved.filter { liveWindows.contains($0.key) }
        saved[ObjectIdentifier(store), default: []].append(done)
        return done.folders.count
    }

    /// Group names, made unique against the folders Today already has — and against each
    /// other. "GitHub" beside an existing "GitHub" becomes "GitHub 2", then "GitHub 3": two
    /// folders with the same name on the same list are two folders you cannot tell apart,
    /// and the second tidy of a morning hits it every time.
    ///
    /// Suffixed rather than refused, and capped at `nameLimit` like every other name here —
    /// the counter is what has to survive the cap, so it is the head that is trimmed.
    ///
    /// Pure, over strings, so `check()` can drive it with no folder and no window.
    package static func deduped(_ groups: [Group], existing: [String]) -> [Group] {
        var taken = Set(existing.map { $0.lowercased() })
        return groups.map { g in
            guard taken.contains(g.name.lowercased()) else {
                taken.insert(g.name.lowercased())
                return g
            }
            var n = 2
            var candidate = g.name
            repeat {
                let suffix = " \(n)"
                candidate = String(g.name.prefix(nameLimit - suffix.count))
                    .trimmingCharacters(in: .whitespaces) + suffix
                n += 1
            } while taken.contains(candidate.lowercased()) && n < 100
            taken.insert(candidate.lowercased())
            return Group(name: candidate, tabIDs: g.tabIDs)
        }
    }

    /// The newest tidy of the Space on show; one made in another Space since waits its turn.
    private static func newest(in store: TabStore) -> Int? {
        saved[ObjectIdentifier(store)]?.lastIndex { $0.space == store.currentSpaceID }
    }

    package static func canUndo(_ store: TabStore) -> Bool {
        guard let at = newest(in: store), let done = saved[ObjectIdentifier(store)]?[at] else { return false }
        return done.folders.allSatisfy {
            store.todayShape.lockedFolders(for: $0.uuidString, unlocked: []).isEmpty
        }
    }

    /// Put the saved order back, allowing for tabs opened or closed in the meantime: what is
    /// still there goes back exactly where it was, anything new keeps its relative order at
    /// the tail. Pure, so `check()` can prove "exactly" means exactly.
    package static func restore(saved order: [Tab.ID], current: [Tab.ID]) -> [Tab.ID] {
        let live = Set(current)
        let known = Set(order)
        return order.filter { live.contains($0) } + current.filter { !known.contains($0) }
    }

    /// The last tidy, taken back — and pressed again, the one before it. Silently does
    /// nothing when there is nothing left to undo.
    ///
    /// Exactly reversed: the folders this tidy made are dissolved — their tabs stay exactly
    /// where they are, because nothing ever left Today — and then the strip is put back in
    /// the order it had. Only the folders *this tidy* made: a folder the user made during
    /// the tidy, or before it, is not the tidy's to delete.
    package static func undo(_ store: TabStore) {
        let key = ObjectIdentifier(store)
        guard canUndo(store), let at = newest(in: store), let done = saved[key]?.remove(at: at) else { return }
        store.feedback.cancelTidy()
        if saved[key]?.isEmpty == true { saved[key] = nil }
        var shape = store.todayShape
        for folder in done.folders {
            // Not `TabStore.deleteFolder`: that announces a deletion and mirrors it into
            // every other window showing this Space. These folders were made in this window
            // and have never been anywhere else.
            shape.remove(folder: folder)
        }
        let next = restore(saved: done.order, current: store.tabs.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: store.tabs.map { ($0.id, $0) })
        Motion.list {
            store.sidebarObservation.withCompletedChanges {
                store.tabs = next.compactMap { byID[$0] }
                // Tabs pinned since the tidy keep their new section and folder.
                store.normaliseSections()
                var pins = store.pins
                pins.sync(tabs: store.tabs.filter { $0.kind == .pinned }.map(\.id.uuidString))
                if pins != store.pins { store.pins = pins }
                store.applyOrder(.pinned)
                // Undo restores the strip's order, so Today's shape follows it.
                shape.sync(tabs: store.tabs.filter { $0.kind == .today }.map(\.id.uuidString))
                shape.removeEmptyFolders()
                shape.relay(store.tabs.map(\.id.uuidString))
                if shape != store.todayShape { store.todayShape = shape }
            }
        }
        store.savePins()
        axAnnounce("Undid the tidy.")
    }
}

/// Whether a tidy is in flight, and for which window. The sidebar's Tidy row and the command
/// bar both observe it: the label becomes a spinner, the row stops answering clicks, and the
/// command bar's row reads "Tidying…".
///
/// It exists because the work takes twelve seconds. `TidyTabs.plan` calls the on-device model
/// and that call is measured at 11.7–11.8s for ten tabs; a control that looks idle for twelve
/// seconds after being pressed has told the user it did nothing, which is exactly what was
/// reported. One tidy at a time, app-wide, because `AppleAI` admits one grouping request at a
/// time anyway.
///
/// ponytail: a stamp rather than a token type. Every start bumps it, and a finish that names
/// an older stamp is a run that was cancelled and replaced — it does not get to put the
/// spinner away for the run that is still going.
@MainActor package final class TidyProgress: ObservableObject {
    package static let shared = TidyProgress()

    /// The window whose tidy is running, or nil.
    @Published private(set) var running: ObjectIdentifier?
    private var stamp = 0
    private var watchdog: Task<Void, Never>?

    /// The longest the spinner may stay up, whatever happens behind it. `AppleAI.group`
    /// already races its own 30s sleep and loses gracefully, so this only catches an await
    /// that never returns at all — and its job is not to be right, it is to make sure a
    /// hung model session can never leave a control disabled for the life of the window.
    static let deadline: Duration = .seconds(35)

    /// Say a tidy has started, and get the stamp to hand back to `ended`. `onDeadline` is
    /// called if the run outlives `deadline`, so the caller can cancel its own task.
    @discardableResult
    package func began(_ store: TabStore, onDeadline: @escaping @MainActor () -> Void) -> Int {
        stamp += 1
        let mine = stamp
        running = ObjectIdentifier(store)
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.deadline)
            guard !Task.isCancelled else { return }
            onDeadline()
            self?.ended(mine)
        }
        return mine
    }

    /// A run finished or timed out. Ignored when a newer run has started since — see the
    /// note on the type.
    package func ended(_ mine: Int) {
        guard mine == stamp else { return }
        stop()
    }

    /// The user pressed Tidy again to cancel. The spinner goes **now**, rather than whenever
    /// the model call it was waiting on finally returns: `AppleAI.group` is not cancellation
    /// aware, so `Task.cancel()` only sets a flag the run reads on the way out and its
    /// `ended` can be twelve seconds away. Until it arrived the row stayed a spinner, and
    /// every press in the meantime was read as another cancel and swallowed.
    ///
    /// Bumping the stamp is what makes that safe: the cancelled run's own `ended` names a
    /// stamp that is no longer current and is ignored, so it cannot put away the spinner of
    /// whatever the user starts next.
    package func cancelled() {
        stamp += 1
        stop()
    }

    private func stop() {
        watchdog?.cancel()
        watchdog = nil
        running = nil
    }

    package func isRunning(_ store: TabStore) -> Bool { running == ObjectIdentifier(store) }
}
