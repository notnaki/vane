import AppKit
import CryptoKit
import Security
import SwiftUI
import vane
import VanePasswords

// Moved out of Sources/Vane/LiveFolders.swift: the wire, the reconcile rules, the OAuth web
// flow, and the refresh engine. `vane` keeps `LiveFoldersState` (what the sidebar reads) and
// reaches this through `LiveFoldersHooks`; see InstallLiveFolders.swift.

extension GitHub {
    package final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        package override init() { super.init() }

        package func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme?.lowercased() == "https"
                && request.url?.host?.lowercased() == "api.github.com" ? request : nil)
        }
    }

    /// GitHub's largest page, followed by its `Link` header up to `maximumPages`. A search
    /// cut short is not harmless: a row past the cut reads as gone and the folder drops it.
    package static let perPage = 100
    /// Two hundred pull requests is past what a folder is for, and each page is one more
    /// call against the search quota every folder on every refresh shares.
    package static let maximumPages = 2

    /// One pull request, as much of it as a row needs.
    package struct PR: Equatable, Sendable {
        package var url: String
        package var title: String
        package var draft: Bool
        package var repo: String
        package var number: Int
        package var author: String = ""
        /// Filled after the search by `LiveFolders.withChecks`, when the folder shows them.
        package var checks: Checks? = nil
        /// A feed entry's publication date; nil for GitHub.
        package var date: Date? = nil
    }

    /// Why a refresh came back with nothing. Never a reason to empty a folder — see
    /// `LiveFolders.refresh`.
    package enum Trouble: Error, Equatable, Sendable {
        case unauthorised
        case rateLimited
        case forbidden
        /// 422: GitHub understood the request and refused the search — in practice a
        /// repository that does not exist, or one this token is not allowed to see.
        case badQuery
        case refused(Int)
        case offline

        /// The same, for a feed folder: no token, no GitHub.
        package var feedSays: String {
            switch self {
            case .badQuery: "That address is no longer a feed. The folder kept what it had."
            case .refused(let code): "The feed answered \(code). The folder kept what it had."
            default: "Could not reach the feed. The folder kept what it had."
            }
        }

        package var says: String {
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
    package static func trouble(status: Int, remaining: String? = nil,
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
    package static func rateLimitResume(retryAfter: String?, reset: String?, remaining: String?,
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

    /// The search GitHub is asked. Only open pull requests: a folder of closed ones is the
    /// Library's job, and `is:open` is also what makes a row's disappearance mean something.
    /// `now` is a parameter so the whole query is provable offline: an age turns into a date
    /// on the wire, and a check against "seven days before whenever this ran" proves nothing.
    package static func terms(_ q: GitHubQuery, issues: Bool = false, now: Date = .now) -> String {
        // Issues have no reviews: a Review Requested issues folder would always be empty.
        let filter = issues && q.filter == .reviewRequested ? .involved : q.filter
        // `involves:` leaves out a review you were asked for and haven't written yet.
        let about = filter == .involved && !issues ? "(\(filter.qualifier) OR review-requested:@me)" : filter.qualifier
        var out = [issues ? "is:issue" : "is:pr", "is:open"]
        let repo = q.repo.flatMap(repository)
        // A repository is a narrower place than your own: an organisation's is in none of yours.
        if repo == nil || filter != .onMyRepos { out.append(about) }
        if let repo { out.append("repo:" + repo) }
        // GitHub reads a bare `updated:>=` date in UTC, so the day is counted in UTC too —
        // in the user's own calendar the folder would quietly hold a day more or less
        // depending on which side of midnight GMT they live.
        if let age = q.age { out.append("updated:>=" + day(now, minus: age.days)) }
        return out.joined(separator: " ")
    }

    /// `days` before `now`, as GitHub's YYYY-MM-DD. Nothing here is localised: this is a
    /// search qualifier, not a date shown to anybody.
    package static func day(_ now: Date, minus days: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let then = cal.date(byAdding: .day, value: -days, to: now) ?? now
        let d = cal.dateComponents([.year, .month, .day], from: then)
        return String(format: "%04d-%02d-%02d", d.year ?? 0, d.month ?? 0, d.day ?? 0)
    }

    /// `URLComponents` does the escaping — the terms carry spaces, `:` and `/`, and hand
    /// rolling that is exactly how a repo name ends up meaning two qualifiers.
    /// `advanced_search` is what reads the OR above.
    package static func search(_ q: GitHubQuery, issues: Bool = false) -> URL? {
        var c = URLComponents(string: api + "/search/issues")
        c?.queryItems = [URLQueryItem(name: "q", value: terms(q, issues: issues, now: .now)),
                         URLQueryItem(name: "advanced_search", value: "true"),
                         URLQueryItem(name: "per_page", value: String(perPage))]
        return c?.url
    }

    /// The `rel="next"` page of a `Link` header, and only while it stays on the search
    /// endpoint: the token goes with it.
    package static func nextPage(_ link: String?) -> URL? {
        guard let link, let match = link.firstMatch(of: /<([^>]+)>\s*;\s*rel="next"/),
              let url = URL(string: String(match.1)), url.scheme == "https",
              url.host == "api.github.com", url.path == "/search/issues" else { return nil }
        return url
    }

    /// The headers every call carries. `X-GitHub-Api-Version` is what stops a future
    /// default shape arriving unannounced.
    package static func request(_ url: URL, token: String) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        r.setValue("Vane", forHTTPHeaderField: "User-Agent")
        r.timeoutInterval = 15
        return r
    }

    /// One GraphQL request for every row's check rollup: an aliased `repository` lookup per
    /// pull request. Search can't return checks, and REST would be two calls a row.
    /// Owner and name come through `repository`, so nothing unvalidated reaches the string.
    package static func checksQuery(_ prs: [PR]) -> Data? {
        let parts = prs.enumerated().compactMap { i, pr -> String? in
            guard let repo = repository(pr.repo), pr.number > 0 else { return nil }
            let half = repo.split(separator: "/")
            return "p\(i): repository(owner: \"\(half[0])\", name: \"\(half[1])\") { pullRequest(number: \(pr.number)) "
                + "{ commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } } }"
        }
        guard !parts.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["query": "query { " + parts.joined(separator: " ") + " }"])
    }

    /// The reply to `checksQuery`, by pull request url. Partial errors (a repository the token
    /// can't read checks on) leave that row without a dot rather than failing the rest.
    package static func checks(_ data: Data, for prs: [PR]) -> [String: Checks]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let replies = root["data"] as? [String: Any] else { return nil }
        var out: [String: Checks] = [:]
        for (i, pr) in prs.enumerated() {
            let repo = replies["p\(i)"] as? [String: Any]
            let nodes = ((repo?["pullRequest"] as? [String: Any])?["commits"] as? [String: Any])?["nodes"] as? [[String: Any]]
            let rollup = ((nodes?.last?["commit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any])?["state"] as? String
            if let value = rollup.flatMap(Checks.init(rollup:)) { out[pr.url] = value }
        }
        return out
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
    package static func decode(_ data: Data, issues: Bool = false) -> [PR]? {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? d.decode(Reply.self, from: data) else { return nil }
        // Only real pull-request (or issue) pages become rows: a row is a tab, so never
        // javascript:, file: or vane:. The search endpoint answers both kinds; keep the one asked for.
        return reply.items.filter {
            detailURL($0.htmlUrl)?.pathComponents.dropLast().last == (issues ? "issues" : "pulls")
        }.map {
            PR(url: $0.htmlUrl, title: $0.title, draft: $0.draft ?? false,
               // "https://api.github.com/repos/owner/name" → "owner/name". Falls back to
               // nothing rather than to a wrong name: it is only ever shown, never queried.
               repo: ($0.repositoryUrl.map { URL(string: $0) } ?? nil)
                   .map { $0.pathComponents.suffix(2).joined(separator: "/") } ?? "",
               number: $0.number, author: $0.user?.login ?? "")
        }
    }

    /// GitHub ran out of time on the search and sent only what it had found by then.
    static func incomplete(_ data: Data) -> Bool {
        struct Reply: Decodable { let incomplete_results: Bool? }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.incomplete_results == true
    }

    /// A missing search result can still be open (filter changes, age limits, or paging).
    /// Only the PR endpoint's merge evidence earns the Merged label.
    package static func detail(_ data: Data) -> Row? {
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

    /// Merges are permanent; closed PRs can reopen and merge between refreshes.
    static func detailRows(have: Set<String>, found: Set<String>, previous: [String: Row]) -> Set<String> {
        Set(have.filter { row in
            !found.contains { GitHub.row(row, isFor: $0) } && previous[row]?.state != .merged
        })
    }

    static func presentation(_ prs: [PR], goodbyes: Set<String>, previous: [String: Row],
                             details: [String: Row], feed: Bool = false) -> [String: Row] {
        var rows = Dictionary(prs.map { ($0.url, Row(author: $0.author,
                                                  state: $0.draft ? .draft : .open,
                                                  checks: $0.checks, date: $0.date, feed: feed)) },
                              uniquingKeysWith: { first, _ in first })
        for url in goodbyes {
            let old = previous[url] ?? previous.first { row(url, isFor: $0.key, exact: feed) }?.value
            var value = details[url] ?? old ?? Row(author: "", state: .unavailable, feed: feed)
            if details[url] == nil, value.state == .open || value.state == .draft {
                value.state = .unavailable
            }
            if value.author.isEmpty { value.author = old?.author ?? "" }
            value.checks = nil              // a pull request on its way out has no CI to show
            rows[url] = value
        }
        return rows
    }

    /// `GET /user`, the login, so the sheet can greet whoever the token belongs to.
    private struct User: Decodable { let login: String }

    package static func login(_ data: Data) -> String? {
        (try? JSONDecoder().decode(User.self, from: data))?.login
    }

    /// How many hidden posts a feed folder remembers.
    static let hiddenPosts = 200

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
    /// Not for a feed (`exact`): a post falls off a front page and climbs back on within the
    /// hour, and it is the same post. Those are kept past the feed's end, `hiddenPosts` of them.
    ///
    /// A row the folder does not own is no part of this: a page dragged into the folder is
    /// not in `owned`, and dragging it out again dismisses nothing.
    ///
    /// `have` is built from the pull request each row was pinned at (`TabStore.rowURL`
    /// answers `Tab.pinnedURL`), so a row browsed off github — a link inside the pull
    /// request — is still in it and still the folder's. Only a row taken out of the folder
    /// is missing, which is what makes "missing but still open" mean the user's hand.
    package static func dismissed(previous: [String], owned: [String], have: [String],
                          want: [String], exact: Bool = false) -> [String] {
        var spare = exact ? max(0, hiddenPosts - want.count) : 0
        // Newest last, so the oldest are the ones let go.
        var out = Array(previous.reversed().filter {
            if want.contains($0) { return true }
            spare -= 1
            return spare >= 0
        }.reversed())
        var seen = Set(out)
        for pr in want where !seen.contains(pr) {
            guard owned.contains(where: { row($0, isFor: pr, exact: exact) }),
                  !have.contains(where: { row($0, isFor: pr, exact: exact) })
            else { continue }
            out.append(pr)
            seen.insert(pr)
        }
        return out
    }

    /// `have` are the folder's row urls in order, `want` the search's pull request urls in
    /// order, `closing` the rows already in the goodbye cycle.
    package static func plan(have: [String], want: [String], closing: Set<String>,
                             exact: Bool = false) -> Plan {
        var seen = Set<String>()
        let wanted = want.filter { seen.insert($0).inserted }
        var out = Plan()
        for pr in wanted {
            if let row = have.first(where: { row($0, isFor: pr, exact: exact) }) {
                out.order.append(row)
            } else {
                out.add.append(pr)
                out.order.append(pr)          // the row is made at the pull request's url
            }
        }
        let gone = have.filter { r in !wanted.contains { row(r, isFor: $0, exact: exact) } }
        out.remove = gone.filter { r in closing.contains { row(r, isFor: $0, exact: exact) } }
        out.closing = gone.filter { r in !closing.contains { row(r, isFor: $0, exact: exact) } }
        out.order += out.closing              // the ones on their way out sink to the bottom
        return out
    }

    /// The floor under every refresh. Expanding a folder and switching back to the window
    /// both ask for one, and a user flicking a folder open and shut would otherwise spend
    /// the hour's API budget in a minute.
    package static func due(last: Date?, now: Date, every: TimeInterval) -> Bool {
        guard let last else { return true }
        // A refresh dated ahead of the clock (it was set back) is due, not a wait until then.
        return now < last || now.timeIntervalSince(last) >= every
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
package enum GitHubOAuth {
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
    package nonisolated static func authorize(state: String, verifier: String) -> URL? {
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
    package nonisolated static func newState() -> String { UUID().uuidString }

    package nonisolated static func newVerifier() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    package nonisolated static func challenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// What came back at the redirect.
    package enum Redirect: Equatable, Sendable {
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
    package nonisolated static func isRedirect(_ url: URL) -> Bool {
        url.scheme?.lowercased() == ExternalApps.ownScheme
            && url.host?.lowercased() == redirectHost
            && url.path == redirectPath
    }

    /// The redirect, read. `expecting` is the state the sign-in now in flight went out with,
    /// or nil when there is no sign-in in flight — in which case a redirect turning up is
    /// exactly the thing `state` exists to refuse.
    package nonisolated static func read(_ url: URL, expecting: String?) -> Redirect {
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

    package nonisolated static func exchange(code: String, secret: String, verifier: String) -> URLRequest? {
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

    package nonisolated static func grant(_ data: Data, now: Date = .now) -> GitHubCredential? {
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
    package nonisolated static func refreshedGrant(_ data: Data, now: Date = .now) -> GitHubCredential? {
        guard let next = grant(data, now: now), next.refreshToken != nil,
              next.expiresAt != nil, next.refreshExpiresAt != nil else { return nil }
        return next
    }

    package nonisolated static func token(_ data: Data) -> String? { grant(data)?.accessToken }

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

/// One per profile: the token and the clock. What each live folder last came back with is
/// written into `state` (`LiveFoldersState`, in `vane`), which is what the sidebar reads.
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
    package nonisolated static let interval: TimeInterval = 300
    package nonisolated static let minimum: TimeInterval = 60
    /// A feed changes on a scale of hours and is somebody else's server: every fifteen minutes
    /// at most, unless the user asks.
    package nonisolated static let feedMinimum: TimeInterval = 900

    /// See `LiveFoldersState.pullRequests`.
    package nonisolated static let pullRequests = LiveFoldersState.pullRequests
    package nonisolated static let defaultQuery = LiveFoldersState.defaultQuery

    private static var byProfile: [UUID: LiveFolders] = [:]

    static func shared(for profileID: UUID) -> LiveFolders {
        if let there = byProfile[profileID] { return there }
        let made = LiveFolders(profileID: profileID, state: LiveFoldersState.shared(for: profileID))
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
        LiveFoldersState.forget(profileID)
    }

    let profileID: UUID
    /// What the sidebar reads: per-folder metadata and the failing folders.
    let state: LiveFoldersState

    /// Per-folder metadata, scoped to rows owned by that live folder.
    var rows: [UUID: [String: GitHub.Row]] { state.rows }
    /// Goodbye-cycle membership is separate from GitHub's actual PR state.
    private var departures: [UUID: Set<String>] = [:]
    /// Refresh answers waiting out a fold/unfold, by generation. See `receive`.
    private var held: [UUID: Int] = [:]
    /// Never resets, so a cleared folder can't hand an old generation out again.
    private var holds = 0
    /// Folders whose last refresh failed. The mark wears `Look.warning` until one succeeds.
    var failing: Set<UUID> { state.failing }

    private var last: [UUID: Date] = [:]
    /// Folders whose newest automatic refresh reached nothing. See `retriesQuietly`.
    private var missed: Set<UUID> = []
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
    private let fetchPullRequests: (LiveSource, String) async -> Result<[GitHub.PR], GitHub.Trouble>
    private let renewal: GitHubTokenRenewal
    private var credentialVersion = 0
    private var signingOut = false

    init(profileID: UUID,
         state: LiveFoldersState? = nil,
         readCredential: (() -> Passwords.CredentialRead)? = nil,
         readCredentialAsync: (@Sendable () async -> Passwords.CredentialRead)? = nil,
         deleteCredential: ((String) -> Bool)? = nil,
         storeCredential: ((String, String) -> Bool)? = nil,
         credentialAccess: IntegrationTokens.Access = .system,
         oauthSecret: (() -> String?)? = nil,
         sendRefresh: GitHubTokenRenewal.Send? = nil,
         fetchPullRequests: ((LiveSource, String) async -> Result<[GitHub.PR], GitHub.Trouble>)? = nil) {
        self.profileID = profileID
        self.state = state ?? LiveFoldersState(profileID: profileID)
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
            read: read, write: write, secret: oauthSecret ?? { OAuthSecret.gitHub }, send: sendRefresh,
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
    @Published package private(set) var needsReconnect = false

    var signIn: (login: String, token: String)? {
        guard !signingOut else { return nil }
        let saved = credential.read(readCredential)
        if needsReconnect != credential.needsReconnect { needsReconnect = credential.needsReconnect }
        return saved
    }

    /// Retaining a rejected token must not trap the sheet in its signed-in editor.
    package var connectedLogin: String? {
        let saved = signIn
        return needsReconnect ? nil : saved?.login
    }

    /// Why a GitHub folder made in this profile would not fill, or nil. Never starts a sign-in.
    package static func gitHubProblem(_ profileID: UUID) async -> String? {
        let live = shared(for: profileID)
        if (try? await live.signInAsync()) != nil, !live.needsReconnect { return nil }
        return live.credential.unavailableStatus == nil
            ? "Vane isn't signed in to GitHub in this profile; ask the user to sign in with New Live Folder in the sidebar"
            : "Vane couldn't read its GitHub sign-in from Keychain; ask the user to unlock Keychain or allow Vane access"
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
            state.failing.removeAll()          // a new token is a reason to try every folder again
        }
        return ok
    }

    /// Production sign-in persists on the shared Keychain lane; the synchronous entry
    /// remains for injected offline fixtures.
    @discardableResult
    package func saveAsync(login: String, token: String) async -> Bool {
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
            state.failing.removeAll()
            // The folders stopped at the old sign-in: ask now, not at their next turn.
            for folder in live().keys { refreshNow(folder) }
        }
        return ok
    }

    /// The token goes; the folders stay, holding whatever they last had, until a token is
    /// pasted again. Deleting the folders because a credential was withdrawn would be
    /// deleting the user's tabs.
    package func signOut() {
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

    // MARK: The web flow

    /// What "New Live Folder…" does, given what this build and this profile have. Pure, so
    /// the one branch that decides whether the user is ever shown a token field at all can
    /// be proved without a keychain and without a client secret.
    package enum Route: Equatable, Sendable {
        /// Signed in already: Arc makes the folder there and then, no sheet.
        case create
        /// A release build with the secret compiled in: send them to GitHub in a tab.
        case connect
        /// A source checkout: the sheet, and the personal access token it has always taken.
        case sheet
    }

    package nonisolated static func route(signedIn: Bool, hasSecret: Bool) -> Route {
        if signedIn { return .create }
        return hasSecret ? .connect : .sheet
    }

    /// `TabStore.askForLiveFolder`, the whole of it: signed in, the folder is made there and
    /// then; signed out, the click is a sign-in; a build with no secret shows the sheet.
    func ask(_ kind: LiveKind = .pullRequests, in store: TabStore, orShow sheet: () -> Void) {
        switch LiveFolders.route(signedIn: connectedLogin != nil, hasSecret: OAuthSecret.gitHub != nil) {
        case .create:  store.newGitHubFolder(kind)
        case .connect: connect(in: store, thenCreate: kind)
        case .sheet:   sheet()
        }
    }

    /// The sign-in now in flight: the `state` it went out with, whether the folder is to be
    /// made when it comes back, and the tab GitHub's consent page was opened in. One at a
    /// time — a second "New Live Folder…" while the consent page is still up shows the user
    /// that page again rather than starting another sign-in behind it.
    package var pending: (state: String, verifier: String, thenCreate: LiveKind?, tab: vane.Tab.ID)?

    /// The tab the consent page is on.
    package var authTab: vane.Tab.ID? { pending?.tab }

    /// Whether a `vane:` navigation is the one this flow is waiting for. The redirect is
    /// only ever the main frame of the tab the consent page was opened in: an iframe on any
    /// page in the world can set `location = "vane://oauth/github?error=x"`, and one that
    /// did would otherwise cancel a sign-in the user is in the middle of somewhere else.
    /// Everything else is cancelled and dropped — no toast, no closed tab, no `pending`
    /// cleared, and so nothing a page can learn from.
    package nonisolated static func accepts(tabID: vane.Tab.ID, pending: vane.Tab.ID?, isMainFrame: Bool) -> Bool {
        isMainFrame && pending != nil && tabID == pending
    }

    /// What "New Live Folder…" does about a sign-in that is already in flight.
    package enum Consent: Equatable, Sendable {
        /// Nothing in flight: open GitHub's consent page in a new tab.
        case open
        /// One is up already: show the user the tab it is on, rather than a second consent
        /// page and a second `state` that quietly voids the first.
        case show(vane.Tab.ID)
    }

    package nonisolated static func consent(pending: vane.Tab.ID?, open tabs: [vane.Tab.ID]) -> Consent {
        if let pending, tabs.contains(pending) { return .show(pending) }
        return .open
    }

    /// The consent tab, closed by hand: there is no sign-in in flight any more, so the next
    /// "New Live Folder…" starts a fresh one instead of pointing at a tab that has gone.
    func forget(authTab id: Tab.ID) {
        if pending?.tab == id { pending = nil }
    }

    // MARK: Fetching

    /// GitHub's limits belong to the account, not to a folder or a window, so one
    /// rate-limited reply holds every request made with that account's token until then.
    /// Keyed by token: another profile signed in to another account keeps going.
    package static var rateLimitedUntil: [String: Date] = [:]

    // MARK: The clock

    /// Started when a window opens. It ticks whether or not the profile has a live folder —
    /// the tick is a walk over the pinned rows, and arming it only when one exists would
    /// mean disarming it when the last one is deleted, in every window.
    func begin() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: LiveFolders.minimum, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick() }
        }
        timer?.tolerance = LiveFolders.minimum / 10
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

    /// The clock's tick, every `minimum`: a folder with a check still running refreshes each
    /// tick so its dot turns when CI does; every other folder waits out `interval`.
    private func tick() {
        let due = live().filter { id, q in
            // Only while Vane is in front: nobody is watching a dot turn from behind.
            NSApp.isActive && q.showsChecks && state.rows[id]?.values.contains { $0.checks == .pending } == true
                || GitHub.due(last: last[id], now: .now, every: LiveFolders.interval - LiveFolders.minimum / 2)
        }
        requestRefresh(due)
    }

    private func requestRefresh(_ requested: [UUID: LiveSource], force: Bool = false) {
        // Feeds need no sign-in: they refresh whether or not GitHub is connected.
        var requested = requested
        for (id, source) in requested {
            guard case .feed(let feed) = source else { continue }
            refreshFeed(id, feed, force: force)
            requested[id] = nil
        }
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
        state.rows[folder] = nil
        departures[folder] = nil
        state.failing.remove(folder)
        missed.remove(folder)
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
    private func live() -> [UUID: LiveSource] {
        var out: [UUID: LiveSource] = [:]
        for store in stores() {
            for entry in store.pins.entries {
                guard let folder = entry.folder, let source = folder.live else { continue }
                out[folder.id] = source
            }
        }
        return out
    }

    private func stores() -> [TabStore] {
        TabStore.all.filter { $0.profileID == profileID && !$0.isPrivate && !$0.isLittle }
    }

    /// Say it in a window of *this* profile. `Windows.current` is whatever is in front, which
    /// on a second profile's window is the wrong sidebar to slide a toast up in.
    package func say(_ text: String) {
        Toasts.show(text, icon: .symbol("bolt.horizontal"), in: stores().first { $0.window?.isKeyWindow == true } ?? stores().last)
    }

    private func refresh(_ folder: UUID, query: LiveSource, token: String?, force: Bool = false) {
        // A rate limit holds Refresh Now too: GitHub would only refuse it, and a refused
        // request can push the reset further out. Say when, rather than nothing.
        if let token, let until = Self.rateLimitedUntil[token], until > .now {
            if force {
                say("GitHub is rate-limiting Vane. Refresh again after \(until.formatted(date: .omitted, time: .shortened)).")
            }
            return
        }
        guard !busy.contains(folder),
              // Less a tenth: a tick lands a hair under a minute after the last refresh began.
              force || GitHub.due(last: last[folder], now: .now, every: LiveFolders.minimum * 0.9)
        else { return }
        // Signed out: the folders keep their rows, and the reason is said once rather than
        // every five minutes for the rest of the session.
        guard let token else {
            state.failing.insert(folder)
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
            var answer = response.answer
            if query.showsChecks, case .success(let prs) = answer {
                answer = .success(await LiveFolders.withChecks(prs, token: requestedToken))
            }
            defer { finished(folder, asked: query) }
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
                let fetchDetail: @Sendable (URL, String) async -> GitHub.Row? = { url, token in
                    guard case .success(let values) = await LiveFolders.ask(url, token: token, shape: {
                        GitHub.detail($0).map { [$0] }
                    }) else { return nil }
                    return values.first
                }
                details = await withTaskGroup(of: (String, GitHub.Row?).self) { group in
                    var result: [String: GitHub.Row] = [:]
                    for (index, row) in missing.enumerated() {
                        // At most four detail requests in flight per folder.
                        if index >= 4, let (finished, value) = await group.next() {
                            result[finished] = value
                        }
                        group.addTask {
                            guard let url = GitHub.detailURL(row) else { return (row, nil) }
                            return (row, await fetchDetail(url, detailToken))
                        }
                    }
                    for await (row, value) in group { result[row] = value }
                    return result
                }
                guard live()[folder] == query else { return }
            }
            guard credentialVersion == version, !signingOut else { return }
            receive(answer, for: folder, token: requestedToken, details: details, automatic: !force)
        }
    }

    /// A folder edited while its request was in the air had its own refresh turned away as
    /// busy, and this answer is to the old question: ask the new one now.
    private func finished(_ folder: UUID, asked: LiveSource) {
        busy.remove(folder)
        if let now = live()[folder], now != asked { refreshNow(folder) }
    }

    private func refreshFeed(_ folder: UUID, _ feed: FeedSource, force: Bool) {
        guard !busy.contains(folder),
              force || GitHub.due(last: last[folder], now: .now, every: LiveFolders.feedMinimum),
              let url = URL(string: feed.url) else { return }
        busy.insert(folder)
        last[folder] = .now
        Task {
            let answer = await Feeds.fetch(url, profileID: profileID)
            finished(folder, asked: .feed(feed))
            receive(answer, for: folder, feed: feed, automatic: !force)
        }
    }

    /// The first refresh in a row that reaches nothing says nothing and is asked again at the
    /// next tick: a Mac waking up refreshes before its Wi-Fi is back. The second one says so.
    private func retriesQuietly(_ trouble: GitHub.Trouble, _ folder: UUID, automatic: Bool) -> Bool {
        guard automatic, trouble == .offline, !failing.contains(folder), missed.insert(folder).inserted
        else { return false }
        last[folder] = nil
        return true
    }

    /// `receive`, for a feed: the same hold while the folder is mid fold/unfold, no token.
    func receive(_ answer: Result<Feeds.Parsed, GitHub.Trouble>, for folder: UUID, feed: FeedSource,
                 automatic: Bool = false) {
        // Edited or deleted while the reply was in the air: it answers a question nobody asks now.
        guard live()[folder] == .feed(feed) else { return }
        switch answer {
        case .failure(let trouble):
            if retriesQuietly(trouble, folder, automatic: automatic) { return }
            if state.failing.insert(folder).inserted { say(trouble.feedSays) }
        case .success(let parsed):
            let wait = (stores().map(\.folderDisclosureSettles).max() ?? 0) - ProcessInfo.processInfo.systemUptime
            if wait > 0 {
                holds &+= 1
                let generation = holds
                held[folder] = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, held[folder] == generation else { return }
                    held[folder] = nil
                    receive(answer, for: folder, feed: feed)
                }
                return
            }
            held[folder] = nil
            missed.remove(folder)
            state.failing.remove(folder)
            let entries = Feeds.newest(parsed).map {
                GitHub.PR(url: $0.url, title: $0.title, draft: false, repo: "", number: 0,
                          author: feed.site, date: $0.date)
            }
            apply(entries, to: folder, details: [:], feed: true)
        }
    }

    /// Renew before expiry; a rejection also allows one renewal/replacement and retry.
    /// Keeping this path testable verifies the same token selection used by folder refresh.
    func fetchAuthorized(_ query: LiveSource, token: String) async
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
                 details: [String: GitHub.Row] = [:], automatic: Bool = false) {
        // A sign-in may have completed after the request (or its retry) started. Neither
        // an old failure nor an old account's successful result belongs to that sign-in.
        guard let current = signIn else { state.failing.insert(folder); return }
        guard current.token == token else { return }
        switch answer {
        case .failure(let trouble):
            if retriesQuietly(trouble, folder, automatic: automatic) { return }
            credential.record(trouble: trouble, token: token)
            needsReconnect = credential.needsReconnect
            if state.failing.insert(folder).inserted { say(trouble.says) }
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
            missed.remove(folder)
            state.failing.remove(folder)
            apply(prs, to: folder, details: details)
        }
    }

    private func apply(_ prs: [GitHub.PR], to folder: UUID, details: [String: GitHub.Row], feed: Bool = false) {
        let found = prs.map(\.url)
        var mine = Set<String>()
        var hidden: [String] = []
        var goodbyes = Set<String>()
        var showing = false
        for store in stores() where store.pins.folder(folder) != nil {
            SharedTabs.flush()
            showing = true
            let record = store.pins.folder(folder)
            let owned = record?.owned ?? []
            let have = GitHub.mine(store.pins.children(of: folder).compactMap(store.rowURL),
                                   owned: owned, exact: feed)
            // Finish the previous window's reconciliation before reading the shared rows.
            // A dismissed pull request stays out in every presentation of the Space, and a
            // refresh never creates a second identity for an existing row.
            let gone = GitHub.dismissed(previous: record?.dismissed ?? [], owned: owned,
                                        have: have, want: found, exact: feed)
            for url in gone where !hidden.contains(url) { hidden.append(url) }
            let want = found.filter { !gone.contains($0) }
            mine.formUnion(want)
            let closing = departures[folder] ?? []
            var plan = GitHub.plan(have: have, want: want, closing: closing, exact: feed)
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
        // is written into every window, so both take the union — in one order (a feed's is the
        // order they were hidden in), so a refresh that found nothing new writes nothing at all.
        let taken = feed ? hidden : hidden.sorted()
        state.rows[folder] = GitHub.presentation(prs.filter { !hidden.contains($0.url) },
                                          goodbyes: goodbyes, previous: state.rows[folder] ?? [:],
                                          details: details, feed: feed)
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

    func row(of row: String, in folder: Folder) -> GitHub.Row? { state.row(of: row, in: folder) }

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

/// Only successful reads are retained. Startup Keychain failures must be retried rather
/// than turning an intact on-disk credential into a process-long signed-out state.
package struct LiveCredentialCache {
    private var hit: (login: String, token: String)?
    private(set) var grant: GitHubCredential?
    private var rejectedToken: String?
    var cached: (login: String, token: String)? { hit }
    var needsReconnect: Bool { rejectedToken != nil && rejectedToken == hit?.token }
    package private(set) var unavailableStatus: OSStatus?

    package init(login: String? = nil, token: String? = nil) {
        if let login, let token, let saved = GitHubCredential.restore(token) {
            grant = saved
            hit = (login, saved.accessToken)
        }
    }

    package mutating func read(_ load: () -> Passwords.CredentialRead) -> (login: String, token: String)? {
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

    package mutating func replacement(after rejected: String,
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
}
