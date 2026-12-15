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
    case github(GitHubQuery)

    /// What the folder's "Edit…" sheet opens on, and what a nameless folder is called.
    var title: String {
        switch self {
        case .github(let q): q.filter.title
        }
    }
}

/// What a GitHub live folder tracks: one of Arc's four "about me" filters, optionally
/// narrowed to a single repository.
package struct GitHubQuery: Codable, Equatable, Sendable {
    /// Arc's four. Each is one GitHub search qualifier and nothing else, which is why
    /// there is no free-text query box: a folder is a saved *view*, not a search bar.
    package enum Filter: String, Codable, CaseIterable, Sendable, Identifiable {
        /// GitHub's `involves:` — authored, assigned, mentioned or asked to review, in one
        /// search. What Arc's "pull requests from you and your team" actually means: a
        /// folder that only held review requests sat empty for anyone whose own pull
        /// requests were the ones open.
        /// `onMyRepos` is the one `involves:` misses: a stranger's pull request on your own
        /// repository involves you in nothing until you touch it.
        case involved, reviewRequested, assigned, created, mentioned, onMyRepos

        package var id: String { rawValue }

        var title: String {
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
        var qualifier: String {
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

        var title: String {
            switch self {
            case .week: "Last 7 Days"
            case .month: "Last 30 Days"
            case .quarter: "Last 90 Days"
            }
        }

        var days: Int {
            switch self {
            case .week: 7
            case .month: 30
            case .quarter: 90
            }
        }
    }

    var filter: Filter = .involved
    /// "owner/name", or nil for every repository the token can see.
    package var repo: String?
    /// How recently the pull request was touched, or nil for any time.
    var age: Age? = nil
}

/// Written by hand for one reason: a filter added after a build shipped must not reach that
/// build as a raw value it cannot read, because iCloud carries folders to every Mac and an
/// unreadable filter takes the folder, the Space and the whole Pinned section down with it.
/// So `onMyRepos` goes out as `involved` plus a key older builds ignore — they show
/// "Involving Me" instead of nothing — and an unknown filter coming in reads as `involved`.
extension GitHubQuery {
    private enum Keys: String, CodingKey { case filter, repo, age, onMyRepos }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        filter = (try? c.decode(Filter.self, forKey: .filter)) ?? .involved
        if try c.decodeIfPresent(Bool.self, forKey: .onMyRepos) == true { filter = .onMyRepos }
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        age = try c.decodeIfPresent(Age.self, forKey: .age)
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(filter == .onMyRepos ? .involved : filter, forKey: .filter)
        if filter == .onMyRepos { try c.encode(true, forKey: .onMyRepos) }
        try c.encodeIfPresent(repo, forKey: .repo)
        try c.encodeIfPresent(age, forKey: .age)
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
    final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme?.lowercased() == "https"
                && request.url?.host?.lowercased() == "api.github.com" ? request : nil)
        }
    }

    static let api = "https://api.github.com"
    /// GitHub's largest page, followed by its `Link` header up to `maximumPages`. A search
    /// cut short is not harmless: a row past the cut reads as gone and the folder drops it.
    static let perPage = 100
    /// Two hundred pull requests is past what a folder is for, and each page is one more
    /// call against the search quota every folder on every refresh shares.
    static let maximumPages = 2

    /// One pull request, as much of it as a row needs.
    struct PR: Equatable, Sendable {
        package var url: String
        var title: String
        var draft: Bool
        var repo: String
        var number: Int
        var author: String = ""
    }

    /// Presentation metadata belongs to the PR, even when its parked tab has never loaded.
    package struct Row: Equatable, Sendable {
        var author: String
        var state: State

        var subtitle: String {
            [author, state.badge].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    package enum State: String, Sendable {
        case open, draft, merged, closed, unavailable

        var badge: String {
            switch self {
            case .merged: "Merged"
            case .closed: "Closed"
            case .open, .draft, .unavailable: ""
            }
        }

        var says: String {
            switch self {
            case .open: "Open pull request"
            case .draft: "Draft pull request"
            case .merged: "Merged pull request"
            case .closed: "Closed pull request"
            case .unavailable: "No longer in this view"
            }
        }
    }

    /// Why a refresh came back with nothing. Never a reason to empty a folder — see
    /// `LiveFolders.refresh`.
    enum Trouble: Error, Equatable, Sendable {
        case unauthorised
        case rateLimited
        case forbidden
        /// 422: GitHub understood the request and refused the search — in practice a
        /// repository that does not exist, or one this token is not allowed to see.
        case badQuery
        case refused(Int)
        case offline

        var says: String {
            switch self {
            case .unauthorised: "GitHub refused the token. Sign in again in Edit Live Folder."
            case .rateLimited: "GitHub is rate-limiting Vane. The folder will try again shortly."
            case .forbidden: "GitHub denied access. Check the token’s repository permissions or your organization’s SSO authorization."
            case .badQuery: "GitHub would not run that search. Check the repository name, and "
                + "that your token is allowed to see it."
            case .refused(let code): "GitHub answered \(code). The folder kept what it had."
            case .offline: "Could not reach GitHub. The folder kept what it had."
            }
        }
    }

    /// A 403 may be a permission/SSO denial or a rate limit. Only the response's
    /// rate-limit evidence identifies the latter; neither means the token was revoked.
    ///
    /// GitHub's "Bad credentials" requests reconnection; another 401 is reported by number.
    /// Neither authorizes deletion of a saved credential: rejection can mean expiration,
    /// revocation, or an old request racing a replacement sign-in.
    static func trouble(status: Int, remaining: String? = nil,
                        retryAfter: String? = nil, message: String? = nil) -> Trouble? {
        switch status {
        case 200..<300: nil
        case 401: message?.lowercased().contains("bad credentials") == true
            ? .unauthorised : .refused(401)
        case 429: .rateLimited
        case 403:
            remaining == "0" || retryAfter != nil
                || (message?.lowercased().contains("rate limit") == true)
                || (message?.lowercased().contains("abuse detection") == true)
                ? .rateLimited : .forbidden
        case 422: .badQuery
        default: .refused(status)
        }
    }

    /// When a rate-limited reply says GitHub will take requests again. `Retry-After` (in
    /// seconds) wins; an exhausted quota names its reset as epoch seconds; a reply with
    /// neither waits a minute, which is what GitHub asks of a secondary limit. Never more
    /// than an hour, so a clock that is badly wrong cannot park the folders for the day.
    static func rateLimitResume(retryAfter: String?, reset: String?, remaining: String?,
                                now: Date) -> Date {
        let ceiling = now.addingTimeInterval(60 * 60)
        func number(_ text: String?) -> TimeInterval? {
            text.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0.isFinite ? $0 : nil }
        }
        if let seconds = number(retryAfter), seconds >= 0 {
            return min(now.addingTimeInterval(max(seconds, 1)), ceiling)
        }
        if remaining == "0", let epoch = number(reset) {
            let at = Date(timeIntervalSince1970: epoch)
            if at > now { return min(at, ceiling) }
        }
        return now.addingTimeInterval(60)
    }

    // MARK: The query

    /// "owner/name", cleaned, or nil when it is not that. Deliberately strict: the string
    /// goes into a search query, and a slash or a space smuggled through would silently
    /// widen the folder to somebody else's repositories rather than fail.
    static func repository(_ raw: String) -> String? {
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

    /// The search GitHub is asked. Only open pull requests: a folder of closed ones is the
    /// Library's job, and `is:open` is also what makes a row's disappearance mean something.
    /// `now` is a parameter so the whole query is provable offline: an age turns into a date
    /// on the wire, and a check against "seven days before whenever this ran" proves nothing.
    static func terms(_ q: GitHubQuery, now: Date = .now) -> String {
        var out = ["is:pr", "is:open", q.filter.qualifier]
        if let repo = q.repo.flatMap(repository) { out.append("repo:" + repo) }
        // GitHub reads a bare `updated:>=` date in UTC, so the day is counted in UTC too —
        // in the user's own calendar the folder would quietly hold a day more or less
        // depending on which side of midnight GMT they live.
        if let age = q.age { out.append("updated:>=" + day(now, minus: age.days)) }
        return out.joined(separator: " ")
    }

    /// `days` before `now`, as GitHub's YYYY-MM-DD. Nothing here is localised: this is a
    /// search qualifier, not a date shown to anybody.
    static func day(_ now: Date, minus days: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let then = cal.date(byAdding: .day, value: -days, to: now) ?? now
        let d = cal.dateComponents([.year, .month, .day], from: then)
        return String(format: "%04d-%02d-%02d", d.year ?? 0, d.month ?? 0, d.day ?? 0)
    }

    /// `URLComponents` does the escaping — the terms carry spaces, `:` and `/`, and hand
    /// rolling that is exactly how a repo name ends up meaning two qualifiers.
    static func search(_ q: GitHubQuery) -> URL? {
        var c = URLComponents(string: api + "/search/issues")
        c?.queryItems = [URLQueryItem(name: "q", value: terms(q, now: .now)),
                         URLQueryItem(name: "per_page", value: String(perPage))]
        return c?.url
    }

    /// The `rel="next"` page of a `Link` header, and only while it stays on the search
    /// endpoint: the token goes with it.
    static func nextPage(_ link: String?) -> URL? {
        guard let link, let match = link.firstMatch(of: /<([^>]+)>\s*;\s*rel="next"/),
              let url = URL(string: String(match.1)), url.scheme == "https",
              url.host == "api.github.com", url.path == "/search/issues" else { return nil }
        return url
    }

    /// The headers every call carries. `X-GitHub-Api-Version` is what stops a future
    /// default shape arriving unannounced.
    static func request(_ url: URL, token: String) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        r.setValue("Vane", forHTTPHeaderField: "User-Agent")
        r.timeoutInterval = 15
        return r
    }

    // MARK: The reply

    private struct Author: Decodable { let login: String }

    private struct Reply: Decodable {
        struct Item: Decodable {
            let htmlUrl: String
            let title: String
            let draft: Bool?
            let number: Int
            let repositoryUrl: String?
            let user: Author?
        }
        let items: [Item]
    }

    /// nil when the body is not a search reply at all; an empty array is a real answer
    /// ("no pull requests"), and the two must not be confused — one keeps the rows, the
    /// other empties the folder.
    static func decode(_ data: Data) -> [PR]? {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? d.decode(Reply.self, from: data) else { return nil }
        // Only real pull-request pages become rows: a row is a tab, so never javascript:, file: or vane:.
        return reply.items.filter { detailURL($0.htmlUrl) != nil }.map {
            PR(url: $0.htmlUrl, title: $0.title, draft: $0.draft ?? false,
               // "https://api.github.com/repos/owner/name" → "owner/name". Falls back to
               // nothing rather than to a wrong name: it is only ever shown, never queried.
               repo: ($0.repositoryUrl.map { URL(string: $0) } ?? nil)
                   .map { $0.pathComponents.suffix(2).joined(separator: "/") } ?? "",
               number: $0.number, author: $0.user?.login ?? "")
        }
    }

    /// A missing search result can still be open (filter changes, age limits, or paging).
    /// Only the PR endpoint's merge evidence earns the Merged label.
    static func detail(_ data: Data) -> Row? {
        struct Reply: Decodable {
            let user: Author?
            let state: String
            let draft: Bool?
            let merged: Bool?
            let mergedAt: String?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(Reply.self, from: data),
              reply.state == "open" || reply.state == "closed" else { return nil }
        let state: State = reply.merged == true || reply.mergedAt != nil ? .merged
            : reply.state == "closed" ? .closed : reply.draft == true ? .draft : .open
        return Row(author: reply.user?.login ?? "", state: state)
    }

    /// Construct credentialed requests only for validated GitHub PR paths.
    static func detailURL(_ row: String) -> URL? {
        guard let url = URL(string: row), url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count >= 5, parts[3] == "pull",
              let repo = repository(parts[1] + "/" + parts[2]),
              let number = Int(parts[4]), number > 0 else { return nil }
        return URL(string: api + "/repos/" + repo + "/pulls/" + String(number))
    }

    struct MenuPR: Equatable, Sendable {
        package let url: URL
        let number: Int
    }

    /// Resolve the folder's PR, independently of refresh metadata or the tab's live page.
    static func menuPR(row: String, in folder: Folder) -> MenuPR? {
        guard case .github = folder.live,
              let owned = folder.owned?.first(where: { GitHub.row(row, isFor: $0) }),
              let detail = detailURL(owned),
              let number = Int(detail.lastPathComponent),
              let url = URL(string: "https://github.com/" + detail.pathComponents[2]
                            + "/" + detail.pathComponents[3] + "/pull/" + String(number))
        else { return nil }
        return MenuPR(url: url, number: number)
    }

    /// Merges are permanent; closed PRs can reopen and merge between refreshes.
    static func detailRows(have: Set<String>, found: Set<String>, previous: [String: Row]) -> Set<String> {
        Set(have.filter { row in
            !found.contains { GitHub.row(row, isFor: $0) } && previous[row]?.state != .merged
        })
    }

    static func presentation(_ prs: [PR], goodbyes: Set<String>, previous: [String: Row],
                             details: [String: Row]) -> [String: Row] {
        var rows = Dictionary(prs.map { ($0.url, Row(author: $0.author,
                                                  state: $0.draft ? .draft : .open)) },
                              uniquingKeysWith: { first, _ in first })
        for url in goodbyes {
            let old = previous[url] ?? previous.first { row(url, isFor: $0.key) }?.value
            var value = details[url] ?? old ?? Row(author: "", state: .unavailable)
            if details[url] == nil, value.state == .open || value.state == .draft {
                value.state = .unavailable
            }
            if value.author.isEmpty { value.author = old?.author ?? "" }
            rows[url] = value
        }
        return rows
    }

    /// `GET /user`, the login, so the sheet can greet whoever the token belongs to.
    private struct User: Decodable { let login: String }

    static func login(_ data: Data) -> String? {
        (try? JSONDecoder().decode(User.self, from: data))?.login
    }

    // MARK: Reconciling

    /// Whether a row's page is that pull request: its own page, or anything under it —
    /// Files changed, a commit, a review.
    ///
    /// Matching on equality alone would make the folder think the pull request had gone the
    /// moment you clicked "Files changed" inside its row, and the next refresh would close
    /// the tab out from under you. A prefix is all it takes, and it costs no extra state:
    /// the row's url is written down as it always was.
    static func row(_ url: String, isFor pr: String) -> Bool {
        url == pr || url.hasPrefix(pr + "/") || url.hasPrefix(pr + "#") || url.hasPrefix(pr + "?")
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
    /// One row per url. Two rows on the same page — a second copy of a pull request dragged
    /// in — would otherwise both answer to it, and a plan would name it twice: ordered twice
    /// and closed twice. The first is the folder's; the extra copy is left alone, which is
    /// what "never close what you did not open" means when the two are indistinguishable.
    ///
    /// A row is named by the pull request it was pinned at, not the page it is on
    /// (`rowURL`, over `Tab.pinnedURL`): click a link inside a pull request and the row is
    /// still the folder's, still live, and still goes when the pull request does — the way
    /// its × sends it back to the pull request rather than parking it on the link. Only a
    /// row *taken out* of the folder — unpinned, dragged away, archived — stops matching,
    /// and that is what `GitHub.dismissed` reads as the user's hand.
    static func mine(_ here: [String], owned: [String]) -> [String] {
        var seen = Set<String>()
        return here.filter { r in
            owned.contains { row(r, isFor: $0) } && seen.insert(r).inserted
        }
    }

    /// Which pull requests this folder has been told to stop showing. A row the folder put
    /// here and that is not here any more — unpinned, dragged out, archived, its tab closed —
    /// was taken out by the user, and putting it straight back because GitHub still lists the
    /// pull request is the folder arguing with them. So the pull request is written down as
    /// dismissed and the next search skips it.
    ///
    /// `previous` is what the folder already had hidden, and an entry leaves it the moment
    /// its pull request stops coming back from GitHub: the pull request closed, and if it is
    /// ever reopened it is news again rather than something hidden months ago. That is also
    /// what keeps the list from growing forever — it can never be longer than one page of
    /// search results.
    ///
    /// A row the folder does not own is no part of this: a page dragged into the folder is
    /// not in `owned`, and dragging it out again dismisses nothing.
    ///
    /// `have` is built from the pull request each row was pinned at (`TabStore.rowURL`
    /// answers `Tab.pinnedURL`), so a row browsed off github — a link inside the pull
    /// request — is still in it and still the folder's. Only a row taken out of the folder
    /// is missing, which is what makes "missing but still open" mean the user's hand.
    static func dismissed(previous: [String], owned: [String], have: [String],
                          want: [String]) -> [String] {
        var out = previous.filter { want.contains($0) }
        var seen = Set(out)
        for pr in want where !seen.contains(pr) {
            guard owned.contains(where: { row($0, isFor: pr) }),
                  !have.contains(where: { row($0, isFor: pr) })
            else { continue }
            out.append(pr)
            seen.insert(pr)
        }
        return out
    }

    /// What a refresh does to a folder's rows. The rows become exactly the pull requests the
    /// search returned, in the order it returned them — except that a row whose pull request
    /// has just gone is kept for one more refresh showing its final status, so
    /// it says goodbye rather than blinking out.
    struct Plan: Equatable, Sendable {
        /// Pull request urls with no row yet, in search order.
        var add: [String] = []
        /// Row urls to close: their pull request has gone and they already said goodbye.
        var remove: [String] = []
        /// Row urls kept one more refresh, marked closed.
        var closing: [String] = []
        /// Every row that should remain, in the order to draw it.
        var order: [String] = []
        /// What each arriving row is called, by url, so it has a name before it has ever
        /// loaded. A row parked with no title read "New Tab" until somebody clicked it.
        var titles: [String: String] = [:]

        var changesRows: Bool { !add.isEmpty || !remove.isEmpty || !closing.isEmpty }
    }

    /// `have` are the folder's row urls in order, `want` the search's pull request urls in
    /// order, `closing` the rows already in the goodbye cycle.
    static func plan(have: [String], want: [String], closing: Set<String>) -> Plan {
        var seen = Set<String>()
        let wanted = want.filter { seen.insert($0).inserted }
        var out = Plan()
        for pr in wanted {
            if let row = have.first(where: { row($0, isFor: pr) }) {
                out.order.append(row)
            } else {
                out.add.append(pr)
                out.order.append(pr)          // the row is made at the pull request's url
            }
        }
        let gone = have.filter { r in !wanted.contains { row(r, isFor: $0) } }
        out.remove = gone.filter { r in closing.contains { row(r, isFor: $0) } }
        out.closing = gone.filter { r in !closing.contains { row(r, isFor: $0) } }
        out.order += out.closing              // the ones on their way out sink to the bottom
        return out
    }

    /// What a refresh actually takes out, given what the user is looking at. A page is never
    /// taken out from under someone — not the tab in front, not another pane of the split —
    /// so those rows come back as `held` instead: the folder keeps them, wearing their
    /// goodbye, and the next refresh takes them once the user has moved on.
    ///
    /// Split out of `applyLive` and pure for it: "a refresh never closes the page you are
    /// reading, and never has a reason to touch `current`" is worth proving offline rather
    /// than trusting a guard in the middle of a store mutation.
    static func removing(_ plan: Plan, showing: Set<String>) -> (remove: [String], held: [String]) {
        (plan.remove.filter { !showing.contains($0) },
         plan.remove.filter { showing.contains($0) })
    }

    /// The floor under every refresh. Expanding a folder and switching back to the window
    /// both ask for one, and a user flicking a folder open and shut would otherwise spend
    /// the hour's API budget in a minute.
    static func due(last: Date?, now: Date, every: TimeInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= every
    }
}

// MARK: - Signing in with GitHub

/// GitHub's OAuth web flow, which is how Vane gets a token without the user ever seeing one.
/// Arc does not ask for a personal access token and neither does this: "New Live Folder…"
/// opens github.com's own consent page in a tab, and the answer comes back to a `vane:` url
/// that never leaves the page.
///
/// ponytail: the web flow rather than the device flow. Vane *is* the browser — it can open
/// the consent page in a tab and read the redirect out of its own navigation delegate, which
/// is one cancelled navigation and no polling loop. The device flow exists for televisions.
///
/// Everything here is a pure value — a url in, a url or a request out — so `selfcheck --pure`
/// proves the whole handshake with no network and no consent page.
enum GitHubOAuth {
    /// Public by design: a client id identifies the app to GitHub and is in the redirect url
    /// anyway. The secret is `OAuthSecret.github`, and is not in the repository.
    nonisolated static let clientID = "Ov23liQ1Plm1UJ9nIlWd"
    /// Registered on the OAuth app. Deliberately a scheme macOS knows nothing about: it is
    /// *not* declared in the bundle's Info.plist, so it is not a system-wide handler another
    /// app can aim a url at. The only thing that ever sees one is `decidePolicyFor` in this
    /// process, which cancels it — see `ExternalApps.ownScheme`.
    nonisolated static let redirect = "vane://oauth/github"
    nonisolated static let redirectHost = "oauth"
    nonisolated static let redirectPath = "/github"
    /// `repo`, because a pull request in a private repository is still a pull request the
    /// folder is meant to hold, and GitHub has no narrower scope that can search for one.
    nonisolated static let scope = "repo"

    nonisolated static let authorizeURL = "https://github.com/login/oauth/authorize"
    nonisolated static let tokenURL = "https://github.com/login/oauth/access_token"

    /// The page the user is sent to. `state` is the one-shot value the reply must carry
    /// back; anything else arriving at the redirect is not this sign-in.
    nonisolated static func authorize(state: String, verifier: String) -> URL? {
        var c = URLComponents(string: authorizeURL)
        c?.queryItems = [URLQueryItem(name: "client_id", value: clientID),
                         URLQueryItem(name: "redirect_uri", value: redirect),
                         URLQueryItem(name: "scope", value: scope),
                         URLQueryItem(name: "state", value: state),
                         URLQueryItem(name: "code_challenge_method", value: "S256"),
                         URLQueryItem(name: "code_challenge", value: challenge(verifier))]
        return c?.url
    }

    /// ponytail: a UUID. It has to be unguessable and used once, which is the whole of what
    /// `state` is for, and `SecRandomCopyBytes` for 122 bits Foundation already generates
    /// from the same place is ceremony.
    nonisolated static func newState() -> String { UUID().uuidString }

    nonisolated static func newVerifier() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func challenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// What came back at the redirect.
    enum Redirect: Equatable, Sendable {
        /// The code to trade for a token, with the state that proves it is ours.
        case code(String)
        /// The user said no on GitHub's page, or GitHub refused for its own reason.
        case denied
        /// Our redirect, with the wrong `state` or none at all: a page trying to hand this
        /// browser somebody else's sign-in. Nothing is traded and nothing is stored.
        case mismatched
        /// Not this handshake at all — another `vane:` url, or another scheme entirely.
        case notOurs
    }

    /// Whether a url is the one this flow answers to. Host and path both, so `vane://other`
    /// is somebody else's business.
    nonisolated static func isRedirect(_ url: URL) -> Bool {
        url.scheme?.lowercased() == ExternalApps.ownScheme
            && url.host?.lowercased() == redirectHost
            && url.path == redirectPath
    }

    /// The redirect, read. `expecting` is the state the sign-in now in flight went out with,
    /// or nil when there is no sign-in in flight — in which case a redirect turning up is
    /// exactly the thing `state` exists to refuse.
    nonisolated static func read(_ url: URL, expecting: String?) -> Redirect {
        guard isRedirect(url) else { return .notOurs }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        // The state first, refusal and all. `?error=` needs no code and no secret to write,
        // so honouring one before the state is checked would let any page put "Vane was not
        // allowed to connect to GitHub." in front of the user — and, worse, spend the
        // sign-in the user is in the middle of. A denial is only the user's answer when it
        // comes back carrying the state the sign-in went out with.
        guard let expecting, value("state") == expecting else { return .mismatched }
        if value("error") != nil { return .denied }
        guard let code = value("code") else { return .mismatched }
        return .code(code)
    }

    /// The exchange: code in, token out. A form post, because that is what GitHub's endpoint
    /// takes; `Accept: application/json` is what stops it answering in form encoding.
    nonisolated static func body(code: String, secret: String, verifier: String) -> String {
        var c = URLComponents()
        c.queryItems = [URLQueryItem(name: "client_id", value: clientID),
                        URLQueryItem(name: "client_secret", value: secret),
                        URLQueryItem(name: "code", value: code),
                        URLQueryItem(name: "redirect_uri", value: redirect),
                        URLQueryItem(name: "code_verifier", value: verifier)]
        return c.percentEncodedQuery ?? ""
    }

    nonisolated static func exchange(code: String, secret: String, verifier: String) -> URLRequest? {
        guard let url = URL(string: tokenURL) else { return nil }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.setValue("Vane", forHTTPHeaderField: "User-Agent")
        r.httpBody = Data(body(code: code, secret: secret, verifier: verifier).utf8)
        r.timeoutInterval = 15
        return r
    }

    private struct Grant: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresIn: Double?
        let refreshTokenExpiresIn: Double?
        let error: String?
    }

    nonisolated static func grant(_ data: Data, now: Date = .now) -> GitHubCredential? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(Grant.self, from: data), reply.error == nil,
              let access = reply.accessToken, !access.isEmpty else { return nil }
        let refresh = reply.refreshToken.flatMap { $0.isEmpty ? nil : $0 }
        if (reply.expiresIn != nil || reply.refreshTokenExpiresIn != nil) && refresh == nil { return nil }
        for duration in [reply.expiresIn, reply.refreshTokenExpiresIn].compactMap({ $0 }) {
            guard duration.isFinite && duration > 0 else { return nil }
        }
        return GitHubCredential(accessToken: access, refreshToken: refresh,
                                expiresAt: reply.expiresIn.map { now.addingTimeInterval($0) },
                                refreshExpiresAt: reply.refreshTokenExpiresIn.map { now.addingTimeInterval($0) })
    }

    /// A refresh consumes the previous pair. An incomplete rotation must never be saved
    /// as a supposedly non-expiring token; initial non-expiring sign-ins stay compatible.
    nonisolated static func refreshedGrant(_ data: Data, now: Date = .now) -> GitHubCredential? {
        guard let next = grant(data, now: now), next.refreshToken != nil,
              next.expiresAt != nil, next.refreshExpiresAt != nil else { return nil }
        return next
    }

    nonisolated static func token(_ data: Data) -> String? { grant(data)?.accessToken }

    nonisolated static func refresh(refreshToken: String, secret: String) -> URLRequest? {
        guard var request = exchange(code: "", secret: secret, verifier: "") else { return nil }
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "client_id", value: clientID),
                                 URLQueryItem(name: "client_secret", value: secret),
                                 URLQueryItem(name: "grant_type", value: "refresh_token"),
                                 URLQueryItem(name: "refresh_token", value: refreshToken)]
        // Query encoding leaves '+' alone, but form decoding interprets it as a space.
        request.httpBody = Data((components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        return request
    }

}

// MARK: - The live part

/// One per profile: the token, the clock, and what each live folder last came back with.
///
/// Signing in is GitHub's OAuth web flow — Arc asks for no token and neither does this. See
/// `GitHubOAuth` for the handshake and `OAuthSecret` for the one piece of it that only a
/// release build carries. A build without that secret keeps the old path, a personal access
/// token pasted into the sheet, because a source checkout has to be able to sign in too;
/// `route` is the whole of that decision.
///
/// Either way the token ends up in the same place — an Internet password for api.github.com,
/// through `Passwords` — so it is revocable from Settings ▸ Passwords whichever way it
/// arrived, and nothing below this line knows which way that was.
@MainActor package final class LiveFolders: ObservableObject {

    /// How often a folder refreshes on its own, and the floor under every other trigger.
    /// GitHub's search allowance is 30 requests a minute for a token; five minutes a folder
    /// is nowhere near it, and a minute's floor keeps a bad afternoon from getting there.
    nonisolated static let interval: TimeInterval = 300
    nonisolated static let minimum: TimeInterval = 60

    /// Arc's live folder, which is the only one there is: what it is called and what it
    /// holds. `involved` is the sentence the callout says — "pull requests from you and
    /// your team" is yours and the ones they want you on — and every repository, because
    /// narrowing to one is a thing you discover you want later, in "Edit Live Folder…",
    /// not a question to be asked first.
    nonisolated static let pullRequests = "Pull Requests"
    package nonisolated static let defaultQuery = GitHubQuery(filter: .involved, repo: nil)

    private static var byProfile: [UUID: LiveFolders] = [:]

    static func shared(for profileID: UUID) -> LiveFolders {
        if let there = byProfile[profileID] { return there }
        let made = LiveFolders(profileID: profileID)
        byProfile[profileID] = made
        return made
    }

    /// The profile's instance if it has one, and nothing if it has not. For the paths that
    /// only ever tell an existing flow something — closing a tab, say — where `shared` would
    /// make a live folders instance, timer and all, for every profile that never asked.
    static func existing(for profileID: UUID) -> LiveFolders? { byProfile[profileID] }

    /// The profile's last window has gone: the timer and the activation observer go with it,
    /// or they outlive every window and keep asking GitHub about folders nobody can see.
    /// Called from `windowWillClose`.
    /// The same windows `stores()` counts: a private window and a Little Vane draw no live
    /// folder, so one of them left open is not a reason to keep asking GitHub about them.
    static func forget(_ profileID: UUID) {
        guard !TabStore.all.contains(where: {
            $0.profileID == profileID && !$0.isPrivate && !$0.isLittle
        }) else { return }
        byProfile[profileID]?.stop()
        byProfile[profileID] = nil
    }

    let profileID: UUID

    /// Per-folder metadata, scoped to rows owned by that live folder.
    @Published private(set) var rows: [UUID: [String: GitHub.Row]] = [:]
    /// Goodbye-cycle membership is separate from GitHub's actual PR state.
    private var departures: [UUID: Set<String>] = [:]
    /// Refresh answers waiting out a fold/unfold, by generation. See `receive`.
    private var held: [UUID: Int] = [:]
    /// Never resets, so a cleared folder can't hand an old generation out again.
    private var holds = 0
    /// Folders whose last refresh failed. The mark wears `Look.warning` until one succeeds.
    @Published private(set) var failing: Set<UUID> = []

    private var last: [UUID: Date] = [:]
    private var busy: Set<UUID> = []
    /// Whether the profile has already been told the token is missing. One toast, not one
    /// every five minutes.
    private var saidSignedOut = false
    private var timer: Timer?
    private var active: NSObjectProtocol?

    private let readCredential: () -> Passwords.CredentialRead
    private let readCredentialAsync: (@Sendable () async -> Passwords.CredentialRead)?
    private var pendingCredentialRead: (id: UUID, version: Int, task: Task<Passwords.CredentialRead, Never>)?
    private let deleteCredential: (String) -> Bool
    private let storeCredential: (String, String) -> Bool
    private let systemStoreCredential: Bool
    private let systemDeleteCredential: Bool
    private let credentialAccess: IntegrationTokens.Access
    private let integrationTokens: IntegrationTokens
    private let fetchPullRequests: (GitHubQuery, String) async -> Result<[GitHub.PR], GitHub.Trouble>
    private let renewal: GitHubTokenRenewal
    private var credentialVersion = 0
    private var signingOut = false

    init(profileID: UUID,
         readCredential: (() -> Passwords.CredentialRead)? = nil,
         readCredentialAsync: (@Sendable () async -> Passwords.CredentialRead)? = nil,
         deleteCredential: ((String) -> Bool)? = nil,
         storeCredential: ((String, String) -> Bool)? = nil,
         credentialAccess: IntegrationTokens.Access = .init(),
         oauthSecret: (() -> String?)? = nil,
         sendRefresh: GitHubTokenRenewal.Send? = nil,
         fetchPullRequests: ((GitHubQuery, String) async -> Result<[GitHub.PR], GitHub.Trouble>)? = nil) {
        self.profileID = profileID
        self.systemStoreCredential = storeCredential == nil
        self.systemDeleteCredential = deleteCredential == nil
        self.credentialAccess = credentialAccess
        let tokens = IntegrationTokens(profileID: profileID)
        self.integrationTokens = tokens
        let read = readCredential ?? { tokens.read() }
        let write = storeCredential ?? { login, value in
            tokens.save(account: login, password: value)
        }
        self.readCredential = read
        if let readCredentialAsync {
            self.readCredentialAsync = readCredentialAsync
        } else if readCredential == nil {
            self.readCredentialAsync = {
                (try? await Passwords.perform { tokens.read() }) ?? .unavailable(errSecNotAvailable)
            }
        } else {
            // Existing offline fixtures can keep their synchronous in-memory reader.
            self.readCredentialAsync = nil
        }
        self.storeCredential = write
        self.fetchPullRequests = fetchPullRequests ?? { await LiveFolders.fetch($0, token: $1) }
        self.renewal = GitHubTokenRenewal(
            lockURL: Store.directory.appendingPathComponent("github-refresh-" + profileID.uuidString + ".lock"),
            read: read, write: write, secret: oauthSecret ?? { OAuthSecret.github }, send: sendRefresh,
            readAsync: readCredential == nil ? {
                (try? await Passwords.perform { tokens.read() })
                    ?? .unavailable(errSecNotAvailable)
            } : nil,
            commit: storeCredential == nil ? { previous, next in
                guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else { return false }
                return (try? await Passwords.perform {
                    // Settings may edit/delete the token while the network request or
                    // worker admission waits. Check and replace in the same lane turn.
                    guard case let .found(account, value) = tokens.read(),
                          account == previous.login, GitHubCredential.restore(value) == previous.credential else { return false }
                    return tokens.save(account: next.login, password: next.credential.stored)
                }) ?? false
            } : nil)
        self.deleteCredential = deleteCredential ?? { account in
            tokens.delete(account: account)
        }
    }

    // MARK: Signing in

    /// The token, read from the keychain once and kept for the life of the process.
    ///
    /// Not read per refresh: integration-token lookup reads Keychain plaintext,
    /// which is the one keychain call that can put a panel up, and doing it on the main
    /// actor every five minutes is a hitch waiting for a slow keychain. `signOut` and a
    /// fresh sign-in are the only things that change it, and both go through here.
    private var credential = LiveCredentialCache()
    @Published private(set) var needsReconnect = false

    var signIn: (login: String, token: String)? {
        guard !signingOut else { return nil }
        let saved = credential.read(readCredential)
        if needsReconnect != credential.needsReconnect { needsReconnect = credential.needsReconnect }
        return saved
    }

    /// Retaining a rejected token must not trap the sheet in its signed-in editor.
    var connectedLogin: String? {
        let saved = signIn
        return needsReconnect ? nil : saved?.login
    }

    /// Automatic refresh must never synchronously join the shared Keychain lane:
    /// another request there can be waiting for user interaction. Concurrent focus,
    /// timer and disclosure requests share one cold read without caching failures.
    func signInAsync() async throws -> (login: String, token: String)? {
        guard !signingOut else { throw CancellationError() }
        if let saved = credential.cached { return saved }
        guard let readCredentialAsync else { return signIn }
        let version = credentialVersion
        let pending: (id: UUID, version: Int, task: Task<Passwords.CredentialRead, Never>)
        if let existing = pendingCredentialRead, existing.version == version { pending = existing }
        else {
            pendingCredentialRead?.task.cancel()
            pending = (UUID(), version, Task { await readCredentialAsync() })
            pendingCredentialRead = pending
        }
        let result = await pending.task.value
        if pendingCredentialRead?.id == pending.id { pendingCredentialRead = nil }
        try Task.checkCancellation()
        guard !pending.task.isCancelled, credentialVersion == pending.version, !signingOut,
              ProfileManager.shared.profiles.contains(where: { $0.id == profileID }) else {
            throw CancellationError()
        }
        let saved = credential.read { result }
        if needsReconnect != credential.needsReconnect { needsReconnect = credential.needsReconnect }
        return saved
    }

    @discardableResult
    func save(login: String, token: String) -> Bool {
        // One token per profile: a second login would mean asking which one every folder
        // meant, and Arc asks once.
        guard let lock = try? GitHubRefreshLock.tryAcquire(renewal.lockURL) else {
            say("GitHub sign-in is updating. Try connecting again shortly.")
            return false
        }
        defer { withExtendedLifetime(lock) {} }
        let ok = storeCredential(login, token)
        if ok {
            credentialVersion += 1
            signingOut = false
            credential = LiveCredentialCache(login: login, token: token)
            needsReconnect = false
            NSLog("[vane] GitHub credential saved (profile %@, isolated data %d)",
                  profileID.uuidString, Store.overrideDirectory == nil ? 0 : 1)
            saidSignedOut = false
            failing.removeAll()          // a new token is a reason to try every folder again
        }
        return ok
    }

    /// Production sign-in persists on the shared Keychain lane; the synchronous entry
    /// remains for injected offline fixtures.
    @discardableResult
    func saveAsync(login: String, token: String) async -> Bool {
        guard let operation = Passwords.beginUIOperation() else { return false }
        defer { operation.finish() }
        guard systemStoreCredential else { return save(login: login, token: token) }
        guard ProfileManager.shared.profiles.contains(where: { $0.id == profileID }),
              let lock = try? GitHubRefreshLock.tryAcquire(renewal.lockURL) else { return false }
        defer { withExtendedLifetime(lock) {} }
        credentialVersion += 1
        let version = credentialVersion, profile = profileID, tokens = integrationTokens
        let ok = (try? await Passwords.perform { tokens.save(account: login, password: token) }) ?? false
        guard credentialVersion == version,
              ProfileManager.shared.profiles.contains(where: { $0.id == profile }) else { return false }
        if ok {
            signingOut = false
            credential = LiveCredentialCache(login: login, token: token)
            needsReconnect = false
            saidSignedOut = false
            failing.removeAll()
        }
        return ok
    }

    /// The token goes; the folders stay, holding whatever they last had, until a token is
    /// pasted again. Deleting the folders because a credential was withdrawn would be
    /// deleting the user's tabs.
    func signOut() {
        guard !AppLifecycle.shared.persistenceExitInProgress,
              let old = signIn, let operation = Passwords.beginUIOperation() else { return }
        credentialVersion += 1
        let version = credentialVersion
        let session = GitHubSignedIn(login: old.login,
            credential: credential.grant ?? GitHubCredential(accessToken: old.token))
        if let lock = try? GitHubRefreshLock.tryAcquire(renewal.lockURL) {
            if systemDeleteCredential {
                signingOut = true
                Task {
                    defer { operation.finish() }
                    await removeSystemCredential(session, holding: lock, version: version)
                }
            } else {
                defer { operation.finish() }
                removeCredential(old.login, holding: lock)
            }
            return
        }
        // A refresh is spending its one-use token. Complete sign-out once it releases the
        // lock, and hide the cached token immediately so late responses cannot revive it.
        signingOut = true
        needsReconnect = false
        Task {
            defer { operation.finish() }
            guard let lock = try? await GitHubRefreshLock.acquire(renewal.lockURL) else {
                if credentialVersion == version {
                    signingOut = false
                    say("Vane couldn’t remove your GitHub sign-in. Try signing out again.")
                }
                return
            }
            guard credentialVersion == version else { return }
            if systemDeleteCredential {
                await removeSystemCredential(session, holding: lock, version: version)
            } else { removeCredential(old.login, holding: lock) }
        }
    }

    private func removeSystemCredential(_ session: GitHubSignedIn, holding lock: GitHubRefreshLock, version: Int) async {
        defer { withExtendedLifetime(lock) {} }
        let profile = profileID, access = credentialAccess
        // Resolve this only after taking the refresh lock: a rotation that finished
        // while sign-out waited is still the session the user asked to remove.
        let authorized = renewal.signOutFingerprints(for: session)
        let removed = (try? await Passwords.perform {
            guard case let .found(account, value) = access.read(profile),
                  account == session.login, let credential = GitHubCredential.restore(value),
                  authorized.contains(GitHubSignedIn(login: account, credential: credential).fingerprint) else { return false }
            return access.delete(account, profile)
        }) ?? false
        guard credentialVersion == version else { return }
        if !removed { say("Vane couldn’t remove your GitHub sign-in. Try signing out again.") }
        signingOut = false
        credential = LiveCredentialCache()
        needsReconnect = false
    }

    private func removeCredential(_ login: String, holding lock: GitHubRefreshLock) {
        defer { withExtendedLifetime(lock) {} }
        NSLog("[vane] GitHub sign-out requested (profile %@)", profileID.uuidString)
        if !deleteCredential(login) {
            NSLog("[vane] GitHub credential could not be deleted from Keychain")
            say("Vane couldn’t remove your GitHub sign-in. Try signing out again.")
        }
        signingOut = false
        credential = LiveCredentialCache()
        needsReconnect = false
    }

    /// Test a pasted token by asking GitHub who it belongs to. The login is the greeting in
    /// the sheet, and a token that cannot answer this is one no folder would ever fill.
    static func identify(token: String) async -> Result<String, GitHub.Trouble> {
        guard let url = URL(string: GitHub.api + "/user") else { return .failure(.offline) }
        let answer = await ask(url, token: token) { GitHub.login($0).map { [$0] } }
        return answer.flatMap { $0.first.map { .success($0) } ?? .failure(.unauthorised) }
    }

    // MARK: The web flow

    /// What "New Live Folder…" does, given what this build and this profile have. Pure, so
    /// the one branch that decides whether the user is ever shown a token field at all can
    /// be proved without a keychain and without a client secret.
    enum Route: Equatable, Sendable {
        /// Signed in already: Arc makes the folder there and then, no sheet.
        case create
        /// A release build with the secret compiled in: send them to GitHub in a tab.
        case connect
        /// A source checkout: the sheet, and the personal access token it has always taken.
        case sheet
    }

    nonisolated static func route(signedIn: Bool, hasSecret: Bool) -> Route {
        if signedIn { return .create }
        return hasSecret ? .connect : .sheet
    }

    /// The sign-in now in flight: the `state` it went out with, whether the folder is to be
    /// made when it comes back, and the tab GitHub's consent page was opened in. One at a
    /// time — a second "New Live Folder…" while the consent page is still up shows the user
    /// that page again rather than starting another sign-in behind it.
    private var pending: (state: String, verifier: String, thenCreate: Bool, tab: Tab.ID)?

    /// The tab the consent page is on.
    private var authTab: Tab.ID? { pending?.tab }

    /// Whether a `vane:` navigation is the one this flow is waiting for. The redirect is
    /// only ever the main frame of the tab the consent page was opened in: an iframe on any
    /// page in the world can set `location = "vane://oauth/github?error=x"`, and one that
    /// did would otherwise cancel a sign-in the user is in the middle of somewhere else.
    /// Everything else is cancelled and dropped — no toast, no closed tab, no `pending`
    /// cleared, and so nothing a page can learn from.
    nonisolated static func accepts(tabID: Tab.ID, pending: Tab.ID?, isMainFrame: Bool) -> Bool {
        isMainFrame && pending != nil && tabID == pending
    }

    /// What "New Live Folder…" does about a sign-in that is already in flight.
    enum Consent: Equatable, Sendable {
        /// Nothing in flight: open GitHub's consent page in a new tab.
        case open
        /// One is up already: show the user the tab it is on, rather than a second consent
        /// page and a second `state` that quietly voids the first.
        case show(Tab.ID)
    }

    nonisolated static func consent(pending: Tab.ID?, open tabs: [Tab.ID]) -> Consent {
        if let pending, tabs.contains(pending) { return .show(pending) }
        return .open
    }

    /// Open GitHub's consent page in a tab of this window. Nothing is stored yet; the tab is
    /// closed and the token saved when `finish` reads the redirect out of it.
    func connect(in store: TabStore, thenCreate: Bool) {
        if case .show(let id) = LiveFolders.consent(pending: authTab,
                                                    open: TabStore.all.flatMap { $0.tabs.map(\.id) }) {
            if let owner = TabStore.all.first(where: { $0.tabs.contains { $0.id == id } }) {
                owner.current = id
                // Selecting it is not enough when the consent page is up in another window:
                // raise that window too, or the user is told nothing happened.
                owner.window?.makeKeyAndOrderFront(nil)
            }
            return
        }
        let state = GitHubOAuth.newState(), verifier = GitHubOAuth.newVerifier()
        guard let url = GitHubOAuth.authorize(state: state, verifier: verifier) else { return }
        // `newBlankTab` rather than `newTab`, for the tab itself: the redirect is only
        // honoured when it arrives in this one, so the flow has to know which it is.
        let tab = store.newBlankTab()
        tab.go(url)
        pending = (state: state, verifier: verifier, thenCreate: thenCreate, tab: tab.id)
    }

    /// The consent tab, closed by hand: there is no sign-in in flight any more, so the next
    /// "New Live Folder…" starts a fresh one instead of pointing at a tab that has gone.
    func forget(authTab id: Tab.ID) {
        if pending?.tab == id { pending = nil }
    }

    /// The redirect, caught in `decidePolicyFor` before WebKit or macOS could see it. `tab`
    /// is the tab it arrived in — the one the consent page is on, which goes as soon as the
    /// answer is read, so the sign-in leaves nothing behind either way.
    ///
    /// Called for every `vane:` navigation in every tab, and answers only the one it is
    /// waiting for: the main frame of the tab `connect` opened. See `accepts` — an ad frame
    /// three tabs away redirecting to `vane://oauth/github?error=x` does nothing at all.
    func finish(redirect url: URL, in tab: Tab, isMainFrame: Bool) {
        guard LiveFolders.accepts(tabID: tab.id, pending: authTab,
                                  isMainFrame: isMainFrame) else { return }
        let answer = GitHubOAuth.read(url, expecting: pending?.state)
        guard answer != .notOurs else { return }
        let store = TabStore.all.first { $0.tabs.contains { $0 === tab } }
        let thenCreate = pending?.thenCreate ?? false
        let verifier = pending?.verifier
        pending = nil
        store?.close(tab.id)
        switch answer {
        case .code(let code):
            if let verifier { Task { await exchange(code, verifier: verifier, in: store, thenCreate: thenCreate) } }
        case .denied:
            say("Vane was not allowed to connect to GitHub.")
        // One toast, and deliberately the same shape as the denial: from here a state that
        // does not match and a sign-in nobody started are the same event.
        case .mismatched:
            say("That GitHub sign-in did not come back the way it left. Nothing was connected.")
        case .notOurs:
            break
        }
    }

    /// Code → token → login → keychain, and then the folder the click asked for.
    private func exchange(_ code: String, verifier: String, in store: TabStore?, thenCreate: Bool) async {
        guard let secret = OAuthSecret.github,
              let request = GitHubOAuth.exchange(code: code, secret: secret, verifier: verifier) else { return }
        let session = URLSession(configuration: .ephemeral, delegate: GitHub.Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // GitHub answers 200 with `{"error": …}` for a code that has been used or has
        // expired, so the body is what says whether this worked, not the status.
        guard let data = try? await session.data(for: request).0,
              let grant = GitHubOAuth.grant(data) else {
            say("GitHub would not finish the sign-in. Try New Live Folder again.")
            return
        }
        guard case .success(let who) = await LiveFolders.identify(token: grant.accessToken) else {
            say("GitHub signed Vane in, but would not say who to. Nothing was stored.")
            return
        }
        guard await saveAsync(login: who, token: grant.stored) else {
            say("The keychain would not store the GitHub token.")
            return
        }
        if thenCreate, let store {
            store.newPullRequestsFolder()
        } else {
            say("Connected to GitHub as \(who).")
        }
    }

    // MARK: Fetching

    /// One request, one answer: the body decoded by `shape`, or why not. Ephemeral, like
    /// every other request Vane makes on the user's behalf that is not a page load — the
    /// token is the credential, and a cookie jar shared with github.com is not wanted.
    private static func ask<T>(_ url: URL, token: String,
                               shape: @Sendable (Data) -> [T]?) async -> Result<[T], GitHub.Trouble> {
        await send(url, token: token, shape: shape).answer
    }

    /// `ask`, plus the next page the reply links to.
    private static func send<T>(_ url: URL, token: String,
                                shape: @Sendable (Data) -> [T]?) async -> (answer: Result<[T], GitHub.Trouble>, next: URL?) {
        // Until the time GitHub named, asking again only spends the next allowance.
        if rateLimited(token, at: .now) { return (.failure(.rateLimited), nil) }
        let session = URLSession(configuration: .ephemeral, delegate: GitHub.Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, reply) = try await session.data(for: GitHub.request(url, token: token))
            let http = reply as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
            if status == 401 {
                // Metadata only: never log the Authorization header, token, URL or body.
                let requestID = http?.value(forHTTPHeaderField: "X-GitHub-Request-Id") ?? "unavailable"
                NSLog("[vane] GitHub authentication response: status %d; request ID %@",
                      status, String(requestID.prefix(100)))
            }
            let remaining = http?.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
            if let trouble = GitHub.trouble(status: status, remaining: remaining,
                                           retryAfter: retryAfter, message: message) {
                if trouble == .rateLimited {
                    let resume = GitHub.rateLimitResume(retryAfter: retryAfter,
                        reset: http?.value(forHTTPHeaderField: "X-RateLimit-Reset"),
                        remaining: remaining, now: .now)
                    rateLimitedUntil[token] = max(rateLimitedUntil[token] ?? resume, resume)
                }
                return (.failure(trouble), nil)
            }
            guard let out = shape(data) else { return (.failure(.refused(status)), nil) }
            return (.success(out), GitHub.nextPage(http?.value(forHTTPHeaderField: "Link")))
        } catch {
            return (.failure(.offline), nil)
        }
    }

    /// GitHub's limits belong to the account, not to a folder or a window, so one
    /// rate-limited reply holds every request made with that account's token until then.
    /// Keyed by token: another profile signed in to another account keeps going.
    private static var rateLimitedUntil: [String: Date] = [:]

    static func rateLimited(_ token: String, at now: Date) -> Bool { rateLimitedUntil[token].map { $0 > now } ?? false }

    static func fetch(_ q: GitHubQuery, token: String) async -> Result<[GitHub.PR], GitHub.Trouble> {
        guard var url = GitHub.search(q) else { return .failure(.offline) }
        var prs: [GitHub.PR] = [], seen = Set<String>()
        for page in 1...GitHub.maximumPages {
            let reply = await send(url, token: token, shape: GitHub.decode)
            // Any page failing fails the answer, rate limit included: half a folder would
            // read as the other half merged.
            guard case .success(let found) = reply.answer else { return reply.answer }
            // Results can shift between pages; a pull request is one row however often it comes.
            prs += found.filter { seen.insert($0.url).inserted }
            guard page < GitHub.maximumPages, let next = reply.next else { break }
            url = next
        }
        return .success(prs)
    }

    // MARK: The clock

    /// Started when a window opens. It ticks whether or not the profile has a live folder —
    /// the tick is a walk over the pinned rows, and arming it only when one exists would
    /// mean disarming it when the last one is deleted, in every window.
    func begin() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: LiveFolders.interval, repeats: true) { _ in
            MainActor.assumeIsolated { self.refreshAll() }
        }
        timer?.tolerance = LiveFolders.interval / 10
        // Coming back to the window is the moment a stale folder is most obviously stale.
        active = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.refreshAll() }
            }
        refreshAll()
    }

    private func stop() {
        pendingCredentialRead?.task.cancel()
        pendingCredentialRead = nil
        timer?.invalidate()
        timer = nil
        if let active { NotificationCenter.default.removeObserver(active) }
        active = nil
    }

    /// A folder was unfolded: Arc refreshes what you are about to look at.
    func expanded(_ folder: UUID) {
        guard let q = live()[folder] else { return }
        requestRefresh([folder: q])
    }

    /// "Refresh Now" — the one trigger that ignores the floor, because the user asked.
    func refreshNow(_ folder: UUID) {
        guard let q = live()[folder] else { return }
        requestRefresh([folder: q], force: true)
    }

    func refreshAll() {
        requestRefresh(live())
    }

    private func requestRefresh(_ requested: [UUID: GitHubQuery], force: Bool = false) {
        guard !requested.isEmpty, !signingOut else { return }
        if let saved = credential.cached {
            for (id, query) in requested { refresh(id, query: query, token: saved.token, force: force) }
        } else if readCredentialAsync == nil {
            let token = signIn?.token
            for (id, query) in requested { refresh(id, query: query, token: token, force: force) }
        } else {
            Task { [weak self] in
                guard let self else { return }
                let saved: (login: String, token: String)?
                do { saved = try await signInAsync() } catch { return }
                // The folder may have been deleted/reconfigured while Keychain waited.
                let current = live()
                for (id, query) in requested where current[id] == query {
                    refresh(id, query: query, token: saved?.token, force: force)
                }
            }
        }
    }

    /// A folder has been deleted, or has stopped being live. Its metadata goes with it — this is
    /// the *only* thing that drops them, because it is the only event that means the folder
    /// is not coming back. `live()` sees only the Spaces the open windows are holding, so a
    /// folder in a Space no window has been in is missing from it, and pruning against that
    /// used to throw away a goodbye every time the user walked out of a Space and back.
    /// Called from `deleteFolder`.
    func forget(folder: UUID) {
        rows[folder] = nil
        departures[folder] = nil
        failing.remove(folder)
        last[folder] = nil
    }

    /// Every live folder this profile's windows are showing, deduplicated: two windows on
    /// the same Space draw the same folder, and it is refreshed once for both.
    ///
    /// ponytail: `pins`, not `everyPins` — a live folder in a Space the window is keeping
    /// alive behind this one stops refreshing until it is swiped back to, and then refreshes
    /// at once because its clock is five minutes stale. Widening this alone would only burn
    /// the rate limit: `apply` adds and removes real rows through `applyLive`, which is the
    /// strip and `savePins`, so the answer for a stashed folder would be fetched and thrown
    /// away. Doing it properly means teaching the apply to edit a `Stash`, which is a good
    /// deal more than a wider query.
    private func live() -> [UUID: GitHubQuery] {
        var out: [UUID: GitHubQuery] = [:]
        for store in stores() {
            for entry in store.pins.entries {
                guard let folder = entry.folder, case .github(let q)? = folder.live else { continue }
                out[folder.id] = q
            }
        }
        return out
    }

    private func stores() -> [TabStore] {
        TabStore.all.filter { $0.profileID == profileID && !$0.isPrivate && !$0.isLittle }
    }

    /// Say it in a window of *this* profile. `Windows.current` is whatever is in front, which
    /// on a second profile's window is the wrong sidebar to slide a toast up in.
    private func say(_ text: String) {
        Toasts.show(text, in: stores().first { $0.window?.isKeyWindow == true } ?? stores().last)
    }

    private func refresh(_ folder: UUID, query: GitHubQuery, token: String?, force: Bool = false) {
        // A rate limit holds Refresh Now too: GitHub would only refuse it, and a refused
        // request can push the reset further out. Say when, rather than nothing.
        if let token, let until = Self.rateLimitedUntil[token], until > .now {
            if force {
                say("GitHub is rate-limiting Vane. Refresh again after \(until.formatted(date: .omitted, time: .shortened)).")
            }
            return
        }
        guard !busy.contains(folder),
              force || GitHub.due(last: last[folder], now: .now, every: LiveFolders.minimum)
        else { return }
        // Signed out: the folders keep their rows, and the reason is said once rather than
        // every five minutes for the rest of the session.
        guard let token else {
            failing.insert(folder)
            if !saidSignedOut {
                saidSignedOut = true
                if let status = credential.unavailableStatus {
                    NSLog("[vane] GitHub credential could not be read from Keychain (status %d)", status)
                    say("Vane couldn’t read your GitHub sign-in from Keychain. Unlock Keychain or allow Vane access, then refresh the folder.")
                } else {
                    NSLog("[vane] GitHub credential missing (profile %@, isolated data %d)",
                          profileID.uuidString, Store.overrideDirectory == nil ? 0 : 1)
                    say("Vane is signed out of GitHub. Edit Live Folder to sign in again.")
                }
            }
            return
        }
        saidSignedOut = false
        busy.insert(folder)
        last[folder] = .now
        let version = credentialVersion
        Task {
            let response = await fetchAuthorized(query, token: token)
            let requestedToken = response.token
            let answer = response.answer
            defer { busy.remove(folder) }
            // A late result must not re-enter Keychain after sign-out or replacement.
            guard credentialVersion == version, !signingOut else { return }
            var details: [String: GitHub.Row] = [:]
            if case .success(let prs) = answer, credential.cached?.token == requestedToken {
                let found = Set(prs.map(\.url))
                let have = Set(stores().flatMap { store -> [String] in
                    guard let record = store.pins.folder(folder) else { return [] }
                    return GitHub.mine(store.pins.children(of: folder).compactMap(store.rowURL),
                                       owned: record.owned ?? [])
                })
                let missing = GitHub.detailRows(have: have, found: found, previous: rows[folder] ?? [:])
                // Resolve departures concurrently; a failed lookup preserves the previous
                // metadata without claiming that disappearance proves a merge.
                let detailToken = requestedToken
                details = await withTaskGroup(of: (String, GitHub.Row?).self) { group in
                    var result: [String: GitHub.Row] = [:]
                    for (index, row) in missing.enumerated() {
                        // At most four detail requests in flight per folder.
                        if index >= 4, let (finished, value) = await group.next() {
                            result[finished] = value
                        }
                        group.addTask {
                            guard let url = GitHub.detailURL(row),
                                  case .success(let values) = await Self.ask(url, token: detailToken, shape: {
                                      GitHub.detail($0).map { [$0] }
                                  }) else { return (row, nil) }
                            return (row, values.first)
                        }
                    }
                    for await (row, value) in group { result[row] = value }
                    return result
                }
                guard live()[folder] == query else { return }
            }
            guard credentialVersion == version, !signingOut else { return }
            receive(answer, for: folder, token: requestedToken, details: details)
        }
    }

    /// Renew before expiry; a rejection also allows one renewal/replacement and retry.
    /// Keeping this path testable verifies the same token selection used by folder refresh.
    func fetchAuthorized(_ query: GitHubQuery, token: String) async
        -> (answer: Result<[GitHub.PR], GitHub.Trouble>, token: String) {
        var requested = token
        if credential.grant?.needsRenewal(at: .now) == true {
            switch await renewedToken(after: requested, force: false) {
            case .success(let next): requested = next
            case .failure(let trouble): return (.failure(trouble), requested)
            }
        }
        var answer = await fetchPullRequests(query, requested)
        if case .failure(.unauthorised) = answer {
            switch await renewedToken(after: requested, force: true) {
            case .success(let next) where next != requested:
                requested = next
                answer = await fetchPullRequests(query, requested)
            case .failure(let trouble): answer = .failure(trouble)
            default: break
            }
        }
        return (answer, requested)
    }

    private func renewedToken(after token: String, force: Bool) async -> Result<String, GitHub.Trouble> {
        let version = credentialVersion
        let answer = await renewal.token(after: token, force: force)
        guard credentialVersion == version else {
            guard !signingOut else { return .failure(.offline) }
            return credential.cached.map { .success($0.token) } ?? .failure(.offline)
        }
        return answer.map { session in
            credential = LiveCredentialCache(login: session.login, token: session.credential.stored)
            needsReconnect = false
            return session.token
        }
    }

    /// Apply a refresh response without treating it as permission to erase credentials.
    /// Keep retrying on the ordinary clock; a later success can recover a transient refusal.
    func receive(_ answer: Result<[GitHub.PR], GitHub.Trouble>, for folder: UUID, token: String,
                 details: [String: GitHub.Row] = [:]) {
        // A sign-in may have completed after the request (or its retry) started. Neither
        // an old failure nor an old account's successful result belongs to that sign-in.
        guard let current = signIn else { failing.insert(folder); return }
        guard current.token == token else { return }
        switch answer {
        case .failure(let trouble):
            credential.record(trouble: trouble, token: token)
            needsReconnect = credential.needsReconnect
            if failing.insert(folder).inserted { say(trouble.says) }
        case .success(let prs):
            // A folder mid fold/unfold: removing or reordering its rows (and relabelling
            // them Merged) now retargets the disclosure spring and the rows jump. Land the
            // same answer once it has settled; `receive` re-checks the sign-in then.
            let settles = stores().map(\.folderDisclosureSettles).max() ?? 0
            let wait = settles - ProcessInfo.processInfo.systemUptime
            // Only the newest waiting answer per folder lands; an older one re-deferred
            // behind it would otherwise overwrite it.
            if wait > 0 {
                holds &+= 1
                let generation = holds
                held[folder] = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, held[folder] == generation else { return }
                    held[folder] = nil
                    receive(answer, for: folder, token: token, details: details)
                }
                return
            }
            held[folder] = nil
            credential.record(trouble: nil, token: token)
            needsReconnect = credential.needsReconnect
            failing.remove(folder)
            apply(prs, to: folder, details: details)
        }
    }

    private func apply(_ prs: [GitHub.PR], to folder: UUID, details: [String: GitHub.Row]) {
        let found = prs.map(\.url)
        var mine = Set<String>()
        var hidden = Set<String>()
        var goodbyes = Set<String>()
        var showing = false
        for store in stores() where store.pins.folder(folder) != nil {
            SharedTabs.flush()
            showing = true
            let record = store.pins.folder(folder)
            let owned = record?.owned ?? []
            let have = GitHub.mine(store.pins.children(of: folder).compactMap(store.rowURL),
                                   owned: owned)
            // Finish the previous window's reconciliation before reading the shared rows.
            // A dismissed pull request stays out in every presentation of the Space, and a
            // refresh never creates a second identity for an existing row.
            let gone = GitHub.dismissed(previous: record?.dismissed ?? [], owned: owned,
                                        have: have, want: found)
            hidden.formUnion(gone)
            let want = found.filter { !gone.contains($0) }
            mine.formUnion(want)
            let closing = departures[folder] ?? []
            var plan = GitHub.plan(have: have, want: want, closing: closing)
            plan.titles = Dictionary(prs.map { ($0.url, $0.title) }, uniquingKeysWith: { a, _ in a })
            // A row still on its way out keeps its own url as its identity for one more
            // refresh, so the folder still owns it and still draws its goodbye. So does one
            // the apply held back because the user was looking at it — otherwise the folder
            // would disown the very row it still means to take, and nothing would ever
            // come for it again.
            for url in plan.closing + store.applyLive(plan, to: folder) {
                goodbyes.insert(url)
                mine.insert(url)
            }
        }
        // Not while the reply was in the air: a folder deleted, or told to stop keeping
        // itself filled, between the request and the answer must not be brought back to life
        // by a map entry — the metadata would outlive the folder and `forget(folder:)` would
        // already have run.
        guard showing else { return }
        // One list for the folder, whatever order the windows came in: hidden anywhere is
        // hidden for the folder. The metadata is one map for the whole folder and the record
        // is written into every window, so both take the union — sorted, so a refresh that
        // found nothing new writes nothing at all.
        let taken = hidden.sorted()
        rows[folder] = GitHub.presentation(prs.filter { !hidden.contains($0.url) },
                                          goodbyes: goodbyes, previous: rows[folder] ?? [:],
                                          details: details)
        departures[folder] = goodbyes
        // Written down with the folder, in every window showing it, because it is the one
        // thing a relaunch cannot guess. `applyLive` has already saved the shape around the
        // rows; this saves what the folder now claims as its own.
        //
        // Only when it has actually moved. The ordinary refresh finds exactly what the
        // folder already holds and has nothing to say, and rewriting the Space every five
        // minutes for a set that has not changed is a disk write — and a `Folder` that is
        // suddenly unequal, so every pinned row redraws — for nothing.
        let claimed = mine.sorted()
        for store in stores() {
            guard let had = store.pins.folder(folder),
                  (had.owned ?? []) != claimed || (had.dismissed ?? []) != taken
            else { continue }
            store.pins.edit(folder: folder) { $0.owned = claimed; $0.dismissed = taken }
            store.savePins()
        }
    }

    func row(of row: String, in folder: Folder) -> GitHub.Row? {
        guard let values = rows[folder.id],
              !GitHub.mine([row], owned: folder.owned ?? []).isEmpty else { return nil }
        return values[row] ?? values.first { GitHub.row(row, isFor: $0.key) }?.value
    }

    /// "Stop Keeping Filled": the folder becomes an ordinary one holding exactly the rows it
    /// has. Nothing is closed — the whole point is to keep the pages.
    ///
    /// In every window showing it, not just the one the menu was opened from. Each window
    /// holds its own copy of the Space's shape and each writes it back, so a second window
    /// left holding the live version would put `live` straight back on the next `savePins`
    /// — and the folder would quietly start filling itself again.
    /// `saying` is false where the caller has its own thing to announce — archiving a live
    /// folder's tabs is one action to the user, not two.
    func stopKeepingFilled(_ folder: UUID, saying: Bool = true) {
        var name: String?
        for store in stores() where store.pins.folder(folder) != nil {
            SharedTabs.flush()
            name = name ?? store.pins.folder(folder)?.name
            store.pins.edit(folder: folder) { $0.live = nil; $0.owned = nil; $0.dismissed = nil }
            store.savePins()
        }
        forget(folder: folder)
        if saying { axAnnounce("Stopped keeping \(name ?? "the folder") filled.") }
    }
}

// MARK: - The store's side

extension TabStore {
    /// The page a pinned row stands for, by the row's id — the pull request it was pinned at,
    /// whatever it has been browsed to since (`Tab.pinnedURL`). nil for a row whose tab has
    /// gone.
    func rowURL(_ id: String) -> String? {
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
        axAnnounce("Pull request archived.")
    }

    /// "New Live Folder…", the whole of it. Arc has one kind of live folder and asks nothing
    /// about it: signed in, the folder is there on the click, holding the pull requests you
    /// and your team have between you. Signed out, the click is a sign-in — the consent page
    /// in a tab of this window — and the folder is made when that comes back.
    ///
    /// `sheet` is the way in for a build with no client secret compiled in: there is no
    /// consent page to send anyone to, so the old sheet asks for a personal access token
    /// instead. See `OAuthSecret` and `LiveFolders.route`.
    func askForLiveFolder(orShow sheet: () -> Void) {
        let live = LiveFolders.shared(for: profileID)
        switch LiveFolders.route(signedIn: live.connectedLogin != nil, hasSecret: OAuthSecret.github != nil) {
        case .create:  newPullRequestsFolder()
        case .connect: live.connect(in: self, thenCreate: true)
        case .sheet:   sheet()
        }
    }

    /// The one live folder there is, made: Arc's name, Arc's contents, every repository the
    /// account can see. "Edit Live Folder…" is where any of that is changed afterwards —
    /// which is the point of not asking first.
    @discardableResult
    func newPullRequestsFolder() -> Folder? {
        let made = newLiveFolder(named: LiveFolders.pullRequests,
                                 source: .github(LiveFolders.defaultQuery))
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
            LiveFolders.shared(for: profileID).refreshNow(made.id)
        }
        return made
    }

    /// "Edit Live Folder…": the name and the query, together, because changing the query
    /// without renaming the folder leaves a folder called "Review Requested" full of the
    /// pull requests you wrote.
    func editLiveFolder(_ id: UUID, named name: String, source: LiveSource) {
        pins.edit(folder: id) {
            // A different search is a different view, and what was hidden from the old one
            // has nothing to say about this one. A rename is not: the folder still shows the
            // same pull requests, minus the ones taken out of it.
            if $0.live != source { $0.dismissed = nil }
            $0.name = name
            $0.live = source
        }
        savePins()
        LiveFolders.shared(for: profileID).refreshNow(id)
    }

    /// "Show Hidden Again": every pull request taken out of this folder by hand comes back on
    /// the refresh this asks for. In every window showing the folder, for the reason
    /// `LiveFolders.stopKeepingFilled` does it in every window — each holds its own copy of
    /// the Space and each writes it back, so one left holding the old list would put it
    /// straight back on its next save. Private and Little windows are no part of it, for the
    /// reason `LiveFolders.stores()` leaves them out: they are not where this profile's
    /// Spaces live, and a live folder never refreshes in one.
    func showHiddenAgain(_ id: UUID) {
        for store in TabStore.all where store.profileID == profileID
            && !store.isPrivate && !store.isLittle && store.pins.folder(id) != nil {
            store.pins.edit(folder: id) { $0.dismissed = nil }
            store.savePins()
        }
        LiveFolders.shared(for: profileID).refreshNow(id)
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
    func applyLive(_ plan: GitHub.Plan, to folder: UUID) -> [String] {
        if sharingReady { SharedTabs.flush() }
        guard pins.folder(folder) != nil else { return [] }
        // A pull request renamed on GitHub renames its row, as Arc does — but only a parked
        // one: a loaded page has a title of its own, and the next refresh of that page is
        // GitHub's to retitle. Before the guard below, because a rename changes no rows.
        for id in pins.children(of: folder) {
            guard let url = rowURL(id), let title = plan.titles[url],
                  let tab = tabs.first(where: { $0.id.uuidString == id }),
                  tab.suspended, tab.title != title else { continue }
            tab.title = title
            // And the name frozen against that page, or the row would go on wearing the
            // title the pull request had when it was pinned: the frozen name sits above the
            // live one (`TidyTitles.pick`), which is the whole point of it everywhere else.
            if !tab.isPrivate, let home = URL(string: url) {
                TidyTitles.recordPinnedName(title, for: home, in: profileID)
            }
        }
        guard plan.changesRows || liveRows(in: folder, owning: plan) != plan.order else { return [] }
        var byURL: [String: Tab.ID] = [:]
        for id in pins.children(of: folder) {
            guard let url = rowURL(id), byURL[url] == nil,
                  let tab = tabs.first(where: { $0.id.uuidString == id }) else { continue }
            byURL[url] = tab.id
        }
        // The rows the user is looking at are left exactly where they are. Their pull
        // requests have gone, but taking a page out from under someone is not what "the
        // folder refreshed" should mean; the next refresh, once they have moved on, takes
        // them. Every pane of a split counts, not just the active one — the other panes are
        // every bit as much on screen. It is also the only way `current` could come into
        // this at all: nothing below writes it.
        let onScreen = Set([current].compactMap { $0 } + (activeSplit?.tabs ?? []))
        let (remove, held) = GitHub.removing(plan, showing: Set(onScreen.compactMap {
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
                    // this one by hand, so it stops being pinned first and then goes for real,
                    // which also puts it in Reopen Closed Tab.
                    move(id, to: .today)
                    close(id)
                    byURL[url] = nil
                }
            }
        }
        // Parked, and unfocused, and inside the Pinned run: see `newBlankTab(focus:as:)`.
        for url in plan.add.compactMap(URL.init(string:)) {
            let tab = newBlankTab(focus: false, as: .pinned)
            tab.park(url: url, Parked(title: plan.titles[url.absoluteString] ?? ""))
            byURL[url.absoluteString] = tab.id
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

    /// The folder's owned rows as they stand, for the "nothing to do" test. Takes the plan
    /// rather than asking `LiveFolders` again: the plan already names every row in question.
    private func liveRows(in folder: UUID, owning plan: GitHub.Plan) -> [String] {
        let named = Set(plan.order)
        return pins.children(of: folder).compactMap(rowURL).filter { named.contains($0) }
    }
}

/// Only successful reads are retained. Startup Keychain failures must be retried rather
/// than turning an intact on-disk credential into a process-long signed-out state.
struct LiveCredentialCache {
    private var hit: (login: String, token: String)?
    private(set) var grant: GitHubCredential?
    private var rejectedToken: String?
    var cached: (login: String, token: String)? { hit }
    var needsReconnect: Bool { rejectedToken != nil && rejectedToken == hit?.token }
    private(set) var unavailableStatus: OSStatus?

    package init(login: String? = nil, token: String? = nil) {
        if let login, let token, let saved = GitHubCredential.restore(token) {
            grant = saved
            hit = (login, saved.accessToken)
        }
    }

    mutating func read(_ load: () -> Passwords.CredentialRead) -> (login: String, token: String)? {
        if let hit { return hit }
        unavailableStatus = nil
        switch load() {
        case let .found(account, password):
            if let saved = GitHubCredential.restore(password) {
                grant = saved
                hit = (account, saved.accessToken)
            } else { unavailableStatus = errSecDecode }
        case .missing: break
        case let .unavailable(status): unavailableStatus = status
        }
        return hit
    }

    mutating func replacement(after rejected: String,
                              load: () -> Passwords.CredentialRead) -> (login: String, token: String)? {
        // Preserve a new sign-in that arrived while an old request was pending.
        if let hit, hit.token != rejected { return hit }
        hit = nil
        grant = nil
        guard let fresh = read(load), fresh.token != rejected else { return nil }
        return fresh
    }

    /// Only a response for the current credential changes its reconnect state. Saving a
    /// replacement creates a fresh cache; loading a different token also clears the state.
    mutating func record(trouble: GitHub.Trouble?, token: String) {
        guard hit?.token == token else { return }
        if trouble == .unauthorised { rejectedToken = token }
        else if trouble == nil { rejectedToken = nil }
    }

    package static func check() -> [(String, Bool)] {
        var cache = LiveCredentialCache()
        let denied = cache.read { .unavailable(-25308) }
        let recorded = cache.unavailableStatus == -25308
        let recovered = cache.read { .found(account: "fixture", password: "nonsecret-fixture") }
        var reread = false
        let cached = cache.read { reread = true; return .missing }
        var fresh = LiveCredentialCache()
        _ = fresh.read { .missing }
        let appeared = fresh.read { .found(account: "fixture", password: "nonsecret-fixture") }
        var old = LiveCredentialCache(login: "fixture", token: "old-fixture")
        let replaced = old.replacement(after: "old-fixture") { .found(account: "fixture", password: "new-fixture") }
        let unchanged = old.replacement(after: "new-fixture") { .found(account: "fixture", password: "new-fixture") }
        var pending = LiveCredentialCache(login: "fixture", token: "new-fixture")
        var touched = false
        let newer = pending.replacement(after: "old-fixture") { touched = true; return .missing }
        let unavailable = old.replacement(after: "new-fixture") { .unavailable(-25308) }
        return [
            ("401 retries once with a changed persisted token", replaced?.token == "new-fixture"),
            ("401 never retries the same rejected token", unchanged == nil),
            ("late 401 preserves a newer sign-in", newer?.token == "new-fixture" && !touched),
            ("401 with inaccessible keychain does not retry", unavailable == nil),
            ("inaccessible keychain remains distinct from signed out", denied == nil && recorded),
            ("GitHub sign-in recovers after transient startup keychain failure", recovered?.login == "fixture" && cache.unavailableStatus == nil),
            ("successful token avoids repeated plaintext keychain reads", !reread && cached?.token == "nonsecret-fixture"),
            ("missing startup credential is retried when it becomes available", appeared?.login == "fixture"),
        ]
    }
}

// MARK: - check

extension GitHub {
    /// The whole of the live folder that does not need a network: the query, the decode,
    /// the reconcile, the prefix match and the refresh floor.
    package nonisolated static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        // The query.
        assert("the default folder asks for every open pull request you are part of",
               terms(GitHubQuery()) == "is:pr is:open involves:@me")
        assert("each filter is one qualifier",
               GitHubQuery.Filter.allCases.map { terms(GitHubQuery(filter: $0)).split(separator: " ").last! }
                   == ["involves:@me", "review-requested:@me", "assignee:@me", "author:@me", "mentions:@me", "user:@me"])
        assert("a repository narrows it",
               terms(GitHubQuery(repo: "apple/swift")) == "is:pr is:open involves:@me repo:apple/swift")
        assert("the search url escapes the spaces rather than sending them",
               search(GitHubQuery())?.absoluteString
                   == "https://api.github.com/search/issues?q=is:pr%20is:open%20involves:@me&per_page=100")
        assert("…and per_page is the page size, not a guess",
               search(GitHubQuery())?.absoluteString.hasSuffix("per_page=\(perPage)") == true)
        assert("a folder holds up to two hundred pull requests", perPage * maximumPages == 200)

        // Paging.
        let pageTwo = "https://api.github.com/search/issues?q=is%3Apr&per_page=100&page=2"
        assert("the next page comes from the Link header",
               nextPage("<\(pageTwo)>; rel=\"next\", <https://api.github.com/search/issues?q=is%3Apr&per_page=100&page=5>; rel=\"last\"")?.absoluteString == pageTwo)
        assert("…in any position",
               nextPage("<https://api.github.com/search/issues?page=1>; rel=\"prev\", <\(pageTwo)>; rel=\"next\"")?.absoluteString == pageTwo)
        assert("the last page links to no next one",
               nextPage("<https://api.github.com/search/issues?page=1>; rel=\"first\"") == nil && nextPage(nil) == nil)
        assert("a next page off the search endpoint is not followed with the token",
               nextPage("<https://evil.example/search/issues?page=2>; rel=\"next\"") == nil
                   && nextPage("<http://api.github.com/search/issues?page=2>; rel=\"next\"") == nil
                   && nextPage("<https://api.github.com/user?page=2>; rel=\"next\"") == nil)

        // A repo name goes into that query, so it is checked before it does.
        assert("owner/name is a repository", repository("apple/swift") == "apple/swift")
        assert("…with the spaces around it trimmed", repository("  apple/swift ") == "apple/swift")
        assert("dots, dashes and underscores are all real repository names",
               repository("some-owner/my_repo.js") == "some-owner/my_repo.js")
        assert("one name is not a repository", repository("swift") == nil)
        assert("three are not either", repository("a/b/c") == nil)
        assert("an empty half is not", repository("apple/") == nil && repository("/swift") == nil)
        assert("a smuggled qualifier is refused, not escaped",
               repository("apple/swift is:merged") == nil)
        assert("…and so is one hidden behind a space", repository("a b/c") == nil)
        assert("a folder with a bad repo asks for every repository instead",
               terms(GitHubQuery(repo: "not a repo")) == "is:pr is:open involves:@me")

        // "Active in". A fixed date, because the qualifier is a date and a check against
        // "whenever this ran" would pass however the arithmetic went.
        let noon = Date(timeIntervalSince1970: 1_757_246_400)     // 2025-09-07 12:00 UTC
        assert("any time asks for no date at all",
               terms(GitHubQuery(), now: noon) == "is:pr is:open involves:@me")
        assert("last 7 days is a date a week back",
               terms(GitHubQuery(age: .week), now: noon)
                   == "is:pr is:open involves:@me updated:>=2025-08-31")
        assert("last 30 days is a month back",
               terms(GitHubQuery(age: .month), now: noon)
                   == "is:pr is:open involves:@me updated:>=2025-08-08")
        assert("last 90 days is a quarter back",
               terms(GitHubQuery(age: .quarter), now: noon)
                   == "is:pr is:open involves:@me updated:>=2025-06-09")
        assert("…and it goes after the repository, not instead of it",
               terms(GitHubQuery(repo: "apple/swift", age: .week), now: noon)
                   == "is:pr is:open involves:@me repo:apple/swift updated:>=2025-08-31")
        // The day is counted in UTC: a minute past midnight in Auckland is still yesterday
        // to GitHub, and a folder that quietly held a day more or less depending on where
        // the user is, is a folder nobody could describe.
        assert("the day is GitHub's, not the machine's",
               day(Date(timeIntervalSince1970: 1_757_289_540), minus: 0) == "2025-09-07")
        // Both sides of midnight GMT, because a `Calendar.current` here would be wrong in
        // opposite directions east and west of it and one fixture would let half of that
        // through: 23:59 UTC is already tomorrow in Auckland, 00:00:30 UTC is still
        // yesterday in New York.
        assert("…on both sides of it",
               day(Date(timeIntervalSince1970: 1_757_203_230), minus: 0) == "2025-09-07")
        assert("…and a month boundary is a real calendar's",
               day(Date(timeIntervalSince1970: 1_740_960_000), minus: 30) == "2025-02-01")
        assert("every age says how far back it goes",
               GitHubQuery.Age.allCases.map(\.days) == [7, 30, 90]
                   && GitHubQuery.Age.allCases.allSatisfy { !$0.title.isEmpty })

        // The rows arrive already named.
        var named = GitHub.plan(have: [], want: ["https://github.com/a/b/pull/1"], closing: [])
        named.titles = ["https://github.com/a/b/pull/1": "Fix the thing"]
        assert("a row arrives wearing its pull request's title, not New Tab",
               named.titles[named.add[0]] == "Fix the thing")

        // The reply.
        let body = Data("""
        {"total_count": 2, "items": [
          {"html_url": "https://github.com/apple/swift/pull/1", "title": "One", "draft": false,
           "number": 1, "repository_url": "https://api.github.com/repos/apple/swift"},
          {"html_url": "https://github.com/apple/swift/pull/2", "title": "Two", "draft": true,
           "number": 2, "repository_url": "https://api.github.com/repos/apple/swift"}]}
        """.utf8)
        let prs = decode(body) ?? []
        assert("a search reply decodes to its pull requests", prs.count == 2)
        assert("…with their pages", prs.first?.url == "https://github.com/apple/swift/pull/1")
        assert("…their titles and numbers", prs.first?.title == "One" && prs.last?.number == 2)
        assert("…which of them is a draft", prs.first?.draft == false && prs.last?.draft == true)
        assert("…and the repository they are in", prs.first?.repo == "apple/swift")
        assert("a pull request with no draft flag is not one",
               decode(Data("""
               {"items": [{"html_url": "https://github.com/o/r/pull/3", "title": "t", "number": 3}]}
               """.utf8))?.first?.draft == false)
        assert("no pull requests is an answer", decode(Data(#"{"items": []}"#.utf8))?.isEmpty == true)
        assert("…and is not the same as no reply", decode(Data("not json".utf8)) == nil)
        assert("an error body is not a search reply",
               decode(Data(#"{"message": "Bad credentials"}"#.utf8)) == nil)
        assert("GET /user is read for the login",
               login(Data(#"{"login": "octocat", "id": 1}"#.utf8)) == "octocat")
        assert("…and nothing else answers it", login(Data(#"{"id": 1}"#.utf8)) == nil)

        // What a status code means.
        assert("200 is no trouble", trouble(status: 200) == nil)
        assert("401 is the token when GitHub says it is",
               trouble(status: 401, message: "Bad credentials") == .unauthorised)
        assert("…but a 401 nobody signed is only a 401: a proxy does not get to delete a token",
               trouble(status: 401) == .refused(401)
                   && trouble(status: 401, message: "Authentication required by proxy") == .refused(401))
        assert("403 without rate-limit evidence is an access denial",
               trouble(status: 403) == .forbidden)
        assert("403 with exhausted quota and 429 are rate limits",
               trouble(status: 403, remaining: "0") == .rateLimited && trouble(status: 429) == .rateLimited)
        assert("secondary 403 rate limits are recognized by headers or message",
               trouble(status: 403, retryAfter: "60") == .rateLimited
                   && trouble(status: 403, message: "You have exceeded a secondary rate limit") == .rateLimited)
        assert("SSO denial is not reported as an expired token or a rate limit",
               trouble(status: 403, remaining: "4000", message: "Resource protected by organization SAML enforcement") == .forbidden)
        // Seen against the live API: a repository the token cannot look inside comes back
        // 422 with "the listed users and repositories cannot be searched", not 404.
        assert("422 is a repository this token cannot search", trouble(status: 422) == .badQuery)
        assert("anything else is reported with its number", trouble(status: 500) == .refused(500))
        let clock = Date(timeIntervalSince1970: 1_000_000)
        assert("a rate limit waits as long as Retry-After says",
               rateLimitResume(retryAfter: "120", reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(120))
        assert("…and an exhausted quota until GitHub's reset",
               rateLimitResume(retryAfter: nil, reset: "1000300", remaining: "0", now: clock) == clock.addingTimeInterval(300))
        assert("…and a limit with no timing a minute",
               rateLimitResume(retryAfter: nil, reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(60)
                   && rateLimitResume(retryAfter: "soon", reset: "1000300", remaining: "12", now: clock) == clock.addingTimeInterval(60))
        assert("…and a reset already past, or a day away, is neither trusted nor obeyed",
               rateLimitResume(retryAfter: nil, reset: "999000", remaining: "0", now: clock) == clock.addingTimeInterval(60)
                   && rateLimitResume(retryAfter: "86400", reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(3600))
        assert("every trouble says something", [GitHub.Trouble.unauthorised, .rateLimited,
                                                .badQuery, .refused(500),
                                                .offline].allSatisfy { !$0.says.isEmpty })

        // A row is its pull request, and everything under it.
        let pr = "https://github.com/apple/swift/pull/1"
        assert("the pull request's own page is its row", row(pr, isFor: pr))
        assert("so is Files changed", row(pr + "/files", isFor: pr))
        assert("…and a commit inside it", row(pr + "/commits/abc", isFor: pr))
        assert("…and an anchor to a comment", row(pr + "#issuecomment-1", isFor: pr))
        assert("…and a query on it", row(pr + "?w=1", isFor: pr))
        assert("a different pull request is not", !row(pr, isFor: pr + "0"))
        assert("…not even one whose number starts the same",
               !row("https://github.com/apple/swift/pull/10", isFor: pr))

        // The reconcile.
        let a = "https://github.com/o/n/pull/1", b = "https://github.com/o/n/pull/2"
        let c = "https://github.com/o/n/pull/3"
        var p = plan(have: [], want: [a, b], closing: [])
        assert("an empty folder takes every pull request", p.add == [a, b])
        assert("…in the order the search returned them", p.order == [a, b])
        assert("…and closes nothing", p.remove.isEmpty && p.closing.isEmpty)
        p = plan(have: [a, b], want: [a, b], closing: [])
        assert("a folder already holding them all does nothing", !p.changesRows)
        assert("…and keeps its rows", p.order == [a, b])
        p = plan(have: [b, a], want: [a, b], closing: [])
        assert("the search's order is the folder's order", p.order == [a, b])
        assert("…which is not a row change", !p.changesRows)
        p = plan(have: [a], want: [a, b, c], closing: [])
        assert("a new pull request is added where the search put it",
               p.add == [b, c] && p.order == [a, b, c])
        p = plan(have: [a, b], want: [a], closing: [])
        assert("a pull request that has gone does not take its row with it at once",
               p.remove.isEmpty && p.closing == [b])
        assert("…the row says goodbye at the bottom of the folder", p.order == [a, b])
        p = plan(have: [a, b], want: [a], closing: [b])
        assert("…and goes on the next refresh", p.remove == [b] && p.order == [a])
        p = plan(have: [a, pr + "/files"], want: [a], closing: [])
        assert("a row you navigated inside is still its pull request's row",
               p.closing == [pr + "/files"])
        p = plan(have: [a + "/files"], want: [a], closing: [])
        assert("…and is not added a second time", p.add.isEmpty && p.order == [a + "/files"])
        p = plan(have: [a + "/files"], want: [], closing: [a])
        assert("a goodbye is recognised through the sub-page too", p.remove == [a + "/files"])
        p = plan(have: [], want: [a, a, b], closing: [])
        assert("the same pull request twice is one row", p.add == [a, b])
        p = plan(have: [a], want: [], closing: [])
        assert("an empty search empties the folder, one goodbye at a time",
               p.closing == [a] && p.order == [a])

        // A live folder is still a folder. Which rows are its own is written down, and the
        // reconcile only ever names those: a page the user dragged into one is not in `have`
        // and so cannot come out of `plan` — not to be closed, not to be reordered.
        let note = "https://notion.so/plan"
        let inFolder = [a, note, b, c]
        var have = mine(inFolder, owned: [a, b])
        assert("a page dragged into a live folder is not one of its rows", have == [a, b])
        assert("…nor is a pull request the user put there by hand",
               !have.contains(c))
        assert("a folder that has never refreshed owns nothing, and so takes nothing",
               mine(inFolder, owned: []).isEmpty)
        assert("a row navigated somewhere else stops being the folder's",
               mine([note], owned: [a]).isEmpty)
        assert("…while a row navigated inside its own pull request stays it",
               mine([a + "/files"], owned: [a]) == [a + "/files"])
        assert("a second copy of the same row is left alone",
               mine([a, a, b], owned: [a, b]) == [a, b])
        p = plan(have: have, want: [a, b], closing: [])
        assert("…so a refresh that changes nothing changes nothing", !p.changesRows)
        p = plan(have: have, want: [], closing: [a, b])
        assert("…and even a refresh that empties the folder never names them",
               p.remove == [a, b] && !p.remove.contains(note) && !p.order.contains(note)
                   && !p.remove.contains(c) && !p.order.contains(c))

        // Taking a row out. The whole of the bug this exists for: unpin, drag out or archive
        // a pull request's row and the next refresh finds the pull request still open, sees
        // no row for it, and puts it straight back.
        assert("a row the folder put here and that is gone is one the user took out",
               dismissed(previous: [], owned: [a, b], have: [a], want: [a, b]) == [b])
        // The folder stops owning what it stops showing, so the second refresh has only the
        // written-down list to go on — which is the whole reason it is written down.
        assert("…and stays hidden while the pull request is still open, owned or not",
               dismissed(previous: [b], owned: [a], have: [a], want: [a, b]) == [b])
        assert("a folder holding everything it is owed hides nothing",
               dismissed(previous: [], owned: [a, b], have: [a, b], want: [a, b]).isEmpty)
        assert("a row navigated inside its own pull request is still here",
               dismissed(previous: [], owned: [a], have: [a + "/files"], want: [a]).isEmpty)
        // A pull request the user dragged in by hand: the folder does not own its row, so
        // dragging it out again is nothing to do with the folder and hides nothing. The
        // folder is left owing it a row, and puts one there on the next refresh.
        assert("a pull request the folder never owned is not one the user took out",
               dismissed(previous: [], owned: [a], have: mine([a], owned: [a]),
                         want: [a, c]).isEmpty)
        assert("a pull request that has closed is forgotten, not hidden forever",
               dismissed(previous: [b], owned: [a], have: [a], want: [a]).isEmpty)
        assert("…so reopening it makes it news again",
               dismissed(previous: [], owned: [a], have: [a], want: [a, b]).isEmpty)
        // A row on its goodbye: the folder owns it, it is still here, and the search has
        // stopped asking for it. It is on its way out because the pull request closed, which
        // is not the user taking it out — and the pull request they *had* hidden goes with
        // the search that dropped it.
        assert("a row on its way out is not a row taken out",
               dismissed(previous: [c], owned: [a, b], have: [a, b], want: [a]).isEmpty)
        // The same row, one refresh later, held back because the user is looking at it: it
        // sits in `closing` waiting its turn and is still nothing to do with hiding.
        assert("…nor is one held back because the user is looking at it",
               plan(have: [a, b], want: [a], closing: [b]).remove == [b]
                   && dismissed(previous: [b], owned: [a, b], have: [a, b], want: [a]).isEmpty)
        assert("…while one the folder owns and the search still wants, with no row here to "
                   + "show for it, is exactly one taken out",
               dismissed(previous: [c], owned: [a, b], have: [a], want: [a, b, c]) == [c, b])
        assert("nothing is hidden twice, however many refreshes see it gone",
               dismissed(previous: [b], owned: [a, b], have: [a], want: [a, b]) == [b])
        assert("what was hidden stays at the front, and the new ones follow in search order",
               dismissed(previous: [c], owned: [a, b, c], have: [], want: [a, b, c])
                   == [c, a, b])
        // What the folder then asks for. The plan never hears about a hidden pull request,
        // so there is nothing to add, nothing to order and nothing to close.
        let hidden = dismissed(previous: [], owned: [a, b], have: [a], want: [a, b])
        p = plan(have: [a], want: [a, b].filter { !hidden.contains($0) }, closing: [])
        assert("the plan is given the search minus what was taken out",
               p.add.isEmpty && p.order == [a] && !p.changesRows)
        // Reconciliation can observe different intermediate row lists. Hidden anywhere
        // stays hidden for the folder regardless of the order those lists were read.
        let unpinned = dismissed(previous: [], owned: [a, b], have: [a], want: [a, b])
        let untouched = dismissed(previous: [], owned: [a, b], have: [a, b], want: [a, b])
        assert("a window is only ever asked about the rows it holds",
               unpinned == [b] && untouched.isEmpty)
        assert("…and the folder writes down the union, in whichever order it asked",
               Set(unpinned).union(untouched).sorted() == [b]
                   && Set(untouched).union(unpinned).sorted() == [b])
        p = plan(have: [a, b], want: [a, b].filter { !untouched.contains($0) }, closing: [])
        assert("the window that still has the row does not lose it on this refresh",
               !p.changesRows && p.order == [a, b])
        p = plan(have: [a], want: [a, b].filter { !unpinned.contains($0) }, closing: [])
        assert("…and the window it was taken out of does not get it back", p.add.isEmpty)
        // `have` is built from the page each row *stands for* (`rowURL` → `Tab.pinnedURL`),
        // so a row browsed off github is still in it and still the folder's; only a row
        // taken out of the folder is missing. That `pinnedURL` survives a wander is the
        // pin-home block's to prove (Passwords.swift); here, that the rule reads the two apart.
        assert("a live row browsed somewhere else is still one of the folder's, by the pull request it stands for",
               mine([a], owned: [a]) == [a]
                   && dismissed(previous: [], owned: [a], have: [a], want: [a]).isEmpty)
        assert("…and only a row taken out of the folder hides its pull request",
               dismissed(previous: [], owned: [a], have: [], want: [a]) == [a])

        // The relaunch. Ownership rides with the folder, so what a window comes back to is
        // what it wrote down — and a pull request page put in the folder by hand is still
        // not the folder's, however much it looks like one of its rows.
        var live = Folder(name: "Review Requested", live: .github(GitHubQuery()), owned: [a, b])
        let shape = Pins(entries: [.init(row: .folder(live), parent: nil)]
                         + inFolder.map { Pins.Entry(row: .tab($0), parent: live.id) })
        let back = try? JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(shape))
        live = back?.folder(live.id) ?? Folder(name: "lost")
        assert("a live folder comes back knowing which rows are its own", live.owned == [a, b])
        have = mine(back?.children(of: live.id) ?? [], owned: live.owned ?? [])
        assert("…so a hand-added pull request row survives the relaunch", have == [a, b])
        p = plan(have: have, want: [], closing: [a, b])
        assert("…and the first refresh after it still cannot touch that row",
               p.remove == [a, b] && !p.order.contains(c))
        let old = try? JSONDecoder().decode(Folder.self, from: Data("""
        {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder", "collapsed": false}
        """.utf8))
        assert("a folder saved before any of this owns nothing", old?.owned?.isEmpty ?? true)
        assert("…and has hidden nothing either", old?.dismissed?.isEmpty ?? true)
        assert("a folder saved before the hidden list still reads",
               (try? JSONDecoder().decode(Folder.self, from: Data("""
               {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder",
                "collapsed": false, "owned": ["\(a)"]}
               """.utf8)))?.owned == [a])
        // The same reason `owned` is an Optional, one field along: a query saved before
        // "Active in" existed has no `age` key, and a non-optional would take the folder,
        // the Space and the whole Pinned section down with it.
        assert("a query saved before Active in existed means any time",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "assigned"}"#.utf8)))?.age == nil)
        assert("…and still knows what it tracks",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "assigned"}"#.utf8)))?.filter
                   == .assigned)
        let mine = try? JSONEncoder().encode(GitHubQuery(filter: .onMyRepos, repo: "a/b", age: .week))
        assert("On My Repos survives the trip to disk",
               mine.flatMap { try? JSONDecoder().decode(GitHubQuery.self, from: $0) }
                   == GitHubQuery(filter: .onMyRepos, repo: "a/b", age: .week))
        assert("…and reaches an older build as a filter it already knows",
               (mine.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["filter"]
                   as? String == "involved")
        assert("a filter from a newer build reads as Involving Me, not as a broken Space",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "fromTheFuture"}"#.utf8)))?.filter
                   == .involved)
        assert("an age survives the trip to disk",
               (try? JSONDecoder().decode(GitHubQuery.self, from: JSONEncoder()
                   .encode(GitHubQuery(age: .quarter))))?.age == .quarter)
        assert("and so does the hidden list",
               (try? JSONDecoder().decode(Folder.self, from: JSONEncoder()
                   .encode(Folder(name: "Live", dismissed: [a]))))?.dismissed == [a])

        // The page you are reading. A refresh has exactly one reason to want at `current`
        // — closing the tab that is on it — and this is where that reason goes away.
        p = plan(have: [a, b], want: [], closing: [a, b])
        var showing = removing(p, showing: [a])
        assert("the row the user is looking at is not the one that goes", showing.remove == [b])
        assert("…it is held instead, so the folder still owns it and still says goodbye",
               showing.held == [a])
        showing = removing(p, showing: [a, b])
        assert("…and a whole folder on screen loses no rows at all",
               showing.remove.isEmpty && showing.held == [a, b])
        showing = removing(p, showing: [])
        assert("…while nothing on screen holds nothing back",
               showing.remove == [a, b] && showing.held.isEmpty)
        showing = removing(plan(have: [a], want: [a], closing: []), showing: [a])
        assert("…and a refresh that removes nothing has nothing to hold",
               showing.remove.isEmpty && showing.held.isEmpty)

        // The floor.
        let now = Date()
        assert("a folder that has never refreshed is due",
               due(last: nil, now: now, every: LiveFolders.minimum))
        assert("one refreshed a moment ago is not",
               !due(last: now.addingTimeInterval(-5), now: now, every: LiveFolders.minimum))
        assert("one refreshed longer ago than the floor is",
               due(last: now.addingTimeInterval(-LiveFolders.minimum - 1), now: now,
                   every: LiveFolders.minimum))
        assert("the floor is under the timer, not over it", LiveFolders.minimum < LiveFolders.interval)

        // The folder itself: a source survives the trip to disk, and a folder from before
        // live folders existed still reads.
        var pins = Pins()
        let folder = pins.newFolder(named: "Review Requested")!
        pins.edit(folder: folder.id) { $0.live = .github(GitHubQuery(filter: .assigned,
                                                                     repo: "apple/swift")) }
        if let data = try? JSONEncoder().encode(pins),
           let back = try? JSONDecoder().decode(Pins.self, from: data) {
            assert("a live folder survives a codable round-trip", back == pins)
            assert("…carrying what it tracks",
                   back.folder(folder.id)?.live == .github(GitHubQuery(filter: .assigned,
                                                                       repo: "apple/swift")))
        } else {
            assert("a live folder survives a codable round-trip", false)
        }
        assert("a folder saved before live folders existed is an ordinary one",
               (try? JSONDecoder().decode(Folder.self, from: Data("""
               {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder", "collapsed": false}
               """.utf8)))?.live == nil)
        assert("an ordinary folder is not live", Folder(name: "Work").live == nil)
        // The strip stays sectioned when a folder fills itself: a pinned row inserted past
        // the Today run is what breaks ⌘1…9, ⌃⇥ and the next drag's clamp.
        assert("a new pinned row lands in the Pinned run, not on the end of the strip",
               TabStore.clampedDestination(others: [.favourite, .pinned, .today, .today],
                                           moving: .pinned, to: 4) == 2)
        assert("…even when the strip is all Today tabs",
               TabStore.clampedDestination(others: [.today, .today], moving: .pinned, to: 2) == 0)
        assert("…and a folder filling an empty window still puts it first",
               TabStore.clampedDestination(others: [], moving: .pinned, to: 0) == 0)

        assert("a live folder is named after what it tracks",
               LiveSource.github(GitHubQuery(filter: .mentioned)).title == "Mentioning Me")

        // MARK: Signing in

        // What the click does. The one branch that decides whether a user is ever shown a
        // token field at all, and the reason a release build never is.
        assert("signed in, New Live Folder makes the folder and asks nothing",
               LiveFolders.route(signedIn: true, hasSecret: true) == .create)
        assert("…however the token got there",
               LiveFolders.route(signedIn: true, hasSecret: false) == .create)
        assert("signed out, a build with the secret sends you to GitHub",
               LiveFolders.route(signedIn: false, hasSecret: true) == .connect)
        assert("…and one without it falls back to the sheet",
               LiveFolders.route(signedIn: false, hasSecret: false) == .sheet)
        // The four rows above are the whole table, so they already say what has to hold for
        // *both* builds: no build sends anyone to a consent page it could not finish, and
        // none asks a signed-in user for a token it already has. Deliberately not compared
        // against `OAuthSecret.github`: these same checks run against the packaged app in
        // the release workflow, after the client secret has been substituted in, so
        // anything that restates the build's own answer back to it proves nothing.

        // The folder that click makes.
        assert("Arc's one live folder is called Pull Requests",
               LiveFolders.pullRequests == "Pull Requests")
        assert("…and holds every pull request you are part of, everywhere",
               LiveFolders.defaultQuery.filter == .involved
                   && LiveFolders.defaultQuery.repo == nil)
        assert("…which is one search, no repository qualifier",
               terms(LiveFolders.defaultQuery) == "is:pr is:open involves:@me")
        assert("…and your own pull requests are in it, which review requests alone never were",
               GitHubQuery.Filter.involved.qualifier == "involves:@me"
                   && GitHubQuery.Filter.reviewRequested.qualifier == "review-requested:@me")

        // The consent page.
        let state = GitHubOAuth.newState(), verifier = GitHubOAuth.newVerifier()
        let authorize = GitHubOAuth.authorize(state: state, verifier: verifier)
        let sentItems = URLComponents(url: authorize ?? URL(fileURLWithPath: "/"),
                                      resolvingAgainstBaseURL: false)?.queryItems ?? []
        func asked(_ name: String) -> String? { sentItems.first { $0.name == name }?.value }
        assert("the sign-in goes to GitHub's authorize page",
               authorize?.absoluteString.hasPrefix("https://github.com/login/oauth/authorize?")
                   == true)
        assert("…as this app", asked("client_id") == "Ov23liQ1Plm1UJ9nIlWd")
        assert("…asking for the scope a private pull request needs", asked("scope") == "repo")
        assert("…carrying the state the reply has to come back with", asked("state") == state)
        assert("…and the redirect only this browser can answer",
               asked("redirect_uri") == "vane://oauth/github")
        assert("PKCE uses the RFC 7636 S256 vector",
               GitHubOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                   == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        assert("the request sends a fresh S256 challenge without the verifier",
               asked("code_challenge_method") == "S256"
                   && asked("code_challenge") == GitHubOAuth.challenge(verifier)
                   && asked("code_verifier") == nil && verifier.count == 43
                   && verifier != GitHubOAuth.newVerifier())
        assert("the state is unguessable and used once",
               GitHubOAuth.newState() != GitHubOAuth.newState() && state.count > 16)

        // The reply, which arrives as a navigation and is read before anything else can see
        // it. Every one of these is a url a page could put in front of the browser.
        func reply(_ raw: String) -> GitHubOAuth.Redirect {
            GitHubOAuth.read(URL(string: raw)!, expecting: state)
        }
        assert("a code with the right state is the sign-in",
               reply("vane://oauth/github?code=abc123&state=\(state)") == .code("abc123"))
        assert("…whichever order the parameters arrive in",
               reply("vane://oauth/github?state=\(state)&code=abc123") == .code("abc123"))
        assert("a code with somebody else's state is refused",
               reply("vane://oauth/github?code=abc123&state=nope") == .mismatched)
        assert("…and so is one with no state at all",
               reply("vane://oauth/github?code=abc123") == .mismatched)
        assert("…and a state with no code is nothing to trade",
               reply("vane://oauth/github?state=\(state)") == .mismatched)
        assert("a redirect arriving with no sign-in in flight is refused",
               GitHubOAuth.read(URL(string: "vane://oauth/github?code=a&state=b")!,
                                expecting: nil) == .mismatched)
        assert("saying no on GitHub's page is a denial, not a failure",
               reply("vane://oauth/github?error=access_denied&state=\(state)") == .denied)
        // `?error=` takes no code and no client secret to write, so it is the cheapest thing
        // for a page to aim at this redirect. Read after the state, or a page could spend a
        // sign-in the user is in the middle of and put GitHub's name on the toast.
        assert("…but a refusal is only the user's answer when it carries the state",
               reply("vane://oauth/github?error=access_denied") == .mismatched)
        assert("…and one with somebody else's state is refused like any other",
               reply("vane://oauth/github?error=access_denied&state=nope") == .mismatched)
        assert("another vane: url is not this handshake",
               reply("vane://something/else?code=abc123&state=\(state)") == .notOurs)
        assert("…nor is one on the right host but the wrong path",
               reply("vane://oauth/gitlab?code=abc123&state=\(state)") == .notOurs)
        assert("…nor is a page pretending to be the redirect over https",
               reply("https://oauth/github?code=abc123&state=\(state)") == .notOurs)
        assert("the redirect is recognised by host and path together",
               GitHubOAuth.isRedirect(URL(string: "vane://oauth/github")!)
                   && !GitHubOAuth.isRedirect(URL(string: "vane://oauth")!))

        // Where the reply is allowed to arrive. `decidePolicyFor` sees every `vane:`
        // navigation in every tab and every frame of every page the user has open; only one
        // of them is this sign-in coming back, and the rest are answered with nothing — no
        // toast, no closed tab, no sign-in cancelled.
        let consentTab = UUID(), otherTab = UUID()
        assert("the redirect counts in the consent page's own tab",
               LiveFolders.accepts(tabID: consentTab, pending: consentTab, isMainFrame: true))
        assert("…and nowhere else: an unrelated tab redirecting to vane: is ignored",
               !LiveFolders.accepts(tabID: otherTab, pending: consentTab, isMainFrame: true))
        assert("…nor may an iframe on the consent page speak for it",
               !LiveFolders.accepts(tabID: consentTab, pending: consentTab, isMainFrame: false))
        assert("…and with no sign-in in flight nothing is the redirect",
               !LiveFolders.accepts(tabID: consentTab, pending: nil, isMainFrame: true))

        // A second "New Live Folder…" while the consent page is still up. Another tab would
        // mean another `state`, which voids the page the user is already looking at.
        assert("with nothing in flight, the click opens the consent page",
               LiveFolders.consent(pending: nil, open: [otherTab]) == .open)
        assert("…with one up, it shows the tab that is already there",
               LiveFolders.consent(pending: consentTab, open: [otherTab, consentTab])
                   == .show(consentTab))
        assert("…and once that tab has been closed, it starts a fresh sign-in",
               LiveFolders.consent(pending: consentTab, open: [otherTab]) == .open)

        // The exchange. A fake secret: the real one is never in this repository and is not
        // in this process either, on any build a developer runs.
        let post = GitHubOAuth.exchange(code: "abc123", secret: "s3cr3t", verifier: verifier)
        let sent = post.flatMap { $0.httpBody }.flatMap { String(data: $0, encoding: .utf8) }
        assert("the code is traded at GitHub's token endpoint",
               post?.url?.absoluteString == "https://github.com/login/oauth/access_token")
        assert("…with a POST", post?.httpMethod == "POST")
        assert("…asking for json rather than form encoding",
               post?.value(forHTTPHeaderField: "Accept") == "application/json")
        assert("…as a form body, which is what that endpoint takes",
               post?.value(forHTTPHeaderField: "Content-Type")
                   == "application/x-www-form-urlencoded")
        assert("…carrying the four things GitHub asks for, in order",
               sent == "client_id=Ov23liQ1Plm1UJ9nIlWd&client_secret=s3cr3t&code=abc123"
                   + "&redirect_uri=vane://oauth/github&code_verifier=" + verifier)
        assert("a token comes back out of the answer",
               GitHubOAuth.token(Data(#"{"access_token": "gho_x", "scope": "repo"}"#.utf8))
                   == "gho_x")
        // GitHub answers 200 for a code that has already been used, so the body is the only
        // thing that says whether this worked.
        assert("…and a refusal is not a token, however healthy the status code",
               GitHubOAuth.token(Data(#"{"error": "bad_verification_code"}"#.utf8)) == nil)
        assert("…nor is an empty one",
               GitHubOAuth.token(Data(#"{"access_token": ""}"#.utf8)) == nil)

        // The scheme itself. It must reach neither WebKit nor macOS: `decidePolicyFor`
        // cancels every `vane:` navigation, nothing is ever handed to LaunchServices for
        // one, and a `vane:` url arriving from another app through GetURL is refused.
        assert("vane: is Vane's own, not another app's",
               !ExternalApps.isExternal("vane") && ExternalApps.isOwn("VANE"))
        assert("…so nothing offers to open it in an app",
               ExternalApps.decision(remembered: false, host: "evil.example", scheme: "vane")
                   == .refuse)
        assert("…and it is not a scheme WebKit is asked to load either",
               !ExternalApps.webSchemes.contains(ExternalApps.ownScheme))

        out += LiveCredentialCache.check()
        return out
    }
}
