import AppKit
import Security
import CryptoKit
import SwiftUI

/// Arc's Live Folders: a folder in the Pinned section that fills itself. Today one source —
/// GitHub pull requests — because that is the one Arc shipped and the one that pays for the
/// machinery around it.
///
/// ponytail: an enum with one case rather than a protocol and a registry. A second source
/// (Linear issues, a Jira filter) is another case and another `fetch`; nothing about
/// `Folder`, the sidebar or the reconcile changes for it. A protocol here would be a
/// dispatch table with one entry.
package enum LiveSource: Codable, Equatable, Sendable {
    /// GitHub pull requests. The only kind stored under `Folder`'s old `live` key.
    case github(GitHubQuery)
    /// GitHub issues: the same query, searched with `is:issue`.
    case issues(GitHubQuery)
    /// An RSS or Atom feed.
    case feed(FeedSource)

    /// The source with the check-dot switch left out: what the search itself asks.
    package var ignoringChecks: LiveSource {
        switch self {
        case .github(var q): q.checks = true; return .github(q)
        case .issues(var q): q.checks = true; return .issues(q)
        case .feed: return self
        }
    }

    /// What the folder's "Edit…" sheet opens on, and what a nameless folder is called.
    package var title: String {
        switch self {
        case .github(let q), .issues(let q): q.filter.title
        case .feed(let f): f.site
        }
    }

    /// What one row is, for announcements and menu wording.
    package var noun: String {
        switch self {
        case .github: "pull request"
        case .issues: "issue"
        case .feed: "post"
        }
    }

    /// The GitHub query behind a pull-request or issues folder.
    package var query: GitHubQuery? {
        switch self {
        case .github(let q), .issues(let q): q
        case .feed: nil
        }
    }

    /// Only pull requests have CI checks.
    package var showsChecks: Bool { if case .github(let q) = self { q.checks } else { false } }
    package var isIssues: Bool { if case .issues = self { true } else { false } }
    package var isFeed: Bool { if case .feed = self { true } else { false } }
    /// A feed folder's address, whose site's favicon the folder wears.
    package var feedURL: URL? { if case .feed(let f) = self { URL(string: f.url) } else { nil } }
}

/// Which GitHub folder "New Live Folder" makes, carried through a sign-in.
package enum LiveKind: Sendable { case pullRequests, issues }

/// What a feed folder follows: the resolved feed address (never the page it was found on)
/// and the site's name, shown under each row.
package struct FeedSource: Codable, Equatable, Sendable {
    package var url: String
    package var site: String

    package init(url: String, site: String) {
        self.url = url
        self.site = site
    }
}

/// `Folder.newLive`'s box: a kind this build does not know decodes as nil rather than
/// throwing, so a folder made by a newer build still loads, as a plain folder.
struct LenientLiveSource: Codable, Equatable, Sendable {
    var source: LiveSource?
    init(_ source: LiveSource) { self.source = source }
    init(from decoder: Decoder) throws { source = try? LiveSource(from: decoder) }
    func encode(to encoder: Encoder) throws { try source.encode(to: encoder) }
}

/// What a GitHub live folder tracks: one of Arc's four "about me" filters, optionally
/// narrowed to a single repository.
package struct GitHubQuery: Codable, Equatable, Sendable {
    /// Arc's four. Each is one GitHub search qualifier and nothing else, which is why
    /// there is no free-text query box: a folder is a saved *view*, not a search bar.
    package enum Filter: String, Codable, CaseIterable, Sendable, Identifiable {
        /// GitHub's `involves:` — authored, assigned, mentioned or commented on — and, for
        /// pull requests, asked to review (`GitHub.terms`), in one search. What Arc's "pull
        /// requests from you and your team" actually means: a folder that only held review
        /// requests sat empty for anyone whose own pull requests were the ones open.
        /// `onMyRepos` is the one `involves:` misses: a stranger's pull request on your own
        /// repository involves you in nothing until you touch it.
        case involved, reviewRequested, assigned, created, mentioned, onMyRepos

        package var id: String { rawValue }

        package var title: String {
            switch self {
            case .involved: "Involving Me"
            case .reviewRequested: "Review Requested"
            case .assigned: "Assigned to Me"
            case .created: "Created by Me"
            case .mentioned: "Mentioning Me"
            case .onMyRepos: "On My Repos"
            }
        }

        /// The qualifier GitHub's search knows it by. `@me` rather than the login, so a
        /// folder keeps working after the token is swapped for another account's.
        package var qualifier: String {
            switch self {
            case .involved: "involves:@me"
            case .reviewRequested: "review-requested:@me"
            case .assigned: "assignee:@me"
            case .created: "author:@me"
            case .mentioned: "mentions:@me"
            case .onMyRepos: "user:@me"
            }
        }
    }

    /// How far back the folder looks: "Active in the last 7 days", and so on. A folder on a
    /// busy account fills up with pull requests nobody has touched in months, and Optional is
    /// what says "any time" — the default, the answer for every folder saved before this
    /// existed, and the one that adds no qualifier to the search at all.
    package enum Age: String, Codable, CaseIterable, Sendable, Identifiable {
        case week, month, quarter

        package var id: String { rawValue }

        package var title: String {
            switch self {
            case .week: "Last 7 Days"
            case .month: "Last 30 Days"
            case .quarter: "Last 90 Days"
            }
        }

        package var days: Int {
            switch self {
            case .week: 7
            case .month: 30
            case .quarter: 90
            }
        }
    }

    package var filter: Filter = .involved
    /// "owner/name", or nil for every repository the token can see.
    package var repo: String?
    /// How recently the pull request was touched, or nil for any time.
    package var age: Age? = nil
    /// Whether rows wear a dot for their CI checks. On unless turned off in the sheet.
    package var checks = true

    package init(filter: Filter = .involved, repo: String? = nil, age: Age? = nil, checks: Bool = true) {
        self.filter = filter
        self.repo = repo
        self.age = age
        self.checks = checks
    }
}

/// Written by hand for one reason: a filter added after a build shipped must not reach that
/// build as a raw value it cannot read, because iCloud carries folders to every Mac and an
/// unreadable filter takes the folder, the Space and the whole Pinned section down with it.
/// So `onMyRepos` goes out as `involved` plus a key older builds ignore — they show
/// "Involving Me" instead of nothing — and an unknown filter coming in reads as `involved`.
extension GitHubQuery {
    private enum Keys: String, CodingKey { case filter, repo, age, onMyRepos, hideChecks }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        filter = (try? c.decode(Filter.self, forKey: .filter)) ?? .involved
        if try c.decodeIfPresent(Bool.self, forKey: .onMyRepos) == true { filter = .onMyRepos }
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        age = try c.decodeIfPresent(Age.self, forKey: .age)
        checks = try c.decodeIfPresent(Bool.self, forKey: .hideChecks) != true
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(filter == .onMyRepos ? .involved : filter, forKey: .filter)
        if filter == .onMyRepos { try c.encode(true, forKey: .onMyRepos) }
        try c.encodeIfPresent(repo, forKey: .repo)
        try c.encodeIfPresent(age, forKey: .age)
        if !checks { try c.encode(true, forKey: .hideChecks) }
    }
}

// MARK: - The wire, and the reconcile

/// Everything about GitHub that can be proved without a network: the query string, the
/// response shape, what a status code means, and the rule that turns a list of pull
/// requests into rows appearing and vanishing.
///
/// ponytail: raw REST over `URLSession`, no SDK and no GraphQL. One endpoint, four
/// qualifiers, five fields — a dependency for that is a dependency for a `URL` and a
/// `JSONDecoder` the standard library already has.
package enum GitHub {
    package static let api = "https://api.github.com"

    /// Presentation metadata belongs to the PR, even when its parked tab has never loaded.
    package struct Row: Equatable, Sendable {
        /// The pull request's author, or for a feed row the feed's name.
        package var author: String
        package var state: State
        /// The head commit's CI rollup; nil when unknown, switched off, or not open.
        package var checks: Checks? = nil
        /// When a feed entry was published. Nil for GitHub rows.
        package var date: Date? = nil
        /// A feed row: drawn with its own favicon, not GitHub's mark.
        package var feed = false

        package init(author: String, state: State, checks: Checks? = nil, date: Date? = nil, feed: Bool = false) {
            self.author = author
            self.state = state
            self.checks = checks
            self.date = date
            self.feed = feed
        }

        package var subtitle: String {
            // A feed that writes its local time as GMT dates a new post hours ahead: that is now.
            let published = date.map { Swift.min($0, Date.now) }
            return [author, state.badge,
                    published.map { $0.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)) } ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    package enum State: String, Sendable {
        case open, draft, merged, closed, unavailable

        package var badge: String {
            switch self {
            case .merged: "Merged"
            case .closed: "Closed"
            case .open, .draft, .unavailable: ""
            }
        }

        /// `noun` is the folder's (`LiveSource.noun`): "pull request", "issue" or "post".
        package func says(_ noun: String = "pull request") -> String {
            switch self {
            case .open: "Open " + noun
            case .draft: "Draft " + noun
            case .merged: "Merged " + noun
            case .closed: "Closed " + noun
            case .unavailable: "No longer in this view"
            }
        }
    }

    /// GitHub's `statusCheckRollup`, folded to the three colours its own favicon wears.
    package enum Checks: String, Sendable {
        case pending, passing, failing

        package init?(rollup: String) {
            switch rollup {
            case "SUCCESS": self = .passing
            case "FAILURE", "ERROR": self = .failing
            case "PENDING": self = .pending
            // EXPECTED (a required status nobody has posted yet) can stay that way for good,
            // and a pending dot would keep the folder on the one-minute clock forever.
            default: return nil
            }
        }

        package var says: String {
            switch self {
            case .pending: "checks running"
            case .passing: "checks passed"
            case .failing: "checks failed"
            }
        }
    }

    // MARK: The query

    /// "owner/name", cleaned, or nil when it is not that. Deliberately strict: the string
    /// goes into a search query, and a slash or a space smuggled through would silently
    /// widen the folder to somebody else's repositories rather than fail.
    package static func repository(_ raw: String) -> String? {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: "/",
                                                                   omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")
        guard parts.allSatisfy({ !$0.isEmpty && CharacterSet(charactersIn: String($0))
                                                    .isSubset(of: allowed) })
        else { return nil }
        return parts.joined(separator: "/")
    }

    /// Construct credentialed requests only for validated GitHub pull-request or issue paths.
    package static func detailURL(_ row: String) -> URL? {
        guard let url = URL(string: row), url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count >= 5, parts[3] == "pull" || parts[3] == "issues",
              let repo = repository(parts[1] + "/" + parts[2]),
              let number = Int(parts[4]), number > 0 else { return nil }
        return URL(string: api + "/repos/" + repo + (parts[3] == "pull" ? "/pulls/" : "/issues/")
                   + String(number))
    }

    struct MenuPR: Equatable, Sendable {
        package let url: URL
        let number: Int
        /// An issue rather than a pull request: the menu says "Issue".
        var issue = false
    }

    /// Resolve the folder's PR, independently of refresh metadata or the tab's live page.
    static func menuPR(row: String, in folder: Folder) -> MenuPR? {
        guard let source = folder.live, source.query != nil,
              let owned = folder.owned?.first(where: { GitHub.row(row, isFor: $0) }),
              let detail = detailURL(owned),
              let number = Int(detail.lastPathComponent),
              let url = URL(string: "https://github.com/" + detail.pathComponents[2]
                            + "/" + detail.pathComponents[3]
                            + (source.isIssues ? "/issues/" : "/pull/") + String(number))
        else { return nil }
        return MenuPR(url: url, number: number, issue: source.isIssues)
    }

    // MARK: Reconciling

    /// Whether a row's page is that pull request: its own page, or anything under it —
    /// Files changed, a commit, a review.
    ///
    /// Matching on equality alone would make the folder think the pull request had gone the
    /// moment you clicked "Files changed" inside its row, and the next refresh would close
    /// the tab out from under you. A prefix is all it takes, and it costs no extra state:
    /// the row's url is written down as it always was.
    /// `exact` for feed folders: a feed's urls are anybody's, and a site-wide entry link must
    /// not claim every page under it.
    package static func row(_ url: String, isFor pr: String, exact: Bool = false) -> Bool {
        url == pr || !exact && url.hasPrefix(pr + "/") || url.hasPrefix(pr + "#") || url.hasPrefix(pr + "?")
    }

    /// Which of the rows sitting directly in a live folder are the folder's own work, in
    /// drawing order: the ones whose url `owned` records — `Folder.owned`, which is written
    /// down with the folder — matched by prefix for the reason `row(_:isFor:)` exists.
    /// Everything else in the folder is the user's and is no part of any reconcile.
    ///
    /// Nothing is ever adopted. A folder that has never refreshed owns nothing and so takes
    /// nothing; it fills itself from empty, which is the same thing it did on the day it was
    /// made. Guessing instead — "a pull request page in a live folder must be the folder's"
    /// — is wrong exactly once, on the pull request you dragged in by hand, and being wrong
    /// there means closing a tab nobody asked to close.
    ///
    /// One row per url. Two rows on the same page would otherwise both answer to it, and a
    /// plan would name it twice: ordered twice and closed twice. The first is the folder's;
    /// `applyLive` closes the extra copy, since a folder showing one pull request twice is
    /// a bug the user cannot otherwise get rid of — refreshing never touched it.
    ///
    /// A row is named by the pull request it was pinned at, not the page it is on
    /// (`rowURL`, over `Tab.pinnedURL`): click a link inside a pull request and the row is
    /// still the folder's, still live, and still goes when the pull request does — the way
    /// its × sends it back to the pull request rather than parking it on the link. Only a
    /// row *taken out* of the folder — unpinned, dragged away, archived — stops matching,
    /// and that is what `GitHub.dismissed` reads as the user's hand.
    package static func mine(_ here: [String], owned: [String], exact: Bool = false) -> [String] {
        var seen = Set<String>()
        return here.filter { r in
            owned.contains { row(r, isFor: $0, exact: exact) } && seen.insert(r).inserted
        }
    }

    /// What a refresh does to a folder's rows. The rows become exactly the pull requests the
    /// search returned, in the order it returned them — except that a row whose pull request
    /// has just gone is kept for one more refresh showing its final status, so
    /// it says goodbye rather than blinking out.
    package struct Plan: Equatable, Sendable {
        /// Pull request urls with no row yet, in search order.
        package var add: [String] = []
        /// Row urls to close: their pull request has gone and they already said goodbye.
        package var remove: [String] = []
        /// Row urls kept one more refresh, marked closed.
        package var closing: [String] = []
        /// Every row that should remain, in the order to draw it.
        package var order: [String] = []
        /// What each arriving row is called, by url, so it has a name before it has ever
        /// loaded. A row parked with no title read "New Tab" until somebody clicked it.
        package var titles: [String: String] = [:]

        package init() {}

        package var changesRows: Bool { !add.isEmpty || !remove.isEmpty || !closing.isEmpty }
    }

    /// What a refresh actually takes out, given what the user is looking at. A page is never
    /// taken out from under someone — not the tab in front, not another pane of the split —
    /// so those rows come back as `held` instead: the folder keeps them, wearing their
    /// goodbye, and the next refresh takes them once the user has moved on.
    ///
    /// Split out of `applyLive` and pure for it: "a refresh never closes the page you are
    /// reading, and never has a reason to touch `current`" is worth proving offline rather
    /// than trusting a guard in the middle of a store mutation.
    package static func removing(_ plan: Plan, showing: Set<String>) -> (remove: [String], held: [String]) {
        (plan.remove.filter { !showing.contains($0) },
         plan.remove.filter { showing.contains($0) })
    }
}

// MARK: - What the sidebar reads

/// One per profile: what each live folder last came back with, and which are failing. The
/// sidebar observes this and reads it while it draws, so it lives here, in `vane`, as plain
/// stored values. Everything that fills it — the clock, the token, the fetching, the
/// sign-in — is `LiveFolders`, in VaneLiveFolders, reached through `LiveFoldersHooks`.
@MainActor package final class LiveFoldersState: ObservableObject {

    /// Arc's live folder, which is the only one there is: what it is called and what it
    /// holds. `involved` is the sentence the callout says — "pull requests from you and
    /// your team" is yours and the ones they want you on — and every repository, because
    /// narrowing to one is a thing you discover you want later, in "Edit Live Folder…",
    /// not a question to be asked first.
    package nonisolated static let pullRequests = "Pull Requests"
    package nonisolated static let issues = "Issues"
    package nonisolated static let defaultQuery = GitHubQuery(filter: .involved, repo: nil)

    private static var byProfile: [UUID: LiveFoldersState] = [:]

    package static func shared(for profileID: UUID) -> LiveFoldersState {
        if let there = byProfile[profileID] { return there }
        let made = LiveFoldersState(profileID: profileID)
        byProfile[profileID] = made
        return made
    }

    /// The profile's state if it has one, and nothing if it has not.
    package static func existing(for profileID: UUID) -> LiveFoldersState? { byProfile[profileID] }

    /// The profile's last window has gone (`LiveFolders.forget`).
    package static func forget(_ profileID: UUID) { byProfile[profileID] = nil }

    package let profileID: UUID

    /// Per-folder metadata, scoped to rows owned by that live folder.
    @Published package var rows: [UUID: [String: GitHub.Row]] = [:]
    /// Folders whose last refresh failed. The mark wears `Look.warning` until one succeeds.
    @Published package var failing: Set<UUID> = []

    package init(profileID: UUID) {
        self.profileID = profileID
    }

    package func row(of row: String, in folder: Folder) -> GitHub.Row? {
        let exact = folder.live?.isFeed == true
        guard let values = rows[folder.id],
              !GitHub.mine([row], owned: folder.owned ?? [], exact: exact).isEmpty else { return nil }
        return values[row] ?? values.first { GitHub.row(row, isFor: $0.key, exact: exact) }?.value
    }
}

// MARK: - The store's side

extension TabStore {
    /// The page a pinned row stands for, by the row's id — the pull request it was pinned at,
    /// whatever it has been browsed to since (`Tab.pinnedURL`). nil for a row whose tab has
    /// gone.
    package func rowURL(_ id: String) -> String? {
        tabs.first { $0.id.uuidString == id }?.pinnedURL?.absoluteString
    }

    func livePullRequest(_ id: Tab.ID) -> GitHub.MenuPR? {
        guard let tab = tabs.first(where: { $0.id == id }), tab.kind == .pinned,
              let folder = pins.folder(holding: id.uuidString),
              let home = tab.pinnedURL?.absoluteString,
              pins.children(of: folder.id).first(where: { rowURL($0) == home }) == id.uuidString
        else { return nil }
        return GitHub.menuPR(row: home, in: folder)
    }

    /// Explicitly archive in one step; a normal pinned close only parks the page.
    func archivePullRequest(_ id: Tab.ID) {
        leaving([id]) { [weak self] in self?.archivePullRequestNow(id) }
    }

    private func archivePullRequestNow(_ id: Tab.ID) {
        if sharingReady { SharedTabs.flush() }
        guard let pr = livePullRequest(id),
              let folder = pins.folder(holding: id.uuidString),
              let tab = tabs.first(where: { $0.id == id }) else { return }
        pins.edit(folder: folder.id) {
            var hidden = $0.dismissed ?? []
            if !hidden.contains(pr.url.absoluteString) { hidden.append(pr.url.absoluteString) }
            $0.dismissed = hidden
        }
        if !isPrivate {
            Archive.shared(for: profileID).add(url: pr.url, title: TidyTitles.title(for: tab),
                                              space: currentSpaceID, littleArc: isLittle)
        }
        move(id, to: .today)
        close(id)
        axAnnounce(pr.issue ? "Issue archived." : "Pull request archived.")
    }

    /// "New Live Folder…", the whole of it. Arc has one kind of live folder and asks nothing
    /// about it: signed in, the folder is there on the click, holding the pull requests you
    /// and your team have between you. Signed out, the click is a sign-in — the consent page
    /// in a tab of this window — and the folder is made when that comes back.
    ///
    /// `sheet` is the way in for a build with no client secret compiled in: there is no
    /// consent page to send anyone to, so the old sheet asks for a personal access token
    /// instead. See `OAuthSecret` and `LiveFolders.route`.
    func askForLiveFolder(_ kind: LiveKind = .pullRequests, orShow sheet: () -> Void) {
        liveSheetIsFeed = false
        LiveFoldersHooks.askForLiveFolder(self, kind, sheet)
    }

    /// "New Live Folder ▸ Feed…": always the sheet, there is nothing to sign in to.
    func askForFeedFolder(orShow sheet: () -> Void) {
        liveSheetIsFeed = true
        sheet()
    }

    /// The one live folder there is, made: Arc's name, Arc's contents, every repository the
    /// account can see. "Edit Live Folder…" is where any of that is changed afterwards —
    /// which is the point of not asking first.
    @discardableResult
    package func newGitHubFolder(_ kind: LiveKind = .pullRequests) -> Folder? {
        let made = kind == .issues
            ? newLiveFolder(named: LiveFoldersState.issues, source: .issues(LiveFoldersState.defaultQuery))
            : newLiveFolder(named: LiveFoldersState.pullRequests, source: .github(LiveFoldersState.defaultQuery))
        // The callout is Arc's: a card hanging off the folder that was just made, saying
        // what it is going to do, gone on the next click or after `Look.calloutDuration`.
        // Per window, because the folder was made in this one.
        if let made { announce(folder: made.id) }
        return made
    }

    /// Puts the callout up, and takes it down again on its own. A click anywhere else takes
    /// it too — that is the popover's own behaviour, through the binding in
    /// `LiveFolderCallout` — and this is only the clock under it.
    ///
    /// The folder id is checked again on the way out so a second folder made inside the same
    /// six seconds keeps its own callout rather than losing it to the first one's timer.
    func announce(folder: UUID) {
        announcing = folder
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Look.calloutDuration))
            guard let self, announcing == folder else { return }
            announcing = nil
        }
    }

    /// "New Live Folder…": a folder at the end of the Pinned section with a source attached.
    /// It is not opened for renaming the way `newFolder` is — the folder's name is decided
    /// before it is made, either by Arc's one kind or by the sheet.
    @discardableResult
    package func newLiveFolder(named name: String, source: LiveSource) -> Folder? {
        syncShapes()
        let made = Motion.list { () -> Folder? in
            guard let f = pins.newFolder(named: name) else { return nil }
            pins.edit(folder: f.id) { $0.live = source }
            applyOrder(.pinned)
            return pins.folder(f.id)
        }
        savePins()
        if let made {
            axAnnounce("New live folder \(made.name).")
            LiveFoldersHooks.refreshNow(profileID, made.id)
        }
        return made
    }

    /// "Edit Live Folder…": the name and the query, together, because changing the query
    /// without renaming the folder leaves a folder called "Review Requested" full of the
    /// pull requests you wrote.
    package func editLiveFolder(_ id: UUID, named name: String, source: LiveSource) {
        pins.edit(folder: id) {
            // A different search is a different view, and what was hidden from the old one
            // has nothing to say about this one. A rename is not: the folder still shows the
            // same pull requests, minus the ones taken out of it.
            // Neither is the check-dot switch.
            if $0.live?.ignoringChecks != source.ignoringChecks { $0.dismissed = nil }
            $0.name = name
            $0.live = source
        }
        savePins()
        LiveFoldersHooks.refreshNow(profileID, id)
    }

    /// "Show Hidden Again": every pull request taken out of this folder by hand comes back on
    /// the refresh this asks for. In every window showing the folder, for the reason
    /// `LiveFolders.stopKeepingFilled` does it in every window — each holds its own copy of
    /// the Space and each writes it back, so one left holding the old list would put it
    /// straight back on its next save. Private and Little windows are no part of it, for the
    /// reason `LiveFolders.stores()` leaves them out: they are not where this profile's
    /// Spaces live, and a live folder never refreshes in one.
    package func showHiddenAgain(_ id: UUID) {
        for store in TabStore.all where store.profileID == profileID
            && !store.isPrivate && !store.isLittle && store.pins.folder(id) != nil {
            store.pins.edit(folder: id) { $0.dismissed = nil }
            store.savePins()
        }
        LiveFoldersHooks.refreshNow(profileID, id)
    }

    /// The refresh, applied: rows leave, rows arrive, and the folder ends up holding exactly
    /// the pull requests the search returned, in its order.
    ///
    /// `plan` only ever names rows the folder owns (see `GitHub.mine`, over the folder's own
    /// `owned`), so everything else in the folder — a page the user dragged in, a pull
    /// request they dragged in, a folder they nested inside it — is untouched by all of this.
    ///
    /// Returns the rows it held back because the user is looking at them, so the folder can
    /// go on owning them and go on drawing their goodbye until it can take them.
    @discardableResult
    package func applyLive(_ plan: GitHub.Plan, to folder: UUID) -> [String] {
        if sharingReady { SharedTabs.flush() }
        guard let live = pins.folder(folder) else { return [] }
        // Rows saved before `liveMade` existed, or brought back by iCloud: GitHub's own title
        // on a row the folder owns says the folder made it. A page dragged in wears the page's
        // title. Not for feeds, which choose their titles.
        if live.live?.isFeed == false, let owned = live.owned {
            var adopted = false
            for id in pins.children(of: folder) {
                guard let i = pins.index(of: id), pins.entries[i].liveMade == nil,
                      let url = rowURL(id), owned.contains(url), let title = plan.titles[url],
                      let tab = tabs.first(where: { $0.id.uuidString == id }),
                      tab.suspended, tab.title == title else { continue }
                pins.entries[i].liveMade = true
                adopted = true
            }
            if adopted { savePins() }
        }
        // A pull request renamed on GitHub renames its row, as Arc does — but only a parked
        // one: a loaded page has a title of its own, and the next refresh of that page is
        // GitHub's to retitle. Before the guard below, because a rename changes no rows.
        // Only rows the folder made: one the user dragged in keeps the name it has, even
        // once the source lists its page and the folder takes it over.
        for id in pins.children(of: folder) {
            guard pins.index(of: id).map({ pins.entries[$0].liveMade == true }) == true,
                  let url = rowURL(id), let title = plan.titles[url],
                  let tab = tabs.first(where: { $0.id.uuidString == id }),
                  tab.suspended, tab.title != title else { continue }
            tab.title = title
            // And the name frozen against that page, or the row would go on wearing the
            // title the pull request had when it was pinned: the frozen name sits above the
            // live one (`TidyTitles.pick`), which is the whole point of it everywhere else.
            // The frozen names are per profile and keyed by url, so only when every other
            // row standing for that page is also a live folder's own row: a pinned tab or
            // Favourite on the same page keeps the name it was given. And only over a name
            // already there: with none, the row's title is what it shows.
            if !tab.isPrivate, let home = URL(string: url),
               TidyTitles.pinnedName(for: home, in: profileID) != nil,
               !Self.othersStand(for: home, in: profileID, besides: tab) {
                TidyTitles.recordPinnedName(title, for: home, in: profileID)
            }
        }
        guard plan.changesRows || liveRows(in: folder, owning: plan) != plan.order else { return [] }
        var byURL: [String: Tab.ID] = [:]
        // Second copies of a row the folder owns. A sync merge or a restore that kept two
        // identities for one pull request, or an older build that added a twin beside a row
        // dragged in by hand, leaves two rows on one url, and nothing else ever takes the
        // extra out: the plan names each url once. Refresh is what tidies them.
        var extras: [Tab.ID] = []
        let named = Set(plan.order)
        for id in pins.children(of: folder) {
            guard let url = rowURL(id),
                  let tab = tabs.first(where: { $0.id.uuidString == id }) else { continue }
            if byURL[url] == nil { byURL[url] = tab.id } else if named.contains(url) { extras.append(tab.id) }
        }
        // The rows the user is looking at are left exactly where they are. Their pull
        // requests have gone, but taking a page out from under someone is not what "the
        // folder refreshed" should mean; the next refresh, once they have moved on, takes
        // them. Every pane of a split counts, not just the active one — the other panes are
        // every bit as much on screen. It is also the only way `current` could come into
        // this at all: nothing below writes it.
        // And every window: these rows are shared, so closing one here closes it there.
        var staying = Set([current].compactMap { $0 } + (activeSplit?.tabs ?? [])
            + tabs.map(\.id).filter(shownInAnotherWindow))
        // Nor does a locked folder give up a row (`move` and `close` refuse). Held, so the
        // folder still owns it and takes it once unlocked, instead of keeping it for good.
        if isFolderLocked(folder) { staying.formUnion(byURL.values) }
        // Nor a page at work: playing, in a call, or with something typed into it. The last
        // takes asking the page, so it stays this time and is parked if it holds nothing.
        for id in plan.remove.compactMap({ byURL[$0] }) + extras where !staying.contains(id) {
            guard let tab = tabs.first(where: { $0.id == id }) else { continue }
            if MediaState.shared.keepsRunning(tab) || DocumentPictureInPicture.isOpen(from: tab) {
                staying.insert(id)
            } else if tab.existingWeb != nil, tab.touched {
                staying.insert(id)
                parkUnlessWorking(tab)
            }
        }
        let (remove, held) = GitHub.removing(plan, showing: Set(staying.compactMap {
            rowURL($0.uuidString)
        }))
        // One close transaction, with the sidebar told once at the end: it only ever sees
        // the row gone from the folder, so the row closes in place the way a closed tab
        // does, instead of sliding down into Today and fading out there.
        Motion.animate(Look.tabClose) {
            sidebarObservation.withCompletedChanges {
                for url in remove {
                    guard let id = byURL[url] else { continue }
                    // A pinned tab is never closed — `close` parks it in place. Nobody pinned
                    // this one by hand, so it stops being pinned first and then goes for real.
                    // Reopen Closed Tab gets only one the user has opened (it has a state): a
                    // busy feed would push out every tab they closed themselves.
                    let opened = tabs.first { $0.id == id }.map { !$0.suspended || $0.snapshot.state != nil } ?? false
                    move(id, to: .today)
                    close(id, moving: !opened)
                    byURL[url] = nil
                }
                // Same treatment for the extra copies, bar the one you are looking at.
                for id in extras where !staying.contains(id) {
                    move(id, to: .today)
                    close(id)
                }
            }
        }
        // Parked, and unfocused, and inside the Pinned run: see `newBlankTab(focus:as:)`.
        // A row already sitting on that exact url — one dragged in by hand before the folder
        // found it — becomes the folder's row instead of getting a twin.
        var made = Set<String>()
        for url in plan.add.compactMap(URL.init(string:)) where byURL[url.absoluteString] == nil {
            let tab = newBlankTab(focus: false, as: .pinned)
            tab.park(url: url, Parked(title: plan.titles[url.absoluteString] ?? ""))
            byURL[url.absoluteString] = tab.id
            made.insert(tab.id.uuidString)
        }
        syncShapes()
        Motion.list {
            var previous: String?
            for url in plan.order {
                guard let id = byURL[url]?.uuidString else { continue }
                if let previous {
                    pins.move(id, next: previous, after: true)
                } else if pins.entries.first(where: { $0.id == id })?.parent != folder {
                    // Only the first row ever needs `into:`, and only when it is not already
                    // in the folder: `into:` lands at the end of the folder's whole subtree,
                    // which is past anything the user nested inside it.
                    pins.move(id, into: folder)
                }
                previous = id
            }
            for index in pins.entries.indices
            where pins.entries[index].parent == folder && made.contains(pins.entries[index].id) {
                pins.entries[index].liveMade = true
            }
            // The rows already belong to the folder. Expose only the new arrivals while
            // it stays folded, retaining row identity and the usual list animation.
            if pins.folder(folder)?.collapsed == true {
                let arrivals = Set(plan.add.compactMap { byURL[$0]?.uuidString })
                for index in pins.entries.indices where pins.entries[index].parent == folder {
                    if arrivals.contains(pins.entries[index].id) {
                        pins.entries[index].liveArrival = true
                    }
                }
            }
            applyOrder(.pinned)
        }
        savePins()
        return held
    }

    /// Parks a page the user has left, unless it has unsaved work.
    private func parkUnlessWorking(_ tab: Tab) {
        Task { [weak self] in
            if await tab.hasUnsubmittedInput() { return }
            guard await tab.canLeaveAlone(), let self, !shownInAnotherWindow(tab.id),
                  !onScreenTabs.contains(where: { $0 === tab }), !MediaState.shared.keepsRunning(tab),
                  !DocumentPictureInPicture.isOpen(from: tab) else { return }
            tab.suspend()
        }
    }

    /// Whether a row other than `tab` stands for `home` without being one a live folder
    /// made.
    private static func othersStand(for home: URL, in profileID: UUID, besides tab: Tab) -> Bool {
        all.contains { store in
            store.profileID == profileID && store.everyTab.contains { other in
                guard other !== tab, other.stays, !other.isPrivate, other.homeURL == home else { return false }
                let id = other.id.uuidString
                return !([store.pins] + store.stashes.values.map(\.pins)).contains { pins in
                    pins.index(of: id).map { pins.entries[$0].liveMade == true } == true
                        && pins.folder(holding: id)?.live != nil
                }
            }
        }
    }

    /// The folder's owned rows as they stand, for the "nothing to do" test. Takes the plan
    /// rather than asking `LiveFolders` again: the plan already names every row in question.
    private func liveRows(in folder: UUID, owning plan: GitHub.Plan) -> [String] {
        let named = Set(plan.order)
        return pins.children(of: folder).compactMap(rowURL).filter { named.contains($0) }
    }
}
