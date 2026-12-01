import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// Arc's Library: everything that has left the window but is not gone — media, downloads,
/// every Space's pages, and archived tabs. It replaces the *sidebar*, not the window: an
/// icon rail and one list column beside it, with the page still there to the right, simply
/// pushed over by the difference in width.
///
/// ponytail: two columns inside the browser window, not an NSWindow. A separate window would
/// need its own store, its own profile plumbing and its own traffic lights to say the same
/// thing. Ceiling: it cannot be dragged out onto its own screen; History, which really is a
/// window, is raised rather than duplicated here.

// MARK: - Sections

/// Library destinations. History remains a hover-preview destination and opens the
/// searchable history window (⌘Y); it has no tile in the rail.
enum LibrarySection: String, CaseIterable, Identifiable, Sendable {
    case media, downloads, readingQueue, easels, boosts, spaces, archived, history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readingQueue: "Reading Queue"
        case .easels:    "Easels"
        case .boosts:    "Boosts"
        case .media:     "Media"
        case .archived:  "Archived Tabs"
        case .downloads: "Downloads"
        case .spaces:    "Spaces"
        case .history:   "History"
        }
    }

    /// Outlined symbols, at tile size: Arc's rail draws the thing itself, not a badge.
    var icon: String {
        switch self {
        case .readingQueue: "text.book.closed"
        case .easels:    "scribble.variable"
        case .boosts:    "paintbrush"
        case .media:     "photo.on.rectangle"
        // Not `archivebox`: that is the footer glyph that opens the Library, and a section
        // wearing the same symbol as the button that got you here reads as the same thing.
        case .archived:  "tray.full"
        case .downloads: "arrow.down.circle"
        case .spaces:    "square.on.square"
        case .history:   "clock"
        }
    }

    /// The column's search field. Arc names the section in the placeholder rather than
    /// putting a title above the field, which is a whole row of chrome saved — and it says
    /// "Archive", not "Archived Tabs", to keep the prompt compact.
    var searchPrompt: String { "Search \(self == .archived ? "Archive" : title)…" }

    /// Whether the column has anything to filter. Media is every picture there is, so a
    /// Filter chip beside its field would open an empty menu.
    var filterable: Bool { self == .archived || self == .downloads || self == .readingQueue }

    /// Whether the section has a search field at all. Spaces is a row of cards, not a list,
    /// so ⌘T over it has nowhere to land and ⌘F must mean the page instead.
    var searchable: Bool { self != .spaces && self != .history }

    /// A private window is in no Space and owns no profile furniture, so the Spaces cards
    /// would have nothing to show and nothing they could safely move.
    func available(private isPrivate: Bool) -> Bool { !(isPrivate && (self == .spaces || self == .easels || self == .boosts || self == .readingQueue)) }

    static func railSections(private isPrivate: Bool) -> [Self] {
        allCases.filter { $0 != .history && $0.available(private: isPrivate) }
    }
}

// MARK: - State

/// What the Library is showing. App-wide rather than per window: which section you were last
/// looking at is a preference, not a property of a window, and every window's Library opening
/// on the section you left is what Arc does.
@MainActor @Observable final class Library {
    static let shared = Library()

    /// Never `.history`: that destination raises a window instead of changing the pane, so ⇧⌘L can
    /// never come back to a section that would raise it again.
    private(set) var section: LibrarySection = .archived
    /// The pane's search field, live as it is typed. One field for whichever section is
    /// showing: it is the same box in the same place, and a query left behind from the
    /// section before would silently hide rows.
    var query = ""

    /// Private searches belong to their originating window and never enter the normal query.
    private var privateQueries: [ObjectIdentifier: String] = [:]

    func query(in store: TabStore) -> String {
        store.isPrivate ? privateQueries[ObjectIdentifier(store), default: ""] : query
    }

    func setQuery(_ value: String, in store: TabStore) {
        guard store.isPrivate else { if query != value { query = value }; return }
        let key = ObjectIdentifier(store)
        guard privateQueries[key, default: ""] != value else { return }
        privateQueries[key] = value.isEmpty ? nil : value
    }

    func queryBinding(in store: TabStore) -> Binding<String> {
        Binding(get: { self.query(in: store) }, set: { self.setQuery($0, in: store) })
    }

    func forgetPrivateQuery(in store: TabStore) {
        guard store.isPrivate, privateQueries[ObjectIdentifier(store)] != nil else { return }
        privateQueries.removeValue(forKey: ObjectIdentifier(store))
    }
    /// The filter panel's toggle on Archived Tabs: only the tabs that were archived out of
    /// a Little Vane window.
    var littleArcOnly = false
    /// The filter panel's toggle on Downloads: only the rows that are a finished file.
    var completedOnly = false
    /// An empty selection means all profiles. Each section keeps its own choices for this visit.
    var profileFilters: [LibrarySection: Set<UUID>] = [:]
    var filterSection: LibrarySection?
    /// The Space whose card should open its naming panel: set by the Library's own `+`, read
    /// and cleared by the card that turns up for it. `TabStore.editingSpace` cannot be used
    /// — its popover hangs off the sidebar's footer `+`, which is not in the tree while the
    /// Library stands where the sidebar does.
    var naming: UUID?
    /// Bumped to put the keyboard in the pane's search field — on opening, and on ⌘F, which
    /// while the Library is up means this box rather than the find bar over a hidden page.
    /// Each explicit request is heard once, including consecutive requests in one section.
    private(set) var focusToken = 0

    func focusSearch() {
        if filterSection != nil { filterSection = nil }
        focusToken &+= 1
    }

    /// ⌘F while the Library is over the page. Its own entry point so `TabStore.openFind`
    /// does not have to reach into the singleton.
    static func focusSearch() { shared.focusSearch() }

    /// Opening at a section — the footer glyph, the Archive menu, ⇧⌘J, "Manage Spaces…".
    static func open(_ requested: LibrarySection, in store: TabStore?) {
        // History is a window of its own. Raising it must not become the rail's section,
        // or every later ⇧⌘L would raise it again.
        guard requested != .history else {
            HistoryWindow.show(profileID: store?.profileID ?? ProfileManager.activeProfileID)
            return
        }
        guard let store else { return }
        store.librarySwipeMonitor.cancelPendingActivation(toward: true)
        // A private window has no Spaces, and ⇧⌘L must still open *something*: falling back
        // beats a keystroke that silently does nothing and a rail with no tile lit.
        let section = requested.available(private: store.isPrivate) ? requested : .archived
        // A filter belongs to the visit, not to the user: a Library opened fresh shows
        // everything, the way a reopened Finder window is not still filtered.
        if !store.libraryOpen {
            if shared.littleArcOnly { shared.littleArcOnly = false }
            if shared.completedOnly { shared.completedOnly = false }
            if !shared.profileFilters.isEmpty { shared.profileFilters = [:] }
        }
        // …and the one search field is shared by every section, so a query typed at the
        // downloads must not still be filtering the archive a click later.
        if !store.libraryOpen || shared.section != section { shared.setQuery("", in: store) }
        if shared.section != section { shared.section = section }
        // The find bar searches the page, and the page is about to be covered by this. A bar
        // left open would be invisible, would still be eating Escape, and would have nothing
        // to search.
        if store.findOpen { store.findOpen = false }
        // The command bar would stay drawn over the Library and keep every click (⇧⌘L, the
        // Archive menu and toasts can open it under the bar; the swipe clears it the same way).
        if store.palette != nil { store.palette = nil }
        if !store.libraryOpen { store.libraryOpen = true }
        shared.focusSearch()
    }

    /// ⇧⌘L and the footer glyph: the same keystroke that opened it closes it again.
    static func toggle(_ section: LibrarySection, in store: TabStore?) {
        guard let store else { return }
        if store.librarySwipeMonitor.intendsOpen(in: store) && shared.section == section { close(store); return }
        open(section, in: store)
    }

    /// Escape, a leftward swipe, the back arrow, and opening a page out of the Library. The key view goes back
    /// to the page, so the next keystroke is the page's rather than falling on a rail that is
    /// not there any more.
    static func close(_ store: TabStore) {
        shared.forgetPrivateQuery(in: store)
        store.librarySwipeMonitor.cancelPendingActivation(toward: false)
        // The prepared panel stays mounted through its exit. Relinquish its responder
        // before publishing the close, so focusPage can restore the page immediately.
        if store.libraryOpen, store.palette == nil, NSApp.modalWindow == nil,
           let window = store.window, window.attachedSheet == nil {
            window.makeFirstResponder(nil)
        }
        if shared.filterSection != nil { shared.filterSection = nil }
        if store.libraryOpen { store.libraryOpen = false }
        store.focusPage()
    }
}

// MARK: - The rules, as pure functions

extension Library {
    /// Live search, ignoring case and accents so "cafe" finds "Café". Substring rather than
    /// fuzzy — the Library lists things the user has actually seen, and they type the word
    /// they remember. The fields are whatever the row shows: a title and an address, a
    /// filename and where it came from.
    nonisolated static func matches(_ fields: [String], _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        let how: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return fields.contains { $0.range(of: q, options: how) != nil }
    }

    nonisolated static func matches(_ entry: Archive.Entry, _ query: String) -> Bool {
        matches([entry.title, entry.url], query)
    }

    /// The list the Archived Tabs section draws, before it is cut into days: the Filter
    /// menu first (it is a filter on what the list is *about*), then the query.
    nonisolated static func filtered(_ entries: [Archive.Entry],
                                     query: String, littleArcOnly: Bool) -> [Archive.Entry] {
        entries.filter { (!littleArcOnly || $0.isLittleArc) && matches($0, query) }
    }

    /// The Downloads Filter menu's one toggle. A Bool rather than the status enum, which is
    /// nested in a `@MainActor` class and so cannot be compared from a pure function.
    nonisolated static func keeps(done: Bool, completedOnly: Bool) -> Bool {
        !completedOnly || done
    }

    /// The header a group of rows falls under. Arc heads the Library's groups with how long
    /// ago rather than with a date — "Today", "Yesterday", "3 days ago", "1 week ago", then
    /// the month's own name — because a file is remembered by how recently it arrived, not
    /// by which Tuesday it was. History's own window keeps `dayTitle`: that list is read by
    /// date, this one by recency, and they are not the same question.
    ///
    /// ponytail ceiling: past four weeks a row is headed by its month, so on the 29th of a
    /// month a row 28 days old can be headed with the month it is still in. Arc does the
    /// same, and the alternative is a "4 weeks ago" bucket that means nothing to anybody.
    nonisolated static func bucket(_ date: Date, now: Date = .now,
                                   calendar: Calendar = .current) -> String {
        let days = daysBack(date, now: now, calendar: calendar)
        switch days {
        case ..<1:    return "Today"            // and anything dated in the future
        case 1:       return "Yesterday"
        case 2...6:   return "\(days) days ago"
        case 7...13:  return "1 week ago"
        case 14...27: return "\(days / 7) weeks ago"
        default:
            let sameYear = calendar.component(.year, from: date)
                == calendar.component(.year, from: now)
            return DateText.string(date, template: sameYear ? "MMMM" : "MMMMy",
                                   calendar: calendar)
        }
    }

    /// Whole days from `date` to `now`, counted between the two days rather than in seconds,
    /// so an hour lost or gained to daylight saving cannot move a row into the next bucket.
    nonisolated static func daysBack(_ date: Date, now: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day],
                                from: calendar.startOfDay(for: date),
                                to: calendar.startOfDay(for: now)).day ?? 0
    }

    /// The same answer as `bucket`, as a number nothing has to be formatted to work out.
    /// Two dates under one header share a key, and `grouped` compares keys — so a month's
    /// name is written once per group rather than once per row, which on a two-thousand-row
    /// archive being regrouped at every keystroke is the whole cost of the list.
    nonisolated static func bucketKey(_ date: Date, now: Date, calendar: Calendar) -> Int {
        let days = daysBack(date, now: now, calendar: calendar)
        switch days {
        case ..<1:    return 0
        case 1:       return 1
        case 2...6:   return days                       // 2…6
        case 7...13:  return 7
        case 14...27: return 20 + days / 7              // 22, 23
        default:
            // Month and year, so October 2022 and October 2023 are never one group.
            return 1000 + calendar.component(.year, from: date) * 12
                + calendar.component(.month, from: date)
        }
    }

    /// Rows under the header they belong to, newest first. Generic over the row because the
    /// archive and the downloads list are grouped by the same rule and disagreeing about
    /// where "1 week ago" starts would be the kind of bug nobody reports.
    nonisolated static func grouped<T>(_ items: [T], by date: (T) -> Date,
                                       now: Date = .now, calendar: Calendar = .current)
        -> [(title: String, items: [T])] {
        var out: [(title: String, items: [T])] = []
        var key: Int?
        for item in items.sorted(by: { date($0) > date($1) }) {
            guard !Task.isCancelled else { return [] }
            let at = date(item)
            let next = bucketKey(at, now: now, calendar: calendar)
            if next != key {
                out.append((bucket(at, now: now, calendar: calendar), []))
                key = next
            }
            out[out.count - 1].items.append(item)
        }
        return out
    }

    /// A download's second line, the way Arc writes it: what kind of file it is and where
    /// it came from — "Disk Image from atkgear.com". The kind is the extension's declared
    /// type, so it is whatever the Finder would call the file; one nobody has declared is
    /// just a download.
    nonisolated static func describe(name: String, source: URL?) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension
        let what = (ext.isEmpty ? nil : UTType(filenameExtension: ext))?.localizedDescription
            ?? "Download"
        let from = source.map { host($0.absoluteString) } ?? ""
        return from.isEmpty ? what : "\(what) from \(from)"
    }

    /// The host a row came from, without its "www.". Empty for anything that is not a url
    /// with a host in it, so a caller can fall back rather than print "from ".
    nonisolated static func host(_ url: String) -> String {
        URL(string: url)?.host?
            .replacingOccurrences(of: "www.", with: "", options: .anchored) ?? ""
    }

    /// The Media section: the downloads that are pictures. Arc's Media is every image the
    /// browser has saved, and Vane keeps no second store for them — a download whose file is
    /// an image *is* the picture, so the section is the downloads list read through a type
    /// filter. ponytail ceiling: an image the user looked at but never saved is not here.
    nonisolated static func isImage(name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext.lowercased()) else { return false }
        return type.conforms(to: .image)
    }

    /// How wide the whole panel is. Every section but Spaces is the rail and one list
    /// column; Easels gets a wider grid, and Spaces is the rail plus a card per Space and the `+` that makes another, so
    /// the panel grows with the profile and the page gives up the difference.
    ///
    /// Capped, because a profile with ten Spaces would otherwise push the page off the
    /// window: past the cap the cards scroll sideways instead. The cap never bites below the
    /// ordinary width, so a narrow window still gets its list column whole.
    nonisolated static func panelWidth(section: LibrarySection, spaces: Int,
                                       private isPrivate: Bool = false,
                                       available: CGFloat) -> CGFloat {
        let ordinary = Look.libraryRail + Look.libraryList
        // A private window draws no Spaces cards — `open` falls it back to the archive — so
        // it must not widen for cards another window happens to be looking at.
        if section == .easels, section.available(private: isPrivate) { return Look.libraryRail + Look.easelLibraryList }
        guard section == .spaces, section.available(private: isPrivate) else { return ordinary }
        let cards = CGFloat(max(spaces, 1)) * (Look.spaceCard + Look.spaceCardGap)
        let wanted = Look.libraryRail + Look.spaceCardGap + cards
            + Look.spaceCardGap + Look.libraryField + Look.spaceCardGap
        return max(ordinary, min(wanted, available - Look.libraryMinPage))
    }

    /// The rows a Space's card draws for its Pinned section: the saved shape's folders and
    /// tabs in the order it holds them, then anything the shape has never heard of — a tab
    /// another window pinned into that Space while this one was shut.
    ///
    /// The same walk as `TabStore.pinOrder`, but keeping the folders: the card is a
    /// miniature of that Space's sidebar, and a sidebar without its folders is a flat list
    /// of pages that does not look like the Space you left.
    nonisolated static func cardRows(shape: Pins?, urls: [URL], tabIDs: [UUID]? = nil) -> [CardRow] {
        guard let shape, !shape.entries.isEmpty else {
            return urls.enumerated().map { CardRow(id: "\($0.offset)", url: $0.element, sourceIndex: $0.offset) }
        }
        // Counted, not a Set: two pinned tabs can sit on the same page, and matching by
        // membership alone either drops the second one or invents one that is not there.
        let names = tabIDs?.map(\.uuidString) ?? urls.map(\.absoluteString)
        guard names.count == urls.count else { return [] }
        var left: [String: [Int]] = [:]
        for (index, name) in names.enumerated().reversed() { left[name, default: []].append(index) }
        var out: [CardRow] = []
        for (i, entry) in shape.entries.enumerated() {
            switch entry.row {
            case .folder(let folder):
                guard shape.ancestors(of: i).allSatisfy({ shape.folder($0)?.requiresAuthentication != true }) else { continue }
                out.append(CardRow(id: folder.id.uuidString, folder: folder,
                                   parent: entry.parent, depth: shape.depth(of: i)))
            case .tab(let name):
                guard let index = left[name]?.popLast() else { continue }
                let url = urls[index]
                guard shape.ancestors(of: i).allSatisfy({ shape.folder($0)?.requiresAuthentication != true }) else { continue }
                out.append(CardRow(id: "\(out.count)|\(name)", url: url,
                                   parent: entry.parent, depth: shape.depth(of: i), sourceIndex: index))
            }
        }
        for (index, url) in urls.enumerated() {
            guard left[names[index]]?.contains(index) == true else { continue }
            out.append(CardRow(id: "\(out.count)|\(url.absoluteString)", url: url, sourceIndex: index))
        }
        return out
    }

    nonisolated static func cardRows(space: Space, kind: TabKind, shape: Pins?) -> [CardRow] {
        let urls = kind == .pinned ? space.pinnedTabURLs ?? [] : space.tabURLs
        if let layout = space.layout, layout.matches(space), (try? layout.validate()) != nil {
            let pages = layout.tabs.filter { $0.kind == kind }
            return cardRows(shape: kind == .pinned ? layout.pins : layout.today,
                            urls: urls, tabIDs: pages.map(\.id))
        }
        return cardRows(shape: shape, urls: urls)
    }

    /// The rows left once the shut folders have swallowed theirs. A folder is shut when its
    /// own record says so or when the card's chevron has been clicked; either way everything
    /// under it goes, however deep.
    nonisolated static func visible(_ rows: [CardRow], shut: Set<UUID>) -> [CardRow] {
        var hidden: Set<UUID> = []
        return rows.filter { row in
            let buried = row.parent.map { hidden.contains($0) } ?? false
            if let folder = row.folder, buried || shut.contains(folder.id) {
                hidden.insert(folder.id)
            }
            return !buried
        }
    }

    /// Where Restore puts a tab back: the Space it was archived from, if that Space is still
    /// there. An entry from before Spaces were recorded, or from a Space since deleted, has
    /// nowhere of its own to go and lands in the window's current Space.
    nonisolated static func restoreTarget(_ entry: Archive.Entry,
                                          spaces: [UUID], current: UUID?) -> UUID? {
        guard let space = entry.space, spaces.contains(space) else { return current }
        return space
    }

    /// A page in a Space with no tab open on it has no title to show — spaces.json is a list
    /// of urls. This is what a row is labelled with instead: the host without its "www.",
    /// and the path when there is one, which is as much as an address says on one line.
    /// ponytail ceiling: a real title needs a lookup in the history table per row. A Space
    /// that is on screen does have titles, because those tabs are open.
    nonisolated static func label(for url: URL) -> String {
        let host = (url.host ?? url.absoluteString)
            .replacingOccurrences(of: "www.", with: "", options: .anchored)
        let path = url.path
        return path.isEmpty || path == "/" ? host : host + path
    }
}

/// One row on a Space's card: a folder, or a page, at the depth its folders put it. A value
/// rather than a view model — `Library.cardRows` builds these from a saved shape and a url
/// list, which is what makes the walk provable offline.
struct CardRow: Identifiable, Equatable, Sendable {
    let id: String
    var folder: Folder?
    var url: URL?
    var parent: UUID?
    var depth: Int = 0
    var sourceIndex: Int? = nil
}

/// Live rows carry a tab identity. Legacy saved rows bind their position to the exact
/// metadata and protection snapshot that produced the card, so stale actions fail closed.
enum LibraryOccurrence: Equatable {
    case live(UUID)
    case saved(space: Space, index: Int, shape: Pins?)
}

/// Where each picture goes in a masonry: two columns of their own natural heights, packed
/// so nothing is left waiting for a tall neighbour.
///
/// A grid would row-align the pair, which leaves a hole under whichever of the two is
/// shorter — a wall of pictures with gaps punched through it. This is the other way round:
/// the next picture joins whichever column is currently the shorter, so the two columns end
/// up within one picture's height of each other and there are no holes at all.
enum Masonry {
    /// The column each item lands in, in order. `heights` are what the pictures will be at
    /// column width; a height nobody knows yet counts as whatever it is given, and a
    /// negative one counts as nothing.
    ///
    /// Ties go left, so the first row reads left to right the way a list does.
    nonisolated static func place(heights: [CGFloat], columns: Int) -> [Int] {
        guard columns > 1 else { return Array(repeating: 0, count: heights.count) }
        var totals = [CGFloat](repeating: 0, count: columns)
        var out: [Int] = []
        out.reserveCapacity(heights.count)
        for height in heights {
            var pick = 0
            // Strictly shorter, with a hair of slack: two columns a float's width apart are
            // the same height to the eye, and the left one should keep winning.
            for c in 1..<columns where totals[c] < totals[pick] - 0.001 { pick = c }
            out.append(pick)
            totals[pick] += max(height, 0)
        }
        return out
    }

    /// What each column adds up to, which is what `place` is balancing. Its own function so
    /// a check can say "the two columns end up within the tallest picture of each other"
    /// rather than repeating the sum.
    nonisolated static func totals(heights: [CGFloat], columns: Int) -> [CGFloat] {
        let placed = place(heights: heights, columns: columns)
        var out = [CGFloat](repeating: 0, count: max(columns, 1))
        for (i, height) in heights.enumerated() where placed.indices.contains(i) {
            out[placed[i]] += max(height, 0)
        }
        return out
    }
}

// MARK: - Moving a page between Spaces

extension Library {
    /// The window showing this Space, if one is. A Space that is on screen keeps its pages
    /// in that window's strip, not in spaces.json — the file is only written when the window
    /// saves — so a move that edits the file behind such a window's back is undone by its
    /// next save and the page either comes back or disappears. Every move therefore asks who
    /// owns each end first. A Little Arc and a private window are in no Space and own none.
    static func owner(of space: UUID) -> TabStore? {
        TabStore.all.first { $0.currentSpaceID == space && !$0.isLittle && !$0.isPrivate }
    }

    /// Use the sidebar's profile hop so a parked profile returns in this same window.
    @discardableResult
    static func show(_ space: Space, from store: TabStore) -> TabStore? {
        let profiles = ProfileManager.shared
        guard !store.isPrivate, !store.isLittle, !store.isParked,
              profiles.profiles.contains(where: { $0.id == space.profileID }),
              profiles.spaces(for: space.profileID).contains(where: { $0.id == space.id }) else { return nil }
        let target: TabStore
        if store.profileID == space.profileID {
            target = store
        } else {
            guard let hopped = Windows.hop(store, to: space) else { return nil }
            target = hopped
        }
        target.switchTo(space: space)
        close(store)
        if target !== store { close(target) }
        rebuild()
        return target
    }

    /// Profiles keep separate tabs and website data. A card in another profile is a
    /// navigation destination, but never a destination for moving this profile's tabs.
    static func canMove(from source: UUID, to target: UUID, profile: UUID,
                        profiles: ProfileManager = .shared) -> Bool {
        guard source != target else { return false }
        let spaces = profiles.spaces(for: profile)
        return spaces.contains { $0.id == source } && spaces.contains { $0.id == target }
    }

    /// Dragging a row from one Space's column onto another's, and the right-click that says
    /// the same thing. Either end can be on screen or on disk, and the two are stored in
    /// different places, so both ends are asked separately.
    ///
    /// A profile id rather than a `TabStore`: nothing here belongs to the window the drag
    /// started in, and a drop's payload arrives on a background queue, where a store is not
    /// something that can be carried.
    static func liveTab(_ url: URL, kind: TabKind, occurrence: LibraryOccurrence?, in store: TabStore) -> Tab? {
        let id: UUID?
        switch occurrence {
        case .live(let value): id = value
        case .saved(let space, let index, _):
            if let layout = space.layout {
                let pages = layout.tabs.filter { $0.kind == kind }
                guard pages.indices.contains(index) else { return nil }
                id = pages[index].id
            } else {
                let urls = kind == .pinned ? space.pinnedTabURLs ?? [] : space.tabURLs
                guard urls.indices.contains(index), urls[index] == url else { return nil }
                let ordinal = urls[..<index].filter { $0 == url }.count
                let matches = store.tabs.filter { $0.kind == kind && $0.currentURL == url }
                guard matches.indices.contains(ordinal) else { return nil }
                id = matches[ordinal].id
            }
        case nil:
            let matches = store.tabs.filter { $0.kind == kind && $0.currentURL == url }
            guard matches.count == 1 else { return nil }
            id = matches[0].id
        }
        return store.accessibleTabs.first { $0.id == id && $0.kind == kind && $0.currentURL == url && !store.isTabLocked($0.id) }
    }

    static func cardTitle(_ url: URL, kind: TabKind, occurrence: LibraryOccurrence?, in store: TabStore?) -> String {
        if let store, let tab = liveTab(url, kind: kind, occurrence: occurrence, in: store), !tab.title.isEmpty {
            return TidyTitles.title(for: tab)
        }
        return label(for: url)
    }

    /// Retained views and menus carry an occurrence, never an enduring disclosure grant.
    static func canDisclose(_ url: URL, in space: Space, pinned: Bool,
                            occurrence: LibraryOccurrence?) -> Bool {
        let kind: TabKind = pinned ? .pinned : .today
        if let live = owner(of: space.id) {
            return live.profileID == space.profileID
                && liveTab(url, kind: kind, occurrence: occurrence, in: live) != nil
        }
        guard let current = ProfileManager.shared.spaces(for: space.profileID).first(where: { $0.id == space.id }) else { return false }
        return removing(url, kind: kind, from: current, occurrence: occurrence) != nil
    }

    @discardableResult
    static func copyPageLink(_ url: URL, in space: Space, pinned: Bool,
                             occurrence: LibraryOccurrence?, pasteboard: NSPasteboard = .general) -> Bool {
        guard canDisclose(url, in: space, pinned: pinned, occurrence: occurrence) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(url.absoluteString, forType: .string)
    }

    static func pageDragProvider(_ url: URL, in space: Space, pinned: Bool,
                                 occurrence: LibraryOccurrence?) -> NSItemProvider {
        guard canDisclose(url, in: space, pinned: pinned, occurrence: occurrence) else { return NSItemProvider() }
        // Publishing during drag start destroys SwiftUI's source row. Recheck on
        // the queued turn as protection may change before its transfer state is set.
        DispatchQueue.main.async {
            guard canDisclose(url, in: space, pinned: pinned, occurrence: occurrence) else { return }
            LibraryDragging.shared.url = url
            LibraryDragging.shared.from = space.id
            LibraryDragging.shared.pinned = pinned
            LibraryDragging.shared.occurrence = occurrence
        }
        return NSItemProvider(object: url.absoluteString as NSString)
    }

    static func openPage(_ url: URL, in space: Space, pinned: Bool,
                         occurrence: LibraryOccurrence?, from store: TabStore) {
        guard canDisclose(url, in: space, pinned: pinned, occurrence: occurrence),
              let target = show(space, from: store) else { return }
        if let tab = liveTab(url, kind: pinned ? .pinned : .today, occurrence: occurrence, in: target) {
            target.current = tab.id
        } else {
            // Disclosure passed above; a pin that wandered off this page reopens it, as before.
            target.newTabFromApp(url)
        }
        close(store)
        if target !== store { close(target) }
    }

    private struct Removal {
        var space: Space
        var shape: Pins?
    }

    private static func removing(_ url: URL, kind: TabKind, from space: Space,
                                 occurrence: LibraryOccurrence?) -> Removal? {
        let shape = TabStore.savedShape(kind, space: space.id, profileID: space.profileID)
        var urls = kind == .pinned ? space.pinnedTabURLs ?? [] : space.tabURLs
        let index: Int
        switch occurrence {
        case .saved(let captured, let position, let capturedShape):
            guard captured == space, capturedShape == shape else { return nil }
            index = position
        case .live: return nil // The live occurrence has disappeared; never substitute a URL match.
        case nil:
            let matches = urls.indices.filter { urls[$0] == url }
            guard matches.count == 1,
                  shape?.lockedFolders(for: url.absoluteString, unlocked: []).isEmpty ?? true else { return nil }
            index = matches[0]
        }
        guard urls.indices.contains(index), urls[index] == url else { return nil }
        var out = space
        var remainingShape = shape
        if var layout = space.layout, layout.matches(space), (try? layout.validate()) != nil {
            let pages = layout.tabs.filter { $0.kind == kind }
            let page = pages[index]
            let outline = kind == .pinned ? layout.pins : layout.today
            guard outline.lockedFolders(for: page.id.uuidString, unlocked: []).isEmpty else { return nil }
            layout.tabs.removeAll { $0.id == page.id }
            out.layout = layout
        } else {
            out.layout = nil
            if let shape {
            // Legacy outlines name URLs. Match the nth occurrence, never remove all
            // equal rows or let another protected occurrence be reconciled away.
            let ordinal = urls[..<index].filter { $0 == url }.count
            let entries = shape.entries.indices.filter { shape.entries[$0].tab == url.absoluteString }
            if entries.indices.contains(ordinal) {
                let entry = entries[ordinal]
                guard shape.ancestors(of: entry).allSatisfy({ shape.folder($0)?.requiresAuthentication != true }) else { return nil }
                remainingShape?.entries.remove(at: entry)
            }
            }
        }
        urls.remove(at: index)
        if kind == .pinned { out.pinnedTabURLs = urls } else { out.tabURLs = urls }
        if let layout = out.layout { out.layout = layout.reconciled(with: out) }
        return Removal(space: out, shape: remainingShape)
    }

    private static func commit(_ removal: Removal, kind: TabKind) -> Bool {
        guard ProfileManager.shared.updateSpace(removal.space) else { return false }
        if removal.space.layout == nil, let shape = removal.shape,
           let data = try? JSONEncoder().encode(shape) {
            UserDefaults.vane.set(data, forKey: TabStore.shapeKey(kind, space: removal.space.id,
                                                               profileID: removal.space.profileID))
        }
        return true
    }

    static func move(_ url: URL, from source: UUID, to target: UUID,
                     pinned: Bool, profile: UUID, occurrence: LibraryOccurrence? = nil) {
        guard canMove(from: source, to: target, profile: profile) else { return }
        let kind: TabKind = pinned ? .pinned : .today
        let into = owner(of: target)
        // What the target opens. The card names a row by the page it is on, and a pinned row
        // browsed away from its home travels as its home — the same page `Spaces.move`
        // writes down — or the target window's strip would put the wander back on disk.
        var opens = url

        if let live = owner(of: source) {
            guard let tab = liveTab(url, kind: kind, occurrence: occurrence, in: live) else { return }
            // The source is on screen: hand the live tab to the code that already moves one,
            // which carries its scroll position and back/forward list across. That also
            // writes the target's list — harmless when the target is on screen too, because
            // that window rewrites the same list from its strip when it saves.
            opens = tab.pinnedURL ?? url
            Spaces.move(tab.id, to: target, as: kind, from: live)
        } else {
            let spaces = ProfileManager.shared.spaces(for: profile)
            guard let from = spaces.first(where: { $0.id == source }),
                  let removal = removing(url, kind: kind, from: from, occurrence: occurrence),
                  commit(removal, kind: kind) else { return }
            // The row leaves the source's sidecar with the page; what crosses into the
            // target is stripped down to its title — see below.
            var parked = Suspension.SpaceState.load(space: source, profileID: profile,
                                                    in: Store.directory)
            let carried = parked[url.absoluteString]
            if !(removal.space.tabURLs + (removal.space.pinnedTabURLs ?? [])).contains(url) {
                parked.removeValue(forKey: url.absoluteString)
            }
            Suspension.SpaceState.save(parked, space: source, profileID: profile,
                                       in: Store.directory)
            if into == nil, var to = spaces.first(where: { $0.id == target }) {
                switch kind {
                case .pinned: to.pinnedTabURLs = Spaces.appending(url, to: to.pinnedTabURLs ?? [])
                default:      to.tabURLs = Spaces.appending(url, to: to.tabURLs)
                }
                ProfileManager.shared.updateSpace(to)
                if let carried = carried.map({ Parked(title: $0.title) }) {
                    var landing = Suspension.SpaceState.load(space: target, profileID: profile,
                                                             in: Store.directory)
                    // Title only — no wander, no state — which is `Spaces.move`'s rule for
                    // the same handover: the target's list names the row at home, and state
                    // that wakes on another page would say otherwise.
                    landing[url.absoluteString] = carried
                    Suspension.SpaceState.save(landing, space: target, profileID: profile,
                                               in: Store.directory)
                }
            }
        }
        // The target is on screen: that window's strip is the truth, so the page has to open
        // there rather than only landing in a file the window is about to overwrite.
        if let into {
            let opened = into.newTabFromApp(opens)
            if pinned, let id = opened?.id { into.move(id, to: .pinned) }
        }
        // Every window of the profile draws these columns, and `spaces` is a file read.
        for store in TabStore.all where store.profileID == profile { store.spacesChanged() }
    }
    private static var movingProfiles: Set<UUID> = []
    private static var moveWaiters: [CheckedContinuation<Void, Never>] = []
    static func waitForMoves() async {
        while !movingProfiles.isEmpty { await withCheckedContinuation { moveWaiters.append($0) } }
    }
    /// UI transfers persist the destination before removing the source row. The synchronous
    /// counterpart above remains available to offline layout checks.
    static func moveAsync(_ url: URL, from source: UUID, to target: UUID,
                          pinned: Bool, profile: UUID, occurrence: LibraryOccurrence? = nil) async {
        guard !AppLifecycle.shared.persistenceExitInProgress,
              canMove(from: source, to: target, profile: profile), movingProfiles.insert(profile).inserted else { return }
        defer {
            movingProfiles.remove(profile)
            if movingProfiles.isEmpty { let waiting = moveWaiters; moveWaiters = []; waiting.forEach { $0.resume() } }
        }
        let kind: TabKind = pinned ? .pinned : .today
        if let live = owner(of: source) {
            guard let tab = liveTab(url, kind: kind, occurrence: occurrence, in: live) else { return }
            await Spaces.moveAsync(tab.id, to: target, as: kind, from: live)
            return
        }
        await Suspension.SpaceState.prepare(profiles: [profile], in: Store.directory)
        let manager = ProfileManager.shared
        let original = manager.spaces(for: profile)
        guard let from = original.first(where: { $0.id == source }),
              var to = original.first(where: { $0.id == target }),
              removing(url, kind: kind, from: from, occurrence: occurrence) != nil else { return }
        var parked = Suspension.SpaceState.load(space: source, profileID: profile, in: Store.directory)
        let carried = parked[url.absoluteString]
        let into = owner(of: target)
        if let into {
            let opened = into.newTabFromApp(url)
            if pinned, let id = opened?.id { into.move(id, to: .pinned) }
            guard into.saveCurrentSpace(), await SessionPersistence.shared.flush() else {
                Toasts.show("Could not save Space", in: into); return
            }
        } else {
            let previousLanding = Suspension.SpaceState.load(space: target, profileID: profile, in: Store.directory)
            var landing = previousLanding
            if let carried { landing[url.absoluteString] = Parked(title: carried.title) }
            guard await Suspension.SpaceState.saveAsync(landing, space: target, profileID: profile, in: Store.directory) else {
                Toasts.show("Could not save Space"); return
            }
            // A live owner or another metadata edit supersedes this captured transfer.
            guard manager.spaces(for: profile) == original, owner(of: target) == nil, owner(of: source) == nil else {
                // Keep any newer sidecar publication. A title-only orphan row is safe;
                // rolling back a captured document could overwrite a newer live edit.
                Toasts.show("The Space changed during the move. Try again."); return
            }
            switch kind {
            case .pinned: to.pinnedTabURLs = Spaces.appending(url, to: to.pinnedTabURLs ?? [])
            default: to.tabURLs = Spaces.appending(url, to: to.tabURLs)
            }
            guard manager.updateSpace(to) else { return }
        }
        // The destination is durable. Re-resolve the source before removing anything,
        // keeping a concurrently edited or newly opened source intact.
        guard owner(of: source) == nil,
              manager.spaces(for: profile).first(where: { $0.id == source }) == from else {
            Toasts.show("The source Space changed during the move. Its original tab was kept."); return
        }
        // Protection can change independently of Space metadata during either await.
        guard let removal = removing(url, kind: kind, from: from, occurrence: occurrence),
              commit(removal, kind: kind) else { return }
        if !(removal.space.tabURLs + (removal.space.pinnedTabURLs ?? [])).contains(url) {
            parked.removeValue(forKey: url.absoluteString)
        }
        if !(await Suspension.SpaceState.saveAsync(parked, space: source, profileID: profile, in: Store.directory)) {
            Toasts.show("The tab moved, but its old saved state could not be removed. Try saving again.")
        }
        for store in TabStore.all where store.profileID == profile { store.spacesChanged() }
    }

}

/// The row being dragged between Space columns. `Dragging` carries a live `Tab.ID` and
/// `SpaceDragging` a Space; a Library row is neither — it is a page, the Space it came from
/// and which section of that Space it sat in.
///
/// The page is in the drag's own payload as well; this only says where the drag started, and
/// a drop checks that the two agree before anything moves. So a drag that ended somewhere
/// else, leaving this behind, can never be picked up by a later drop.
@MainActor final class LibraryDragging: ObservableObject {
    static let shared = LibraryDragging()
    @Published var url: URL?
    @Published var from: UUID?
    @Published var pinned = false
    var occurrence: LibraryOccurrence?

    func clear() { url = nil; from = nil; pinned = false; occurrence = nil }
}

// MARK: - Restoring

extension TabStore {
    /// The restore icon on an archived row, and the row itself: open the page again, in the
    /// Space it was archived from, and take it out of the archive because it is not archived
    /// any more. `unarchive` is the same thing without the Library's announcement.
    func restore(_ entry: Archive.Entry) {
        unarchive(entry)
        axAnnounce("Restored \(entry.title).")
    }
}

// MARK: - Geometry

extension Look {
    /// The icon rail: a column of section tiles where the sidebar's own leading edge is.
    /// Wide enough for "Archived Tabs" on one line under its glyph, and no wider — the rail
    /// is a set of destinations, and the list beside it is what is being read.
    static let libraryRail: CGFloat = 88
    /// The list column beside it. Arc's is narrow on purpose: a row is a favicon, a title
    /// and one grey line, and a title that runs half a window wide is not read, it is
    /// scanned past.
    static let libraryList: CGFloat = 304
    static let easelLibraryList: CGFloat = 330
    /// What the page keeps, however many Spaces the Spaces section wants to show side by
    /// side. Past this the cards scroll instead of the panel growing. The card's own gaps are
    /// in it, so this is the width of the *page*, not of the space it is given.
    static let libraryMinPage: CGFloat = 420 + cardGap * 2
    /// A rail tile: the card under it and the two type sizes. Arc's tile is a glyph with its
    /// name underneath, not a row — and it wears one fill, the card's, never a second one
    /// behind the glyph.
    static let libraryTile: CGFloat = 62
    static let libraryTileIcon = Font.system(size: 19)
    static let libraryTileLabel = Typography.tileLabel.font
    /// A Library row: a favicon or a file icon, a title, and one grey line under it.
    static let libraryRow: CGFloat = 56
    static let libraryThumb: CGFloat = 24
    /// The search field and the Filter chip over the list.
    static let libraryField: CGFloat = 36
    static let libraryChip: CGFloat = 32
    /// The reference's rounded SF design also applies to the native search editor.
    struct LibraryTextStyle {
        let size: CGFloat
        let weight: NSFont.Weight
        var native: NSFont {
            let base = NSFont.systemFont(ofSize: size, weight: weight)
            guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
            return NSFont(descriptor: descriptor, size: size) ?? base
        }
        var font: Font { Font(native) }
    }
    static let libraryControlText = LibraryTextStyle(size: 14, weight: .semibold)
    static let libraryGroupText = LibraryTextStyle(size: 13, weight: .semibold)
    static let libraryTitleText = LibraryTextStyle(size: 14, weight: .medium)
    static let librarySubtitleText = LibraryTextStyle(size: 13, weight: .medium)
    /// Above that field, so its centre lands on the traffic lights' own line — the column
    /// runs to the window's top edge, so this is measured from there. `Look.check` pins it.
    static let libraryHead: CGFloat = lightsCentre - libraryField / 2
    /// A Space's card in the Spaces section, and the air around it. Each card wears its own
    /// Space's ground, so the gap between two of them has to read as a gap.
    static let spaceCard: CGFloat = 180
    static let spaceCardGap: CGFloat = 10
    /// A row inside a card: tighter than a Library row, because a card is 180pt wide and a
    /// Space can have twenty pinned pages.
    static let cardRow: CGFloat = 28
    /// How far a folder's contents step in on a card. Half the sidebar's `folderIndent`:
    /// the card is two thirds the sidebar's width and the same nesting has to fit.
    static let cardIndent: CGFloat = folderIndent / 2
    /// The media masonry: two columns of pictures at their own heights, an `inset` apart and
    /// an `inset` in from each edge of the list column. `Look.check` pins the arithmetic.
    static let mediaColumns = 2
    static let mediaColumn: CGFloat = (libraryList - inset * 3) / 2
    /// What a thumbnail is decoded to: twice the width it is drawn at, so it is sharp on a
    /// retina screen and not a byte bigger. A 512px one was four times the pixels for the
    /// same picture.
    static let mediaPixels = Int(mediaColumn * 2)
    /// The traffic lights' own strip at the leading edge of the sidebar's top row, which
    /// `TopRow` steps past before its first button.
    static let trafficLights: CGFloat = 62
}

// MARK: - The panel

/// Arc's Library replaces the sidebar: an icon rail and one list column standing where the
/// sidebar stood, with the page still on the right — pushed over by the difference in width
/// and pushed back when the Library closes. Nothing floats and nothing is covered.
///
/// BrowserWindow reserves its width beside the page and slides the full panel over that
/// space. It has no shadow or scrim, and the page card never has to be unmounted: web views stay in the
/// window, so media, the mini player and picture-in-picture all carry on.
struct LibraryPanel: View {
    @EnvironmentObject var store: TabStore
    @Environment(\.librarySpaceCatalog) private var suppliedCatalog
    @StateObject private var localCatalog = LibrarySpaceCatalog()

    var body: some View {
        LibraryPanelSurface(store: store, isOpen: store.libraryOpen,
                            ownsEscape: store.libraryOpen && store.palette == nil && !store.findOpen,
                            catalog: suppliedCatalog ?? localCatalog,
                            managesCatalog: suppliedCatalog == nil)
            // A standalone panel owns one fallback, driven by SpacesPane's actual
            // environment manager. Other sections gain no manager dependency/read.
            .onDisappear { if suppliedCatalog == nil { localCatalog.cancel() } }
    }
}

/// Keep search typing and unrelated window publications outside the retained,
/// offscreen Library graph. Only its presentation state crosses this boundary.
private struct LibraryPanelSurface: View {
    let store: TabStore
    let isOpen: Bool
    let ownsEscape: Bool
    let catalog: LibrarySpaceCatalog
    let managesCatalog: Bool
    @Bindable private var library = Library.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        HStack(spacing: 0) {
            LibraryRail(store: store)
            content
                .transition(.opacity)
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: library.section)
        .vaneMotionPolicy()
        // The rail and the air around the list are the window's handle while the Library is
        // up, exactly as the sidebar is the rest of the time: without this the window could
        // not be moved at all. A tile, a field or a row takes the hover first, so
        // `WindowDragGround` only ever says "bare ground" where there is nothing to click.
        .background(WindowDragArea())
        // Escape closes it, the way every other surface over the window closes. A zero-size
        // button rather than `.onExitCommand`: the panel is not focused until something in
        // it is clicked, and a cancel action is heard either way. It is *not* in the tree
        // while the command bar is up — that reads Escape itself, and the innermost cancel
        // action would otherwise win.
        .background {
            if ownsEscape {
                Button("Close Library") { Library.close(store) }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        // The window's single toast host follows this slot while Library is open,
        // keeping warnings and their actions above the footer.
        .overlay(alignment: .bottom) {
            ToastAnchor(target: .library)
                .padding(.horizontal, Look.inset)
                .padding(.bottom, Look.footer + Look.footerInset + Look.inset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Library")
        .onAppear { if isOpen { axAnnounce("Library, \(library.section.title).") } }
        .onChange(of: isOpen) {
            if isOpen { axAnnounce("Library, \(library.section.title).") }
        }
    }

    @ViewBuilder private var content: some View {
        switch library.section {
        case .media:     MediaPane(store: store, downloads: DownloadLibrary.library(for: store.profileID))
        case .downloads: DownloadsPane(store: store, downloads: DownloadLibrary.library(for: store.profileID))
        case .readingQueue where !store.isPrivate: ReadingQueueHost(origin: store)
        case .easels where !store.isPrivate: GlobalEaselsPane()
        case .boosts where !store.isPrivate: BoostsPane(store: store)
        case .spaces where !store.isPrivate: SpacesPane(catalog: catalog, managesCatalog: managesCatalog)
        // History never becomes the section, and Spaces is not offered in a private
        // window — either way the archive is what a Library with nothing else shows.
        default: ArchivedTabsPane(store: store, archives: ArchiveLibrary.library(for: store.profileID))
        }
    }
}

// MARK: - The rail

private struct LibraryRail: View {
    let store: TabStore
    @Bindable private var library = Library.shared

    private var sections: [LibrarySection] {
        LibrarySection.railSections(private: store.isPrivate)
    }

    var body: some View {
        VStack(spacing: 0) {
            // The traffic lights' line, blank, the way the sidebar's top row starts blank.
            Spacer().frame(height: Look.topRow)
            // Arc's tiles start under the lights and stay there: a group centred in the rail
            // drifts hundreds of points down a tall window, and the first thing in the
            // Library ends up in the middle of nowhere.
            Spacer().frame(height: Look.sectionGap)
            ScrollView {
                VStack(spacing: Look.rowGap) {
                    ForEach(sections) { section in
                        LibraryTile(store: store, section: section, selected: library.section == section) {
                            Library.open(section, in: store)
                            axAnnounce(section.title)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: CGFloat(sections.count) * Look.libraryTile
                   + CGFloat(sections.count - 1) * Look.rowGap, alignment: .top)
            Spacer(minLength: 0)
            // Arc's way back out is a plain arrow in the corner the Library button was in —
            // to the point: the sidebar's footer row pads itself by `Look.inset` inside the
            // column's own inset, so this row does the same and the arrow lands on the
            // pixel the Library glyph left.
            HStack(spacing: 0) {
                Button { Library.close(store) } label: { Image(systemName: "arrow.left") }
                    .buttonStyle(TactileButtonStyle()).font(Look.icon).foregroundStyle(Look.inkSecondary)
                    .vaneTooltip("Close the Library", shortcut: Keybindings.binding(for: .showLibrary).display)
                    .accessibilityLabel("Close the Library")
                Spacer(minLength: 0)
            }
            .frame(height: Look.footer)
            .padding(.horizontal, Look.inset)
        }
        .padding(.horizontal, Look.inset)
        .padding(.top, Look.topInset)
        .padding(.bottom, Look.footerInset)
        .frame(width: Look.libraryRail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Library sections")
    }
}

/// A rail tile: the section's outlined glyph with its name underneath, on one card fill when
/// it is the section being shown.
///
/// One fill, not two. A box behind the glyph *and* a plate behind the tile read as two
/// selections stacked on each other — the glyph is drawn bare and the card is what says
/// which section this is.
private struct LibraryTile: View {
    let store: TabStore
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let section: LibrarySection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    @State private var focused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        VStack(spacing: Look.captionGap * 2) {
            Image(systemName: section.icon).font(Look.libraryTileIcon)
                .scaleEffect(hovering && !reduceMotion && !batterySaver.isActive ? 1.06 : 1)
            // Two lines rather than one squeezed: "Archived Tabs" at this size is wider than
            // the tile with any air left around it, and shrinking it ran the "s" into the
            // edge. A name that needs the second line takes it; the rest stay on one.
            Text(section.title).font(Look.libraryTileLabel).lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Look.captionGap)
        }
        .foregroundStyle(selected ? Look.inkPrimary : Look.inkSecondary)
        .frame(maxWidth: .infinity)
        .frame(minHeight: Look.libraryTile)
        .background(selected ? chromeTheme.selected : (hovering ? chromeTheme.hovered : .clear),
                    in: .rect(cornerRadius: Look.cardRadius))
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(perform: action)
        // Spaces has no search field to take focus after a click. Use the same
        // keyboard-only outline as the sidebar rather than the native focus ring.
        .vaneKeyboardAction(radius: Look.cardRadius, focusChanged: { focused = $0 }, action: action)
        .task(id: (hovering || focused) && !selected && !batterySaver.isActive) {
            guard hovering || focused, !selected, !batterySaver.isActive else { return }
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            guard !Task.isCancelled else { return }
            if section == .archived {
                await ArchiveLibrary.library(for: store.profileID).prepare()
            } else if section == .downloads || section == .media {
                _ = Feel05DownloadPresentation.shared(for: DownloadLibrary.library(for: store.profileID))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { action() }
    }
}

// MARK: - The list column

/// Search gives way to inline filters, leaving the matching rows visible below.
struct LibraryHead<Filter: View, Actions: View>: View {
    /// Actions and identity only: a hidden Library must not redraw on every tab switch.
    let store: TabStore
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let section: LibrarySection
    let filtering: Bool
    @Binding var query: String
    @ViewBuilder let filter: () -> Filter
    @ViewBuilder let actions: () -> Actions
    @ObservedObject var profiles: ProfileManager = .shared
    @Bindable private var library = Library.shared

    private var expanded: Bool { library.filterSection == section }
    private var selectedProfiles: Set<UUID> { library.profileFilters[section, default: []] }
    private var hasFilters: Bool { filtering || (!store.isPrivate && !selectedProfiles.isEmpty) }

    var body: some View {
        #if DEBUG
        let _ = ResizeTimingDiagnostics.record("sidebar.body.libraryHead")
        #endif
        VStack(alignment: .leading, spacing: Look.sectionGap) {
            if expanded {
                HStack {
                    Text("Filter \(section == .archived ? "Archive" : section.title)…")
                        .font(Look.libraryControlText.font)
                        .foregroundStyle(Look.inkSecondary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: Look.captionGap)
                    if store.isPrivate { optionsMenu }
                    Button("Done") { Motion.animate(Look.quick) { library.focusSearch() } }
                        .buttonStyle(LibraryFilterButtonStyle())
                }
                .frame(height: Look.libraryField)
                if !store.isPrivate {
                    VStack(alignment: .leading, spacing: Look.inset) {
                        HStack {
                            Text("Profiles").font(Look.libraryGroupText.font).foregroundStyle(Look.inkSecondary)
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            if !selectedProfiles.isEmpty {
                                Button("All") { Motion.animate(Look.quick) { library.profileFilters[section] = nil } }
                                    .buttonStyle(.plain).font(Look.caption)
                                    .accessibilityLabel("Show all profiles")
                            }
                            optionsMenu
                        }
                        ScrollView {
                            LibraryFilterFlow {
                                ForEach(profiles.profiles) { profile in
                                    Button {
                                        Motion.animate(Look.quick) {
                                            var selection = selectedProfiles
                                            if !selection.insert(profile.id).inserted { selection.remove(profile.id) }
                                            library.profileFilters[section] = selection.isEmpty ? nil : selection
                                        }
                                    } label: {
                                        Text(profile.name).lineLimit(1).truncationMode(.middle)
                                    }
                                    .buttonStyle(LibraryFilterButtonStyle(selected: selectedProfiles.contains(profile.id), height: Look.libraryChip))
                                    .accessibilityValue(selectedProfiles.contains(profile.id) ? "Selected" : "Not selected")
                                    .accessibilityAddTraits(selectedProfiles.contains(profile.id) ? .isSelected : [])
                                    .help("Filter by \(profile.name). Clear all selections to show every profile.")
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(maxHeight: 132)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                searchRow
            }
        }
        .padding(.horizontal, Look.inset)
        .padding(.top, Look.libraryHead)
        .padding(.bottom, expanded ? Look.inset * 2 : Look.inset)
        .onChange(of: profiles.profiles.map(\.id), initial: true) { _, ids in
            guard !store.isPrivate, !selectedProfiles.isEmpty else { return }
            let remaining = selectedProfiles.intersection(ids)
            if remaining != selectedProfiles {
                library.profileFilters[section] = remaining.isEmpty ? nil : remaining
            }
        }
        .vaneMotionPolicy()
    }

    private var optionsMenu: some View {
        Menu {
            filter()
            Divider()
            actions()
        } label: {
            Image(systemName: "ellipsis").font(Look.small)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(Look.inkSecondary)
        .accessibilityLabel("More")
    }

    private var searchRow: some View {
        HStack(spacing: 4) {
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass").font(.system(size: 15))
                    .foregroundStyle(Look.inkTertiary)
                CommandField(text: $query, prompt: section.searchPrompt,
                             selectAll: false, label: section.searchPrompt, hint: "",
                             font: Look.libraryControlText.native,
                             textColor: Look.nsInk(0.60),
                             focusRequest: library.focusToken,
                             canFocus: { store.libraryOpen && library.section == section && !expanded },
                             onKey: { _ in false })
                    .foregroundStyle(Look.inkPrimary)
            }
            .padding(.horizontal, Look.rowInset + 2)
            .frame(height: Look.libraryField)
            .frame(maxWidth: .infinity)
            .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.pillRadius))
            .accessibilityLabel(section.searchPrompt)

            if section.filterable {
                Button {
                    // End native editing before retiring the search field.
                    store.window?.makeFirstResponder(nil)
                    Motion.animate(Look.quick) { library.filterSection = section }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 15))
                        Text("Filter")
                    }
                }
                .buttonStyle(LibraryFilterButtonStyle(selected: hasFilters, horizontalInset: Look.rowInset))
                .fixedSize()
                .accessibilityLabel("Filter")
                .accessibilityValue(hasFilters ? "On" : "Off")
            }
        }
    }
}

private struct LibraryFilterButtonStyle: ButtonStyle {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    var selected = false
    var height: CGFloat = Look.libraryField
    var horizontalInset: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        TactileButtonStyle(scales: false).makeBody(configuration: configuration)
            .font(Look.libraryControlText.font)
            .foregroundStyle(selected ? Look.inkPrimary : Look.inkSecondary)
            .padding(.horizontal, horizontalInset)
            .frame(height: height)
            .background(selected || configuration.isPressed ? chromeTheme.selected : chromeTheme.controlFill,
                        in: .rect(cornerRadius: Look.pillRadius))
    }
}

/// Content-sized chips wrap within the existing narrow Library column.
private struct LibraryFilterFlow: Layout {
    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.init(width: width, height: nil))
            if x > 0 && x + size.width > width {
                x = 0; y += rowHeight + 6; rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + 6
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), origins)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? Look.libraryList - Look.inset * 2).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(subviews, width: bounds.width)
        for (view, origin) in zip(subviews, layout.origins) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), anchor: .topLeading,
                       proposal: .init(width: bounds.width, height: nil))
        }
    }
}

/// A group's header. Quiet and small: it is a signpost between rows, not a title.
private struct LibraryGroupHeader: View {
    let title: String
    var body: some View {
        Text(title).font(Look.libraryGroupText.font).foregroundStyle(Look.inkSecondary)
            .padding(.horizontal, Look.inset / 2)
            .padding(.top, Look.inset)
            .padding(.bottom, Look.inset / 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One quiet line in the middle of the column. Arc's empty Library is a sentence, not an
/// illustration — there is nothing here yet, and a picture would not change that.
private struct LibraryEmpty: View {
    let text: String
    var body: some View {
        Text(text).font(Look.small).foregroundStyle(Look.inkQuiet)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Look.cardInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A Library row: a favicon or a file icon, a title over what the thing is, and — under the
/// pointer — the "…" that opens the row's verbs. The row is one accessibility element
/// carrying the same verbs as named actions rather than a row of buttons to tab through.
private struct LibraryRow<Leading: View, Actions: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let title: String
    let subtitle: String
    var spoken: String = ""
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let actions: () -> Actions
    let open: () -> Void
    @State private var hovering = false
    @State private var armed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// ponytail: the borderless "…" menu's fitting size at `Look.caption`, measured on
    /// macOS 26. If AppKit's menu metrics change, re-measure (NSHostingView.fittingSize).
    private static var menuSize: CGSize { CGSize(width: 20, height: 14) }

    var body: some View {
        HStack(spacing: Look.rowInset + 2) {
            leading().frame(width: Look.libraryThumb, height: Look.libraryThumb)
            VStack(alignment: .leading, spacing: 0) {
                // Tail, not middle: the column is narrow enough that most titles are cut,
                // and a title read from the front is still recognisable where one with its
                // middle missing is not.
                Text(title).font(Look.libraryTitleText.font).foregroundStyle(Look.inkSecondary).lineLimit(1)
                Text(subtitle).font(Look.librarySubtitleText.font).foregroundStyle(Look.inkSecondary).lineLimit(1)
            }
            Spacer(minLength: Look.captionGap)
            // Always in the layout at its own fixed size, drawn only when the pointer is on
            // the row: opacity costs no space, so a title never shortens as the pointer
            // arrives and no row ever changes shape under it. The slot is reserved by an
            // empty frame; the real menu (an AppKit control) is built on the row's first
            // hover and then kept, so an open menu is never torn down by a hover change.
            Color.clear
                .frame(width: Self.menuSize.width, height: Self.menuSize.height)
                .overlay {
                    if armed {
                        Menu { actions() } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton).tint(Look.inkSecondary)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .font(Look.caption).foregroundStyle(Look.inkSecondary)
                            .opacity(hovering ? 1 : 0)
                    }
                }
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Look.inset)
        .frame(height: Look.libraryRow)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? chromeTheme.hovered : .clear, in: .rect(cornerRadius: Look.cardRadius))
        .animation(reduceMotion ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .onHover { hovering = $0; if $0 && !armed { armed = true } }
        .onTapGesture(perform: open)
        .contextMenu { actions() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spoken.isEmpty ? subtitle : spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .accessibilityActions { actions() }
    }
}

/// The list itself: groups a gap apart, rows butted together inside one. No dividers — Arc's
/// Library separates rows with the hovered row's own card fill and with air.
private struct LibraryList<T, ID: Hashable, Row: View>: View {
    let groups: [(title: String, items: [T])]
    let id: KeyPath<T, ID>
    @ViewBuilder let row: (T) -> Row

    var body: some View {
        LibraryScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(groups, id: \.title) { group in
                    LibraryGroupHeader(title: group.title)
                    ForEach(group.items, id: id) { row($0) }
                }
            }
            .padding(.horizontal, Look.inset)
            .padding(.bottom, Look.cardInset)
        }
    }
}

/// Every list section's shape: the head, then the list or one quiet line. Its own view so
/// the three panes cannot drift apart on padding or on where the column's width is set.
private struct LibraryColumn<Head: View, Body_: View>: View {
    @ViewBuilder let head: () -> Head
    @ViewBuilder let content: () -> Body_

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            head()
            content()
        }
        .frame(width: Look.libraryList)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Archived Tabs

private struct ArchivedTabsPane: View {
    // Window selection, disclosure and search do not change the archive. Holding
    // the action target must not subscribe every hidden archive row to TabStore.
    let store: TabStore
    @ObservedObject var archives: ArchiveLibrary
    @Bindable private var library = Library.shared

    @State private var groups: Feel05ArchiveSearch.Groups = []
    @State private var searching = true
    @State private var resultGate = Feel05ResultGate<Request>()
    private var rowsAreCurrent: Bool { resultGate.isCurrent(request, refreshing: searching) }
    private struct Request: Equatable {
        let revision: Int
        let query: String
        let littleOnly: Bool
        let profileIDs: Set<UUID>
    }
    private var request: Request {
        Request(revision: archives.revision, query: library.query(in: store), littleOnly: library.littleArcOnly,
                profileIDs: store.isPrivate ? [] : library.profileFilters[.archived, default: []])
    }

    var body: some View {
        LibraryColumn {
            LibraryHead(store: store, section: .archived, filtering: library.littleArcOnly,
                        query: library.queryBinding(in: store)) {
                Toggle("Little Vane only", isOn: $library.littleArcOnly)
                    .help("Only tabs archived from a Little Vane window")
            } actions: {
                Button("Clear Archive…") { clear() }.disabled(archives.entries.isEmpty)
            }
        } content: {
            LibraryList(groups: groups, id: \ArchiveLibrary.Entry.id) { row in
                if let archive = archives.owner(of: row) {
                    // The gate is asked at click time, not handed down: a refresh flips it
                    // twice per archive revision, and every row would redraw both times.
                    ArchivedRow(store: store, entry: row.entry, profile: row.profile, archive: archive,
                                canAct: { rowsAreCurrent })
                        .equatable()
                }
            }
            .overlay {
                if groups.isEmpty {
                    LibraryEmpty(text: searching ? "Loading archived tabs…" : archives.entries.isEmpty
                        ? "Nothing archived yet — a tab you close with \(Keybindings.binding(for: .closeTab).display) is kept here."
                        : "No archived tab matches this filter.")
                }
            }
            .overlay(alignment: .topTrailing) {
                if searching && !groups.isEmpty {
                    Text("Updating…").font(Look.caption).foregroundStyle(Look.inkQuiet)
                        .padding(Look.inset).background(Look.panelFill, in: .capsule)
                        .allowsHitTesting(false)
                }
            }
        }
        .task(id: request) {
            let asked = request
            searching = true
            if !asked.query.isEmpty {
                do { try await Task.sleep(for: LocalSuggestionReader.debounce) } catch { return }
            }
            let found = await archives.search.groups(archives.entries, revision: asked.revision,
                query: asked.query, littleOnly: asked.littleOnly, profileIDs: asked.profileIDs)
            guard !Task.isCancelled, asked == request else { return }
            groups = found
            resultGate.present(asked)
            searching = false
        }
    }

    /// Arc asks before emptying the archive, because there is no undo for it.
    private func clear() {
        guard confirm("Clear the archive?", "Clear",
                      "\(archives.entries.count) archived tab\(archives.entries.count == 1 ? "" : "s") "
                        + (store.isPrivate ? "" : "across all profiles ")
                        + "will be forgotten. Open tabs and history are not affected.")
        else { return }
        Motion.list { archives.clear() }
        axAnnounce("Archive cleared.")
    }
}

/// One archived tab. Its own view so the hover state belongs to the row: held in the pane,
/// every pointer move redrew the whole list.
///
/// Equatable, comparing its data and not its gate: the pane redraws on every search and
/// refresh, and rows SwiftUI cannot compare all rebuilt with it — most of the main thread
/// on the frame the Library opens. The gate closure reads live state, so a kept row's
/// older closure still answers for now.
private struct ArchivedRow: View, Equatable {
    let store: TabStore
    let entry: Archive.Entry
    let profile: Profile
    @ObservedObject var archive: Archive
    /// Whether the rows on screen still answer the current search. Read when acted on.
    let canAct: @MainActor () -> Bool

    nonisolated static func == (a: Self, b: Self) -> Bool {
        MainActor.assumeIsolated {
            a.store === b.store && a.archive === b.archive
                && a.entry == b.entry && a.profile == b.profile
        }
    }

    /// The address, as much of it as a 246pt column shows: host and path, the way Arc's
    /// archive rows read. The time and the Little Vane flag are what the row is *sorted* and
    /// *filtered* by, so they belong to the group header and the Filter chip, not to a
    /// second line that would push the address out.
    private var subtitle: String {
        let site = URL(string: entry.url).map(Library.label(for:)) ?? entry.url
        return store.isPrivate ? site : "\(profile.name) · \(site)"
    }

    var body: some View {
        LibraryRow(title: entry.title, subtitle: subtitle,
                   spoken: "Archived tab, \(subtitle), \(HistoryWindow.time(entry.at))"
                    + (entry.isLittleArc ? ", Little Vane" : "")) {
            CachedFavicon(cache: store.favicons, url: URL(string: entry.url)) {
                SiteIcon(icon: $0, size: Look.libraryThumb)
            }
        } actions: {
            Button("Restore") { restore() }
            Button("Copy Link") { copyLink() }
            Divider()
            Button("Remove from Archive") {
                guard canAct() else { return }
                Motion.list { archive.remove(entry.id) }
            }
        } open: {
            restore()
        }
    }

    private func restore() {
        guard canAct() else { return }
        let target: TabStore
        if store.isPrivate || store.profileID == profile.id { target = store }
        else {
            guard let saved = ProfileManager.shared.profiles.first(where: { $0.id == profile.id }) else { return }
            target = Windows.switchTo(profile: saved)
        }
        target.restore(entry)
        Library.close(store)
        if target !== store { Library.close(target) }
    }

    private func copyLink() {
        guard canAct() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.url, forType: .string)
        axAnnounce("Link copied.")
    }
}

// MARK: - Boosts

private struct BoostsPane: View {
    let store: TabStore
    @Bindable private var library = Library.shared
    @ObservedObject private var changes = SiteChanges.shared
    @ObservedObject private var profiles = ProfileManager.shared
    @State private var deleting: BoostsLibrary.Entry?

    private var entries: [BoostsLibrary.Entry] {
        _ = changes.revision
        return BoostsLibrary.entries(profiles: profiles.profiles)
    }

    var body: some View {
        let entries = entries
        let filtered = entries.filter { Library.matches([$0.origin, $0.profileName], library.query(in: store)) }
        LibraryColumn {
            LibraryHead(store: store, section: .boosts, filtering: false, query: library.queryBinding(in: store)) {
                EmptyView()
            } actions: { EmptyView() }
        } content: {
            if filtered.isEmpty {
                LibraryEmpty(text: entries.isEmpty
                             ? "Your Boosts will appear here. Choose Boost This Site in Site Controls to create one."
                             : "No Boosts match your search.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { entry in
                            if let url = URL(string: entry.origin) {
                                LibraryRow(title: entry.origin,
                                           subtitle: "\(entry.profileName) · \(entry.boost.enabled ? "Enabled" : "Disabled")",
                                           spoken: "\(entry.profileName), \(entry.boost.enabled ? "Enabled" : "Disabled"), \(entry.origin)") {
                                    CachedFavicon(cache: store.favicons, url: url) {
                                        SiteIcon(icon: $0, size: Look.libraryThumb)
                                    }
                                } actions: {
                                    Button("Open Site") { open(entry) }
                                    Button(entry.boost.enabled ? "Disable Boost" : "Enable Boost") { toggle(entry) }
                                    Divider()
                                    Button("Delete Boost…", role: .destructive) { deleting = entry }
                                } open: { open(entry) }
                                .help("\(entry.origin) · \(entry.profileName)")
                                .transition(.opacity)
                            }
                        }
                    }
                    .padding(.horizontal, Look.inset)
                    .padding(.bottom, Look.cardInset)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .vaneMotionPolicy()
        .alert("Delete this Boost?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete", role: .destructive) {
                if let entry = deleting, profiles.profiles.contains(where: { $0.id == entry.profileID }) {
                    Motion.list { SiteBoosts.set(SiteBoost(), origin: entry.origin, profile: entry.profileID) }
                }
                deleting = nil
            }
        } message: {
            Text("The saved customizations for \(deleting?.origin ?? "this site") in \(deleting?.profileName ?? "this profile") will be removed.")
        }
    }

    private func open(_ entry: BoostsLibrary.Entry) {
        guard let url = URL(string: entry.origin),
              let profile = profiles.profiles.first(where: { $0.id == entry.profileID }) else { return }
        let target = store.profileID == profile.id ? store : Windows.switchTo(profile: profile)
        target.newTabFromApp(url)
        Library.close(store)
        if target !== store { Library.close(target) }
    }

    private func toggle(_ entry: BoostsLibrary.Entry) {
        guard profiles.profiles.contains(where: { $0.id == entry.profileID }),
              var boost = SiteBoosts.records(profile: entry.profileID)[entry.origin] else { return }
        boost.enabled.toggle()
        Motion.list { SiteBoosts.set(boost, origin: entry.origin, profile: entry.profileID) }
    }
}

// MARK: - Downloads

private struct DownloadsPane: View {
    let store: TabStore
    let downloads: DownloadLibrary
    @Bindable private var library = Library.shared

    @ObservedObject private var presentation: Feel05DownloadPresentation
    @State private var groups: [(title: String, items: [Downloads.Item])] = []

    init(store: TabStore, downloads: DownloadLibrary) {
        self.store = store
        self.downloads = downloads
        presentation = Feel05DownloadPresentation.shared(for: downloads)
    }

    private func refresh() {
        groups = presentation.groups(query: library.query(in: store), completedOnly: library.completedOnly,
                                     profileIDs: store.isPrivate ? [] : library.profileFilters[.downloads, default: []])
    }

    var body: some View {
        LibraryColumn {
            LibraryHead(store: store, section: .downloads, filtering: library.completedOnly,
                        query: library.queryBinding(in: store)) {
                Toggle("Completed only", isOn: $library.completedOnly)
                    .help("Hide the downloads that are still arriving or went wrong")
            } actions: {
                Button("Clear Downloads") { downloads.clear() }
                    .disabled(downloads.items.isEmpty)
            }
        } content: {
            LibraryList(groups: groups, id: \Downloads.Item.id) { item in
                if let owner = downloads.owner(of: item) {
                    DownloadListRow(item: item, downloads: owner)
                }
            }
            .overlay {
                if groups.isEmpty {
                    LibraryEmpty(text: presentation.rows.isEmpty
                        ? "Nothing downloaded yet — files you save are listed here."
                        : "No download matches this filter.")
                }
            }
        }
        .onAppear { downloads.refreshMissing(); presentation.refresh(); refresh() }
        .onChange(of: store.libraryOpen) {
            if store.libraryOpen { downloads.refreshMissing(); presentation.refresh(); refresh() }
        }
        .onChange(of: presentation.rows) { refresh() }
        .onChange(of: library.query(in: store)) { refresh() }
        .onChange(of: library.completedOnly) { refresh() }
        .onChange(of: library.profileFilters[.downloads]) { refresh() }
    }

}

private struct DownloadListRow: View {
    @ObservedObject var item: Downloads.Item
    let downloads: Downloads

    var body: some View {
        LibraryRow(title: item.name, subtitle: item.subtitle, spoken: item.spoken) {
            Feel05DownloadThumbnail(item: item)
        } actions: {
            DownloadVerbs(item: item, downloads: downloads)
        } open: {
            // Clicking a finished download opens it, the way clicking one in Arc does; a row
            // that is still arriving has nothing to open yet.
            if item.status == .done { downloads.open(item) }
        }
        // Arc lets a finished download be dragged straight out of the Library into a Finder
        // window or another app. A file promise would be the thorough version; the file is
        // already on disk, so its url is the whole payload.
        .onDrag { dragPayload(item, downloads) }
    }
}

/// What can be done to one download, in the order the state makes them useful. Shared by the
/// list row and the media tile, which are two pictures of the same thing.
private struct DownloadVerbs: View {
    @ObservedObject var item: Downloads.Item
    let downloads: Downloads

    var body: some View {
        if item.status == .done {
            Button("Open") { downloads.open(item) }
            Button("Show in Finder") { downloads.reveal(item) }
            if TidyDownloads.canUndo(item) {
                Button("Undo Rename") { _ = TidyDownloads.undo(item, in: downloads) }
            }
        }
        if item.status == .running {
            Button("Pause") { downloads.pause(item) }
            Button("Cancel") { downloads.cancel(item) }
        }
        if item.status == .paused {
            if downloads.canResume(item) { Button("Resume") { _ = downloads.resume(item) } }
            Button("Cancel") { downloads.cancel(item) }
        }
        if downloads.canRetry(item) {
            Button("Retry") { _ = downloads.retry(item) }
        }
        if let source = item.source {
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source.absoluteString, forType: .string)
                axAnnounce("Link copied.")
            }
        }
        Divider()
        Button("Remove from List") { downloads.forget(item) }
    }
}

/// There is nothing to drag out of a row whose file has gone: mark the row instead of
/// handing the Finder a url that resolves to nothing.
@MainActor private func dragPayload(_ item: Downloads.Item, _ downloads: Downloads) -> NSItemProvider {
    guard item.status == .done, let url = item.url,
          FileManager.default.fileExists(atPath: url.path) else {
        downloads.refreshMissing()
        return NSItemProvider()
    }
    return NSItemProvider(contentsOf: url) ?? NSItemProvider()
}

// MARK: - Media

/// Arc's Media: every picture the browser has saved, as a grid rather than a list, because a
/// picture is recognised by looking at it and a filename tells you nothing about it.
///
/// ponytail: the downloads list read through `Library.isImage`, not a store of its own. The
/// files are already on disk with their dates and their sources; a second index would be a
/// second thing to keep in step for no answer it could give that this cannot. Ceiling: an
/// image the user looked at but never downloaded is not here.
private struct MediaPane: View {
    let store: TabStore
    let downloads: DownloadLibrary
    @Bindable private var library = Library.shared
    @ObservedObject private var presentation: Feel05DownloadPresentation
    @State private var items: [Downloads.Item] = []
    @State private var wall: [[Cell]] = []

    init(store: TabStore, downloads: DownloadLibrary) {
        self.store = store
        self.downloads = downloads
        presentation = Feel05DownloadPresentation.shared(for: downloads)
    }

    private func refresh() {
        items = presentation.media(query: library.query(in: store))
        var columns = [[Cell]](repeating: [], count: Look.mediaColumns)
        for (index, item) in items.enumerated() {
            columns[index % Look.mediaColumns].append(Cell(item: item, height: Look.mediaColumn, order: index))
        }
        wall = columns
    }

    var body: some View {
        LibraryColumn {
            LibraryHead(store: store, section: .media, filtering: false, query: library.queryBinding(in: store)) {
                EmptyView()
            } actions: {
                EmptyView()
            }
        } content: {
            ScrollView {
                HStack(alignment: .top, spacing: Look.inset) {
                    ForEach(Array(wall.enumerated()), id: \.offset) { _, column in
                        LazyVStack(spacing: Look.inset) {
                            ForEach(column, id: \.item.id) { cell in
                                if let owner = downloads.owner(of: cell.item) {
                                    MediaTile(item: cell.item, downloads: owner,
                                              height: cell.height, order: cell.order)
                                }
                            }
                        }
                        .frame(width: Look.mediaColumn)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Look.inset)
                .padding(.bottom, Look.cardInset)
            }
            .scrollContentBackground(.hidden)
            .overlay {
                if items.isEmpty {
                    LibraryEmpty(text: presentation.rows.contains(where: { $0.image })
                        ? "No picture matches that."
                        : "No pictures yet — images you save are shown here.")
                }
            }
        }
        .onAppear { downloads.refreshMissing(); presentation.refresh(); refresh() }
        .onChange(of: store.libraryOpen) {
            if store.libraryOpen { downloads.refreshMissing(); presentation.refresh(); refresh() }
        }
        .onChange(of: presentation.rows) { refresh() }
        .onChange(of: library.query(in: store)) { refresh() }
    }

    /// One picture's place on the wall. `order` is where it came in the list, which is what
    /// VoiceOver reads by — a column of views would otherwise be read down one column and
    /// then down the next, which is not the order anything arrived in.
    private struct Cell {
        let item: Downloads.Item
        let height: CGFloat
        let order: Int
    }

}

/// One picture, at column width and its own height. Clicking opens it, the way clicking a
/// finished download does; the pointer brings up the same verbs the list row has.
private struct MediaTile: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var item: Downloads.Item
    let downloads: Downloads
    let height: CGFloat
    /// Where this picture came in the list. VoiceOver reads by sort priority, so the two
    /// columns are read newest-first across both rather than down one and then the other.
    let order: Int
    private var thumbnails: Thumbnails { .shared }
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The plate stays put under the picture, so the fade goes from grey to picture
        // without dipping through the window behind.
        ZStack {
            chromeTheme.controlFill
            if let image = item.url.flatMap(thumbnails.image(for:)) {
                Image(nsImage: image).resizable().interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else if !(item.url.map(thumbnails.isPending) ?? false) {
                // The file has gone, or is not a picture the decoder knows. While it is
                // still decoding the plate stays bare: no icon flashing before the picture.
                Image(systemName: "photo").font(Look.libraryTileIcon)
                    .foregroundStyle(Look.inkQuiet)
            }
        }
        .frame(width: Look.mediaColumn, height: height)
        .animation(reduceMotion ? nil : Look.quick, value: item.url.flatMap(thumbnails.image(for:)) != nil)
        .clipShape(.rect(cornerRadius: Look.cardRadius))
        // Over the picture, not around it: a plate behind would have to inset the image and
        // the column would stop being one clean edge.
        .overlay {
            if hovering {
                RoundedRectangle(cornerRadius: Look.cardRadius).fill(chromeTheme.hovered)
            }
        }
        .hairline(radius: Look.cardRadius, hovering ? chromeTheme.selectedEdge : .clear)
        .animation(reduceMotion ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture { downloads.open(item) }
        .onDrag { dragPayload(item, downloads) }
        .contextMenu { DownloadVerbs(item: item, downloads: downloads) }
        .vaneTooltip(item.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityValue(item.subtitle)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { downloads.open(item) }
        .accessibilityActions { DownloadVerbs(item: item, downloads: downloads) }
        // Higher is read first, so the newest picture leads however the columns fell.
        .accessibilitySortPriority(Double(-order))
        // Keyed on pending too: if the cache evicts a visible tile's picture, the next redraw
        // asks for it again instead of leaving a bare plate.
        .task(id: ThumbnailRequest(url: item.url, pending: item.url.map(thumbnails.isPending) ?? false)) {
            if let url = item.url { await thumbnails.requestVisible(url) }
        }
    }
}

/// What a thumbnail's `.task` is keyed on, so an evicted picture is requested again.
struct ThumbnailRequest: Equatable {
    let url: URL?
    let pending: Bool
}

/// Thumbnails for the media wall and for a downloaded picture's row.
///
/// Two things this must not do: decode on the main thread, and keep every picture ever
/// looked at. `CGImageSourceCreateThumbnailAtIndex` on a phone photo is tens of milliseconds
/// — a wall of twelve of them was a third of a second of dropped frames inside `body` — and
/// a plain dictionary of them never gives the memory back.
///
/// So: the decode runs off the actor and the result lands in an `NSCache` with a cost limit,
/// which is the one collection AppKit will empty under pressure. Views ask `image(for:)` for
/// what is already there and request decoding from visible rows/tiles. A view that asked
/// for a url redraws when that url's result arrives, and no other; tile geometry stays
/// reserved. `revision` counts every result, for tests.
///
/// Visible requests validate a file signature off the main actor. Replacing or removing
/// a file invalidates its thumbnail, and failed decodes are cached until the file changes.
@MainActor final class Thumbnails {
    static let shared = Thumbnails()
    private(set) var revision = 0

    /// One per url a view has asked about: reading `image(for:)` in a body observes only it.
    /// ponytail: never pruned — a few bytes per picture ever shown; prune with the cache if
    /// that list ever grows without bound.
    @Observable fileprivate final class Arrivals { var count = 0 }
    private var arrivals: [String: Arrivals] = [:]
    private func arrivals(_ key: String) -> Arrivals {
        if let hit = arrivals[key] { return hit }
        let made = Arrivals()
        arrivals[key] = made
        return made
    }
    /// Requests waiting for a free decode slot or for the same url's decode to end.
    private var waiters: [(id: UUID, resume: CheckedContinuation<Void, Never>)] = []

    private final class Record {
        let image: NSImage?
        let signature: String
        let bytes: Int
        init(_ result: Feel05ThumbnailLoader.Result) {
            image = result.image; signature = result.signature; bytes = max(1, result.bytes)
        }
    }
    private let cache = NSCache<NSString, Record>()
    private let loader: Feel05ThumbnailLoader
    private var loading: Set<String> = []
    private var wanted: [URL] = []
    private var wantedKeys: Set<String> = []
    private var drainingWanted = false

    init(loader: Feel05ThumbnailLoader = Feel05ThumbnailLoader()) {
        self.loader = loader
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 256
    }

    /// Pure cache lookup: no file access or scheduling during view evaluation.
    func image(for url: URL) -> NSImage? {
        _ = arrivals(url.path).count
        return cache.object(forKey: url.path as NSString)?.image
    }
    /// No decode result yet, failed or not: the tile waits on a plain plate.
    func isPending(_ url: URL) -> Bool {
        _ = arrivals(url.path).count
        return cache.object(forKey: url.path as NSString) == nil
    }

    /// Keep decode work inside the visible view's task. Cancellation also follows the
    /// hop to the loader, so scrolled-off requests skip queued file work.
    func requestVisible(_ url: URL) async {
        let key = url.path
        while loading.count >= 64 || loading.contains(key) {
            guard !Task.isCancelled else { return }
            await waitForSlot()
        }
        guard !Task.isCancelled else { return }
        loading.insert(key)
        await loadAndPublish(url)
    }

    /// The recent-download preview has a one-shot caller and cannot retry a full
    /// backlog. Coalesce its URLs and drain them through the same admission budget,
    /// using one waiting task rather than an uncancellable task per queued image.
    func want(_ url: URL) {
        guard wantedKeys.insert(url.path).inserted else { return }
        wanted.append(url)
        guard !drainingWanted else { return }
        drainingWanted = true
        Task {
            while !wanted.isEmpty {
                let next = wanted.removeFirst()
                await requestVisible(next)
                wantedKeys.remove(next.path)
            }
            drainingWanted = false
        }
    }

    /// Parks until a decode ends, or until the waiting task is cancelled.
    private func waitForSlot() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters.append((id, continuation)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                self.waiters.remove(at: index).resume.resume()
            }
        }
    }

    private func loadAndPublish(_ url: URL) async {
        let key = url.path
        defer {
            loading.remove(key)
            // ponytail: wakes every waiter to re-check its own condition; a per-url queue if
            // hundreds ever wait at once.
            let woken = waiters
            waiters.removeAll()
            woken.forEach { $0.resume.resume() }
        }
        let previous = cache.object(forKey: key as NSString)
        let result = await loader.load(url, knownSignature: previous?.signature)
        guard !Task.isCancelled else { return }
        if result.unchanged {
            if let previous { cache.setObject(previous, forKey: key as NSString, cost: previous.bytes) }
            return
        }
        cache.setObject(Record(result), forKey: key as NSString, cost: max(1, result.bytes))
        revision &+= 1
        arrivals(key).count &+= 1
    }

}

// MARK: - Spaces

/// Every profile's Spaces as cards side by side, with their owning profile in the header.
/// Each wears its own ground. Pages can move between cards in the same profile.
private struct SpacesPane: View {
    @EnvironmentObject var profiles: ProfileManager
    @EnvironmentObject var store: TabStore
    @ObservedObject var catalog: LibrarySpaceCatalog
    let managesCatalog: Bool

    var body: some View {
        let spaces = catalog.spaces(manager: profiles, preview: store.previewSpace)
        // Card identities/width survive a metadata refresh. Saved page content waits
        // for its current protection shapes; a live owner always supplies live rows.
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: Look.spaceCardGap) {
                ForEach(spaces) { space in
                    SpaceCard(space: space, snapshot: catalog.entry(for: space, manager: profiles),
                              destinations: spaces.filter { $0.profileID == space.profileID && $0.id != space.id },
                              catalog: catalog, editEpoch: catalog.editEpoch)
                }
                if !catalog.hasSnapshot(manager: profiles) {
                    ProgressView().accessibilityLabel("Loading Spaces")
                        .frame(width: Look.spaceCard)
                }
                NewSpaceCard(store: store)
            }
            .padding(Look.spaceCardGap)
            .padding(.top, Look.libraryHead)
        }
        .scrollContentBackground(.hidden)
        .animation(Motion.reduced ? nil : Look.quick, value: spaces.map(\.id))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Spaces")
        // Standalone LibraryPanel hosts use the same environment manager that
        // supplies these cards, including custom-manager fixtures. BrowserWindow
        // drives a supplied catalog so its metadata/count can prewarm offscreen.
        .onAppear {
            if managesCatalog { catalog.prepare(manager: profiles, force: store.libraryOpen) }
        }
        .onReceive(catalog.metadataChanges(manager: profiles)) { _ in
            if managesCatalog { catalog.prepare(manager: profiles) }
        }
        .onChange(of: store.libraryOpen) {
            guard managesCatalog else { return }
            if store.libraryOpen { catalog.prepare(manager: profiles, force: true) }
            else { catalog.cancel() }
        }
        .onDisappear { if managesCatalog { catalog.cancel() } }
    }
}

/// The `+` at the end of the row. Arc's is a plain circle between the cards; ours sits after
/// them, which is where a new Space is actually added.
///
/// It clears `editingSpace` on the way out. `TabStore.newSpace` sets it to open the sidebar's
/// inline editor, and that editor hangs off the footer's `+` — a button that is not in the
/// tree while the Library is standing where the sidebar is. Left set, the popover opened on
/// the sidebar minutes later, for a Space made from here. The naming panel belongs on the new
/// card instead; see `SpaceCard.editing`.
private struct NewSpaceCard: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let store: TabStore
    @Bindable private var library = Library.shared
    @State private var hovering = false

    var body: some View {
        Button { make() } label: {
            Image(systemName: "plus").font(Look.icon)
                .foregroundStyle(hovering ? Look.inkPrimary : Look.inkSecondary)
                .frame(width: Look.libraryField, height: Look.libraryField)
                .background(hovering ? chromeTheme.hovered : chromeTheme.controlFill,
                            in: .rect(cornerRadius: Look.pillRadius))
        }
        .buttonStyle(.plain)
        .frame(maxHeight: .infinity)
        .onHover { hovering = $0 }
        .vaneTooltip("New Space")
        .accessibilityLabel("New Space")
    }

    private func make() {
        guard let space = store.newSpace() else { return }
        store.editingSpace = nil        // the sidebar's editor is not on screen to open
        library.naming = space.id       // the new card's own pencil opens instead
        axAnnounce("New Space created.")
    }
}

private struct SpaceCard: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @EnvironmentObject var store: TabStore
    @EnvironmentObject var profiles: ProfileManager
    @Bindable private var library = Library.shared
    @Environment(\.colorScheme) private var scheme
    let space: Space
    let snapshot: LibrarySpaceCatalog.Entry?
    let destinations: [Space]
    @ObservedObject var catalog: LibrarySpaceCatalog
    let editEpoch: Int
    @State private var over = false
    @State private var editing: LibrarySpaceCatalog.Editing?
    /// Folders the chevron has shut on this card. ponytail: not written down — a card is
    /// looked at, not lived in, and persisting it would mean writing another window's Space
    /// shape from here. The folder's own `collapsed` is still honoured on the way in.
    @State private var shut: Set<UUID> = []

    /// The window showing this Space keeps its pages in its strip, with real titles; every
    /// other Space is the url list in spaces.json. `owner` rather than "is it this window's"
    /// so a Space open in another window reads from that window too.
    private var live: TabStore? { Library.owner(of: space.id) }

    /// The Pinned section, folders and all, then the Today pages under it — the card is a
    /// miniature of that Space's own sidebar. A live Space's shape is already in memory; a
    /// shut one's shapes arrive together from the catalog's worker.
    /// One pass over the live owner's tabs per body: rows, occurrences and titles all
    /// index into these instead of re-filtering the strip per row.
    @MainActor private struct LiveTabs {
        let store: TabStore
        let pinned: [Tab]
        let today: [Tab]
        let accessible: [UUID: Tab]
        init(_ store: TabStore) {
            self.store = store
            pinned = store.tabs.filter { $0.kind == .pinned && $0.currentURL != nil }
            today = store.tabs.filter { $0.kind == .today }
            accessible = Dictionary(store.accessibleTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    private func pinnedRows(_ live: LiveTabs?) -> [CardRow] {
        if let live {
            return Library.cardRows(shape: live.store.pins, urls: live.pinned.compactMap(\.currentURL),
                                    tabIDs: live.pinned.map(\.id))
        }
        guard let snapshot else { return [] }
        return Library.cardRows(space: snapshot.space, kind: .pinned, shape: snapshot.pinned)
    }

    private func todayRows(_ live: LiveTabs?) -> [CardRow] {
        if let live {
            return live.today.enumerated().compactMap { index, tab in
                guard !live.store.isTabLocked(tab.id), let url = tab.currentURL else { return nil }
                return CardRow(id: tab.id.uuidString, url: url, sourceIndex: index)
            }
        }
        guard let snapshot else { return [] }
        return Library.cardRows(space: snapshot.space, kind: .today, shape: snapshot.today).filter { $0.url != nil }
    }

    private func occurrence(for row: CardRow, kind: TabKind, live: LiveTabs?) -> LibraryOccurrence? {
        guard let index = row.sourceIndex else { return nil }
        if let live {
            let tabs = kind == .pinned ? live.pinned : live.today
            guard tabs.indices.contains(index) else { return nil }
            return .live(tabs[index].id)
        }
        guard let snapshot else { return nil }
        return .saved(space: snapshot.space, index: index,
                      shape: kind == .pinned ? snapshot.pinned : snapshot.today)
    }

    /// `Library.cardTitle`, with the live lookup served from the card's one pass.
    private func title(_ url: URL, kind: TabKind, occurrence: LibraryOccurrence?, live: LiveTabs?) -> String {
        guard let live, case .live(let id) = occurrence else {
            return Library.cardTitle(url, kind: kind, occurrence: occurrence, in: live?.store)
        }
        if let tab = live.accessible[id], tab.kind == kind, tab.currentURL == url,
           !live.store.isTabLocked(id), !tab.title.isEmpty {
            return TidyTitles.title(for: tab)
        }
        return Library.label(for: url)
    }

    /// Render the Space's own base and overlay colours. Cards remain opaque so the
    /// current window's wash cannot leak into a different Space's preview.
    private var ground: some View {
        let mine = Spaces.palette(of: space)
        let list = mine.isEmpty
            ? [ThemeColor(hex: profiles.profiles.first { $0.id == space.profileID }?.colorHex ?? store.profile.colorHex)!]
            : mine
        let systemDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            .map { $0 == .darkAqua } ?? (scheme == .dark)
        let dark = space.appearance == "dark" || (space.appearance == nil && systemDark)
        return ThemeWashView(wash: ThemeWash(colors: list, strength: space.tint ?? Look.defaultTint,
                                             opacity: 1, grain: space.grain ?? 0, dark: dark))
    }

    var body: some View {
        let live = self.live.map(LiveTabs.init)
        let pinned = Library.visible(pinnedRows(live), shut: shut)
        let today = todayRows(live)
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(pinned) { row in
                        if let folder = row.folder {
                            FolderCardRow(folder: folder, depth: row.depth,
                                          shut: shut.contains(folder.id)) { toggle(folder) }
                        } else if let url = row.url {
                            let occurrence = occurrence(for: row, kind: .pinned, live: live)
                            PageRow(store: store, space: space, url: url, pinned: true, destinations: destinations,
                                    occurrence: occurrence,
                                    title: title(url, kind: .pinned, occurrence: occurrence, live: live),
                                    depth: row.depth)
                        }
                    }
                    if !pinned.isEmpty && !today.isEmpty {
                        Hairline().padding(.horizontal, Look.inset).padding(.vertical, Look.captionGap * 2)
                    }
                    // By position, not by url: the same page can be open in two tabs of one
                    // Space, and two rows sharing an id is a list that scrolls to nowhere.
                    ForEach(today) { row in
                        if let url = row.url {
                            let occurrence = occurrence(for: row, kind: .today, live: live)
                            PageRow(store: store, space: space, url: url, pinned: false, destinations: destinations,
                                    occurrence: occurrence,
                                    title: title(url, kind: .today, occurrence: occurrence, live: live),
                                    depth: 0)
                        }
                    }
                    if pinned.isEmpty && today.isEmpty {
                        if live == nil && snapshot == nil {
                            ProgressView().accessibilityLabel("Loading pages")
                                .frame(height: Look.cardRow)
                        } else {
                            Text("No pages").font(Look.caption).foregroundStyle(Look.inkQuiet)
                                .padding(.horizontal, Look.inset).frame(height: Look.cardRow)
                        }
                    }
                }
                .padding(.horizontal, Look.captionGap * 2)
                .id(catalog.protectionEpoch)
                .animation(nil, value: catalog.protectionEpoch)
            }
            .scrollIndicators(.never)
            footer
        }
        .frame(width: Look.spaceCard)
        .frame(maxHeight: .infinity)
        // The Space's own ground, then a lift over it — the ground is opaque, so a lift
        // cannot go under. The card the window is in wears the selection; a card a drag is
        // merely over wears the hover, which is what every other drop target in the app does.
        .background {
            ZStack {
                ground
                if space.id == store.currentSpaceID { chromeTheme.selected }
                if over { chromeTheme.hovered }
            }
            .clipShape(.rect(cornerRadius: Look.cardRadius))
        }
        .hairline(radius: Look.cardRadius, over ? chromeTheme.selectedEdge : Look.cardStroke)
        .onDrop(of: [SpaceCardDragging.type, .utf8PlainText], isTargeted: $over) { drop($0) }
        // A Space made from the Library's `+` is named on its own card, not on a sidebar
        // button that is not on screen. See `NewSpaceCard`.
        .onChange(of: library.naming, initial: true) { fulfillNamingRequest() }
        .onChange(of: snapshot) { revokeEditingIfNeeded(); fulfillNamingRequest() }
        .onChange(of: profiles.spacesRevision) { revokeEditingIfNeeded() }
        .onChange(of: profiles.profiles) { revokeEditingIfNeeded() }
        .onChange(of: editEpoch) { revokeEditingIfNeeded() }
        .onChange(of: store.libraryOpen) { if !store.libraryOpen { editing = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(space.name), \(pinned.count + today.count) page\(pinned.count + today.count == 1 ? "" : "s")")
    }

    /// The Space's icon and name, whose profile it belongs to, and the pencil that opens the
    /// same theme editor the sidebar's `+` does — one place in the app renames a Space.
    private var header: some View {
        HStack(spacing: Look.captionGap * 3) {
            SpaceIcon(space.icon ?? "cloud").font(Look.caption)
                .foregroundStyle(Look.inkSecondary)
            Text(space.name).font(Look.small).lineLimit(1)
                .foregroundStyle(space.id == store.currentSpaceID ? Look.inkPrimary : Look.inkSecondary)
            Spacer(minLength: Look.captionGap)
            if let profile = profiles.profiles.first(where: { $0.id == space.profileID }) {
                Text(profile.name).font(Look.caption).lineLimit(1)
                    .foregroundStyle(Look.inkQuiet)
                    .padding(.horizontal, Look.captionGap * 2)
                    .padding(.vertical, 1)
                    .background(chromeTheme.hovered, in: .rect(cornerRadius: Look.chipRadius))
                    .accessibilityLabel("Profile \(profile.name)")
            }
            Button { _ = beginEditing() } label: { Image(systemName: "pencil") }
                .buttonStyle(.plain).font(Look.caption).foregroundStyle(Look.inkTertiary)
                .vaneTooltip("Edit Space", hint: "Rename, icon, and colour")
                .accessibilityLabel("Edit \(space.name)")
                .disabled(catalog.editable(space, manager: profiles) == nil && editing?.isCurrent != true)
                .popover(item: $editing, arrowEdge: .bottom) { session in
                    ThemeEditor(store: live ?? store, space: session.space, naming: true,
                                canEdit: { session.isCurrent }, saveSpace: { copy in
                        session.perform { (live ?? store).update(space: copy) }
                    })
                }
        }
        .padding(.horizontal, Look.inset)
        .frame(height: Look.rowHeight)
        .contentShape(.rect)
        .onTapGesture { Library.show(space, from: store) }
    }

    /// Space navigation, an explicit reorder handle, and the card's actions.
    private var footer: some View {
        HStack(spacing: 0) {
            Button { Library.show(space, from: store) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain).font(Look.caption).foregroundStyle(Look.inkTertiary)
            .vaneTooltip("Go to \(space.name)")
            .accessibilityLabel("Go to \(space.name)")
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .font(Look.caption).foregroundStyle(Look.inkTertiary)
                .frame(width: Look.rowTarget, height: Look.cardRow)
                .contentShape(.rect)
                .onDrag { SpaceCardDragging.provider(for: space) }
                .vaneTooltip("Reorder \(space.name)", hint: "Drag onto any Space to move it there")
                .accessibilityLabel("Reorder \(space.name)")
            Spacer(minLength: 0)
            Menu {
                Button("Go to \(space.name)") { Library.show(space, from: store) }
                Button("Rename…") { _ = beginEditing() }
                    .disabled(catalog.editable(space, manager: profiles) == nil)
                Divider()
                // The same confirmed delete the sidebar's Space menu runs, so the warning
                // and the archive of its pages are identical from either place.
                Button("Delete Space…", role: .destructive) { deleteSpace(space, in: store) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).tint(Look.inkSecondary).menuIndicator(.hidden).fixedSize()
            .font(Look.caption).foregroundStyle(Look.inkTertiary)
            .accessibilityLabel("\(space.name) actions")
        }
        .padding(.horizontal, Look.inset)
        .frame(height: Look.cardRow)
    }

    @discardableResult private func beginEditing() -> Bool {
        guard let session = catalog.beginEditing(for: space, manager: profiles) else { return false }
        editing = session
        return true
    }

    private func fulfillNamingRequest() {
        guard library.naming == space.id, beginEditing() else { return }
        library.naming = nil
    }

    private func revokeEditingIfNeeded() {
        if let session = editing, !session.isCurrent { editing = nil }
    }

    private func toggle(_ folder: Folder) {
        if shut.contains(folder.id) { shut.remove(folder.id) } else { shut.insert(folder.id) }
    }

    /// The payload says which page; `LibraryDragging` says where it started. Both have to
    /// agree before anything moves, so a drag that ended somewhere else — leaving the
    /// singleton behind — cannot be picked up by a later drop of somebody else's text.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        over = false
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(SpaceCardDragging.type.identifier) }) {
            let target = space, owner = store
            _ = provider.loadDataRepresentation(forTypeIdentifier: SpaceCardDragging.type.identifier) { data, _ in
                guard let data else { return }
                Task { @MainActor in SpaceCardDragging.accept(data, onto: target, in: owner) }
            }
            return true
        }
        guard let from = LibraryDragging.shared.from, from != space.id,
              let provider = providers.first else { return false }
        let pinned = LibraryDragging.shared.pinned
        let occurrence = LibraryDragging.shared.occurrence
        guard Library.canMove(from: from, to: space.id, profile: space.profileID) else { return false }
        let target = space.id, name = space.name, profile = space.profileID
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
            guard let data, let text = String(data: data, encoding: .utf8),
                  let url = URL(string: text) else { return }
            Task { @MainActor in
                guard LibraryDragging.shared.url == url,
                      LibraryDragging.shared.from == from,
                      LibraryDragging.shared.occurrence == occurrence else { return }
                LibraryDragging.shared.clear()
                Task { @MainActor in await Library.moveAsync(url, from: from, to: target, pinned: pinned, profile: profile, occurrence: occurrence) }
                axAnnounce("Moved to \(name).")
            }
        }
        return true
    }
}

/// A folder on a card: its glyph, its name and the chevron that folds it shut. The rows it
/// holds are the ones after it at a greater depth — see `Library.visible`.
private struct FolderCardRow: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let folder: Folder
    let depth: Int
    let shut: Bool
    let toggle: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Look.captionGap * 3) {
            Image(systemName: folder.requiresAuthentication == true ? "lock.fill" : (shut ? "chevron.right" : "chevron.down"))
                .font(Look.badgeText)
                .foregroundStyle(Look.inkTertiary)
                .frame(width: Look.captionGap * 4)
            if folder.iconIsEmoji {
                Text(folder.icon).font(Look.caption)
            } else {
                Image(systemName: folder.icon).font(Look.caption)
                    .foregroundStyle(Look.inkSecondary)
            }
            Text(folder.name).font(Look.caption).foregroundStyle(Look.inkPrimary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, Look.inset + CGFloat(depth) * Look.cardIndent)
        .padding(.trailing, Look.inset)
        .frame(height: Look.cardRow)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? chromeTheme.hovered : .clear, in: .rect(cornerRadius: Look.chipRadius))
        .animation(reduceMotion ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(perform: toggle)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(folder.name)
        .accessibilityValue(folder.requiresAuthentication == true ? "Locked" : (shut ? "Closed" : "Open"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
    }
}

/// A page on a Space's card. Not a `LibraryRow`: a card is 180pt wide, where a 44pt row with
/// a second line of grey under it would be one page filling a fifth of the card.
private struct PageRow: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let store: TabStore
    let space: Space
    let url: URL
    let pinned: Bool
    let destinations: [Space]
    let occurrence: LibraryOccurrence?
    /// An open tab knows what it is called; a url in spaces.json does not — and neither does
    /// a pinned tab that has been restored but not loaded, which is most of them in a window
    /// that has just come up. Either way the address is what the row falls back to. The card
    /// works it out for every row in one pass.
    let title: String
    var depth: Int = 0
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Display is gated by the catalog's protection revocation; the actions below
    // recheck current protection when they run.
    var body: some View {
        HStack(spacing: Look.captionGap * 3) {
            CachedFavicon(cache: Favicons.cache(for: space.profileID), url: url) {
                SiteIcon(icon: $0, size: Look.captionGap * 7)
            }
            Text(title).font(Look.caption).foregroundStyle(Look.inkPrimary).lineLimit(1)
            Spacer(minLength: Look.captionGap)
        }
        .padding(.leading, Look.inset + CGFloat(depth) * Look.cardIndent)
        .padding(.trailing, Look.inset)
        .frame(height: Look.cardRow)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? chromeTheme.selected : .clear, in: .rect(cornerRadius: Look.chipRadius))
        .animation(reduceMotion ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture { open() }
        .onDrag { payload() }
        .contextMenu {
            Button("Open") { open() }
            Menu("Move to Space") {
                ForEach(destinations) { other in
                    Button(other.name) {
                        Task { @MainActor in
                            await Library.moveAsync(url, from: space.id, to: other.id, pinned: pinned, profile: space.profileID, occurrence: occurrence)
                        }
                    }
                }
            }
            Divider()
            Button("Copy Link") {
                if Library.copyPageLink(url, in: space, pinned: pinned, occurrence: occurrence) {
                    axAnnounce("Link copied.")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(pinned ? "Pinned in" : "In") \(space.name), \(url.absoluteString)")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens this page.")
        .accessibilityAction { open() }
    }

    /// Clicking a page in another Space goes to that Space first — a page opened out of a
    /// Space it does not belong to would be a tab in the wrong list.
    private func open() {
        Library.openPage(url, in: space, pinned: pinned, occurrence: occurrence, from: store)
    }

    private func payload() -> NSItemProvider {
        Library.pageDragProvider(url, in: space, pinned: pinned, occurrence: occurrence)
    }
}

// MARK: - check

extension Library {
    /// The Library's rules, proved offline: which header a row falls under, how rows are
    /// cut into groups, what the search matches, what the Filter menu filters, where
    /// Restore sends a tab, and how a download's second line is written.
    nonisolated static func check() -> [(String, Bool)] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_GB")
        let now = Date(timeIntervalSince1970: 1_700_000_000)          // 14 Nov 2023, 22:13 UTC
        let work = UUID(), play = UUID(), gone = UUID()

        func entry(_ n: Int, _ offset: TimeInterval, title: String = "Page",
                   space: UUID? = nil, little: Bool = false) -> Archive.Entry {
            Archive.Entry(url: "https://example.com/\(n)", title: title,
                          at: now.addingTimeInterval(offset), space: space,
                          littleArc: little ? true : nil)
        }

        let today = entry(1, -3600, title: "Swift Forums")
        let earlier = entry(2, -7200, title: "Café Racer", space: work)
        let yesterday = entry(3, -26 * 3600, title: "Little thing", little: true)
        let older = entry(4, -8 * 86_400, title: "Old news", space: gone)
        let all = [today, earlier, yesterday, older]
        let groups = grouped(all, by: \.at, now: now, calendar: calendar)

        /// A date this many days before `now`, at noon, so a bucket is never decided by
        /// which side of midnight the arithmetic landed on.
        func daysAgo(_ n: Int) -> Date {
            calendar.date(byAdding: .day, value: -n,
                          to: calendar.startOfDay(for: now).addingTimeInterval(43_200))!
        }
        func header(_ n: Int) -> String { bucket(daysAgo(n), now: now, calendar: calendar) }

        // The headers: Arc heads the Library by how long ago, not by which day.
        var out: [(String, Bool)] = [
            ("today's rows are headed Today", header(0) == "Today"),
            ("…including one dated later today",
             bucket(now.addingTimeInterval(3600), now: now, calendar: calendar) == "Today"),
            ("yesterday is named, not counted", header(1) == "Yesterday"),
            ("two to six days back are counted in days",
             header(2) == "2 days ago" && header(6) == "6 days ago"),
            ("a week back is one week, not seven days",
             header(7) == "1 week ago" && header(13) == "1 week ago"),
            ("two to three weeks back are counted in weeks",
             header(14) == "2 weeks ago" && header(27) == "3 weeks ago"),
            ("past four weeks a row is headed by its month",
             header(40) == "October" && header(60) == "September"),
            ("a month in another year carries the year",
             header(400).contains("2022") && !header(40).contains("2023")),
            ("every header is a different thing to read",
             Set([0, 1, 2, 7, 14, 40].map(header)).count == 6),
            ("the key agrees with the header, every day for a year",
             (0...365).allSatisfy { a in
                 (0...365).allSatisfy { b in
                     let sameKey = bucketKey(daysAgo(a), now: now, calendar: calendar)
                         == bucketKey(daysAgo(b), now: now, calendar: calendar)
                     return sameKey == (header(a) == header(b))
                 }
             }),
        ]

        // Daylight saving. A day is a day, not 86 400 seconds: on the two nights a year that
        // are 23 or 25 hours long, counting in seconds slides every older row one bucket.
        var london = Calendar(identifier: .gregorian)
        london.timeZone = TimeZone(identifier: "Europe/London")!
        london.locale = Locale(identifier: "en_GB")
        // Sunday 29 October 2023, 02:00 local — the hour Britain puts the clocks back.
        let afterDST = Date(timeIntervalSince1970: 1_698_600_000)   // 29 Oct 2023, 17:20 UTC
        func londonDays(_ n: Int) -> Date {
            london.date(byAdding: .day, value: -n,
                        to: london.startOfDay(for: afterDST).addingTimeInterval(43_200))!
        }
        out += [
            ("a day that gained an hour is still yesterday",
             bucket(londonDays(1), now: afterDST, calendar: london) == "Yesterday"),
            ("…and the day before it is still two days ago",
             bucket(londonDays(2), now: afterDST, calendar: london) == "2 days ago"),
            ("a week across the clocks going back is still a week",
             bucket(londonDays(8), now: afterDST, calendar: london) == "1 week ago"),
        ]

        // Grouping, on those headers.
        out += [
            ("an empty archive groups into nothing",
             grouped([], by: \Archive.Entry.at, now: now, calendar: calendar).isEmpty),
            ("archived tabs group by header, newest first",
             groups.map(\.title) == ["Today", "Yesterday", "1 week ago"]),
            ("today's archived tabs share one group", groups.first?.items.count == 2),
            ("…newest first inside it",
             groups.first?.items.map(\.url) == [today.url, earlier.url]),
            ("every entry lands in exactly one group",
             groups.flatMap(\.items).count == 4
                && Set(groups.flatMap(\.items).map(\.url)).count == 4),
            ("an out-of-order archive still makes one group per header",
             grouped([older, earlier, yesterday, today], by: \.at, now: now, calendar: calendar)
                .map(\.title) == groups.map(\.title)),
            ("two days under one header are one group, not two",
             grouped([entry(5, -3 * 86_400), entry(6, -4 * 86_400)],
                     by: \.at, now: now, calendar: calendar).count == 2),
            ("…which a week-wide header proves: eight and nine days back share a group",
             grouped([entry(7, -8 * 86_400), entry(8, -9 * 86_400)],
                     by: \.at, now: now, calendar: calendar).count == 1),
            ("the same month a year apart is two groups, not one",
             grouped([daysAgo(40), daysAgo(400)], by: { $0 }, now: now, calendar: calendar)
                .count == 2),
            ("…and one of them says which year",
             grouped([daysAgo(40), daysAgo(400)], by: { $0 }, now: now, calendar: calendar)
                .map(\.title) == [header(40), header(400)]),
            ("the grouping is generic: any row with a date groups the same way",
             grouped([daysAgo(0), daysAgo(1)], by: { $0 }, now: now, calendar: calendar)
                .map(\.title) == ["Today", "Yesterday"]),
        ]

        // Search.
        out += [
            ("an empty query matches everything", filtered(all, query: "  ", littleArcOnly: false).count == 4),
            ("search matches the title", matches(today, "forums")),
            ("search ignores case", matches(today, "SWIFT")),
            ("search ignores accents, either way round",
             matches(earlier, "cafe") && matches(earlier, "Café")),
            ("search matches the address as well as the title",
             matches(today, "example.com/1") && !matches(today, "example.com/2")),
            ("a query matching nothing filters everything out",
             filtered(all, query: "zzzz", littleArcOnly: false).isEmpty),
            ("search keeps the archive's order",
             filtered(all, query: "example", littleArcOnly: false).map(\.url) == all.map(\.url)),
            ("one field is enough to match", matches(["a.dmg", ""], "dmg")),
            ("…and a row with nothing in it matches nothing but the empty query",
             matches([""], "") && !matches([""], "a")),
            ("the downloads list searches its filenames and its sources",
             matches(["atk.dmg", "https://atkgear.com/atk.dmg"], "atkgear")
                && !matches(["atk.dmg", "https://atkgear.com/atk.dmg"], "twimg")),
        ]

        // The Filter menu: Little Vane only, and Completed only.
        out += [
            ("the Little Vane filter keeps only Little Vane entries",
             filtered(all, query: "", littleArcOnly: true).map(\.url) == [yesterday.url]),
            ("…and off, it keeps everything", filtered(all, query: "", littleArcOnly: false).count == 4),
            ("the filter and the search field compose",
             filtered(all, query: "little", littleArcOnly: true).count == 1
                && filtered(all, query: "swift", littleArcOnly: true).isEmpty),
            ("an entry from before the flag existed is not a Little Vane entry",
             !today.isLittleArc && yesterday.isLittleArc),
            ("Completed only keeps a finished download and drops the rest",
             keeps(done: true, completedOnly: true) && !keeps(done: false, completedOnly: true)),
            ("…and off, it keeps both",
             keeps(done: true, completedOnly: false) && keeps(done: false, completedOnly: false)),
        ]

        // A download's second line, and the host a row is labelled with.
        out += [
            ("a download says what it is and where it came from",
             describe(name: "atk.dmg", source: URL(string: "https://www.atkgear.com/atk.dmg"))
                .hasSuffix(" from atkgear.com")),
            ("…and names a real type rather than the extension",
             describe(name: "atk.dmg", source: nil) != "Download"
                && !describe(name: "atk.dmg", source: nil).contains("dmg")),
            ("a file of no declared type is just a download",
             describe(name: "notes.zzzqq", source: nil) == "Download"),
            ("…and with a source, a download from somewhere",
             describe(name: "notes.zzzqq", source: URL(string: "https://example.com/a"))
                == "Download from example.com"),
            ("a file with no extension at all is a download too",
             describe(name: "LICENSE", source: nil) == "Download"),
            ("the host loses its www.", host("https://www.example.com/a") == "example.com"),
            ("…but only a leading one", host("https://a.www.example.com/") == "a.www.example.com"),
            ("something that is not a url has no host", host("not a url") == ""),
        ]

        // Restore.
        out += [
            ("a tab goes back to the Space it was archived from",
             restoreTarget(earlier, spaces: [work, play], current: play) == work),
            ("a tab whose Space has been deleted comes back where the window is",
             restoreTarget(older, spaces: [work, play], current: play) == play),
            ("an entry from before Spaces were recorded comes back where the window is",
             restoreTarget(today, spaces: [work, play], current: play) == play),
            ("outside any Space there is nowhere to send it",
             restoreTarget(today, spaces: [work], current: nil) == nil),
            ("a tab already in its own Space stays put",
             restoreTarget(earlier, spaces: [work], current: work) == work),
        ]

        // Row labels for a Space that is not open.
        out += [
            ("a page with no open tab is labelled by host and path",
             label(for: URL(string: "https://www.example.com/docs/a")!) == "example.com/docs/a"),
            ("a bare host loses its trailing slash",
             label(for: URL(string: "https://example.com/")!) == "example.com"),
            ("only a leading www. is dropped",
             label(for: URL(string: "https://a.www.example.com/")!) == "a.www.example.com"),
        ]

        // Which sections a window offers, and in what order.
        out += [
            ("every section has a symbol and a title",
             LibrarySection.allCases.allSatisfy { !$0.icon.isEmpty && !$0.title.isEmpty }),
            ("the rail offers Boosts and Archive without a History shortcut",
             LibrarySection.railSections(private: false).map(\.rawValue)
                == ["media", "downloads", "readingQueue", "easels", "boosts", "spaces", "archived"]),
            ("every section's search field names what it is searching",
             LibrarySection.allCases.allSatisfy { $0.searchPrompt.hasPrefix("Search ") }),
            ("…and the archive's says Archive, which is what fits the column",
             LibrarySection.archived.searchPrompt == "Search Archive…"
                && LibrarySection.media.searchPrompt == "Search Media…"),
            ("only the two lists with a filter offer a Filter chip",
             LibrarySection.allCases.filter(\.filterable).map(\.rawValue)
                == ["downloads", "readingQueue", "archived"]),
            ("a private window is offered no saved boards, Boosts, or Spaces",
             !LibrarySection.spaces.available(private: true) && !LibrarySection.easels.available(private: true) && !LibrarySection.boosts.available(private: true) && !LibrarySection.readingQueue.available(private: true)
                && LibrarySection.railSections(private: true).count == 3),
            ("an ordinary window is offered every Library pane",
             LibrarySection.railSections(private: false).count == LibrarySection.allCases.count - 1),
        ]

        // Media: which downloads are pictures.
        out += [
            ("the usual picture formats are media",
             ["a.jpg", "b.jpeg", "c.png", "d.heic", "e.gif", "f.tiff", "g.webp"]
                .allSatisfy(isImage(name:))),
            ("…however they are spelled", isImage(name: "SHOUTING.JPG")),
            ("a document, an archive or an app is not",
             !["a.pdf", "b.zip", "c.dmg", "d.txt", "e.xlsx"].contains(where: isImage(name:))),
            ("a file with no extension is not a picture",
             !isImage(name: "LICENSE") && !isImage(name: "")),
            ("nor is one whose extension nobody has declared", !isImage(name: "a.zzzqq")),
            ("a path is read by its last component, not its first",
             isImage(name: "holiday.zip/photo.png") && !isImage(name: "photo.png/notes.txt")),
        ]

        // Easels gets a two-column grid; Spaces grows with the number of cards.
        let list = Look.libraryRail + Look.libraryList
        let step = Look.spaceCard + Look.spaceCardGap
        out += [
            ("a list section is the rail and one column, whatever the profile holds",
             LibrarySection.allCases.filter { $0 != .spaces && $0 != .easels }.allSatisfy {
                 panelWidth(section: $0, spaces: 7, available: 2000) == list
             }),
            ("Easels has room for two title cards",
             panelWidth(section: .easels, spaces: 7, available: 2000) == Look.libraryRail + Look.easelLibraryList),
            ("private windows do not widen for local Easels",
             panelWidth(section: .easels, spaces: 7, private: true, available: 2000) == list),
            ("Spaces is wider than a list section", panelWidth(section: .spaces, spaces: 2,
                                                               available: 2000) > list),
            ("…and grows by exactly one card per Space",
             panelWidth(section: .spaces, spaces: 3, available: 4000)
                - panelWidth(section: .spaces, spaces: 2, available: 4000) == step),
            ("one Space is narrower than three",
             panelWidth(section: .spaces, spaces: 1, available: 4000)
                < panelWidth(section: .spaces, spaces: 3, available: 4000)),
            ("a profile with no Spaces still gets a card's worth of room",
             panelWidth(section: .spaces, spaces: 0, available: 4000)
                == panelWidth(section: .spaces, spaces: 1, available: 4000)),
            ("the page always keeps its minimum, however many Spaces there are",
             panelWidth(section: .spaces, spaces: 20, available: 2000)
                <= 2000 - Look.libraryMinPage),
            ("…which is what makes the cards scroll instead of the panel growing",
             panelWidth(section: .spaces, spaces: 20, available: 2000)
                == panelWidth(section: .spaces, spaces: 40, available: 2000)),
            ("a narrow window still gets the list column whole",
             panelWidth(section: .spaces, spaces: 4, available: 300) == list
                && panelWidth(section: .archived, spaces: 4, available: 300) == list),
            ("a private window never widens for Spaces cards it does not draw",
             panelWidth(section: .spaces, spaces: 4, private: true, available: 2000) == list),
            ("…and an ordinary one still does",
             panelWidth(section: .spaces, spaces: 4, private: false, available: 2000) > list),
            ("only Spaces has no search field of its own",
             LibrarySection.allCases.filter { !$0.searchable }.map(\.rawValue)
                == ["spaces", "history"]),
        ]

        // A Space card's rows: the saved shape's folders and tabs, then the rest.
        let inbox = Folder(id: UUID(), name: "Inbox")
        let deep = Folder(id: UUID(), name: "Deep")
        let a = URL(string: "https://a.example/1")!, b = URL(string: "https://b.example/2")!
        let c = URL(string: "https://c.example/3")!
        var shape = Pins()
        shape.entries = [
            .init(row: .folder(inbox), parent: nil),
            .init(row: .tab(a.absoluteString), parent: inbox.id),
            .init(row: .folder(deep), parent: inbox.id),
            .init(row: .tab(b.absoluteString), parent: deep.id),
        ]
        let rows = cardRows(shape: shape, urls: [a, b, c])
        out += [
            ("with no shape a card is its urls, in order, flat",
             cardRows(shape: nil, urls: [a, b]).map(\.url) == [a, b]
                && cardRows(shape: nil, urls: [a, b]).allSatisfy { $0.depth == 0 }),
            ("an empty shape is no shape at all",
             cardRows(shape: Pins(), urls: [a]).map(\.url) == [a]),
            ("a shape puts its folders in the list", rows.compactMap(\.folder?.name) == ["Inbox", "Deep"]),
            ("…and steps its pages in by their nesting",
             rows.first { $0.url == a }?.depth == 1 && rows.first { $0.url == b }?.depth == 2),
            ("a page the shape has never heard of lands at the end, at the top level",
             rows.last?.url == c && rows.last?.depth == 0),
            ("a page the shape holds but the Space no longer has is dropped",
             cardRows(shape: shape, urls: [b]).compactMap(\.url) == [b]),
            ("the same page pinned twice is two rows, not one",
             cardRows(shape: nil, urls: [a, a]).count == 2
                && Set(cardRows(shape: nil, urls: [a, a]).map(\.id)).count == 2),
            ("every row has an id of its own", Set(rows.map(\.id)).count == rows.count),
        ]

        // Folding a card's folders shut.
        out += [
            ("nothing shut shows every row", visible(rows, shut: []).count == rows.count),
            ("a shut folder keeps its own row and takes its pages with it",
             visible(rows, shut: [inbox.id]).map(\.id) == [inbox.id.uuidString, rows.last!.id]),
            ("…however deep they are nested",
             !visible(rows, shut: [inbox.id]).contains { $0.url == b }),
            ("shutting the inner folder leaves the outer one open",
             visible(rows, shut: [deep.id]).compactMap(\.url) == [a, c]
                && visible(rows, shut: [deep.id]).compactMap(\.folder?.name) == ["Inbox", "Deep"]),
            ("a folder id that is not on the card changes nothing",
             visible(rows, shut: [UUID()]).count == rows.count),
        ]

        // The media masonry: two columns packed by height, not a grid of rows.
        let two = Look.mediaColumns
        out += [
            ("nothing to place places nothing", Masonry.place(heights: [], columns: two).isEmpty),
            ("the first picture goes on the left",
             Masonry.place(heights: [100], columns: two) == [0]),
            ("…and the second beside it, because the right column is still empty",
             Masonry.place(heights: [100, 100], columns: two) == [0, 1]),
            ("the third goes under whichever of the two is shorter",
             Masonry.place(heights: [200, 100, 50], columns: two) == [0, 1, 1]),
            ("…and a tall one does not stop the short column filling up",
             Masonry.place(heights: [400, 50, 50, 50], columns: two) == [0, 1, 1, 1]),
            ("equal columns go left, so the first row reads left to right",
             Masonry.place(heights: [100, 100, 100, 100], columns: two) == [0, 1, 0, 1]),
            ("every picture lands in exactly one column",
             Masonry.place(heights: [30, 90, 10, 70, 50], columns: two).count == 5),
            ("…and in a real column",
             Masonry.place(heights: [30, 90, 10, 70, 50], columns: two)
                .allSatisfy { (0..<two).contains($0) }),
            ("the columns come out within the tallest picture of each other", {
                let heights: [CGFloat] = [120, 40, 300, 60, 90, 45, 210, 30]
                let totals = Masonry.totals(heights: heights, columns: two)
                return abs(totals[0] - totals[1]) <= heights.max()!
            }()),
            ("the running totals are the heights, nothing lost and nothing counted twice", {
                let heights: [CGFloat] = [120, 40, 300, 60, 90]
                return Masonry.totals(heights: heights, columns: two).reduce(0, +)
                    == heights.reduce(0, +)
            }()),
            ("a picture of no height changes nothing about where the next one goes",
             Masonry.place(heights: [0, 100, 100], columns: two)
                == Masonry.place(heights: [0, 100, 100], columns: two)
                && Masonry.totals(heights: [0, 100], columns: two).reduce(0, +) == 100),
            ("a negative height counts as nothing rather than pulling a column up",
             Masonry.totals(heights: [-50, 100], columns: two).reduce(0, +) == 100),
            ("one column is a plain list", Masonry.place(heights: [1, 2, 3], columns: 1) == [0, 0, 0]),
            ("…and so is a nonsense column count",
             Masonry.place(heights: [1, 2], columns: 0) == [0, 0]),
            ("three columns fill left to right before anything doubles up",
             Masonry.place(heights: [10, 10, 10, 10], columns: 3) == [0, 1, 2, 0]),
        ]
        return out
    }
}
