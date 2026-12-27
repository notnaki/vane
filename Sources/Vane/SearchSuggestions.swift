import Foundation

/// Live query completions from the current search engine, for the address bar.
///
/// PRIVACY — read this before turning it on anywhere.
/// Every other suggestion in this browser is computed from the user's own SQLite file and
/// never leaves the machine. This one is different in kind: it sends what is being typed,
/// keystroke by keystroke, to a third party that logs it. That is the entire trade — the
/// address bar gets noticeably better at guessing, and in exchange the search engine sees
/// the half-typed thoughts the user never pressed Return on. It is not a small trade, so:
///
///   * `enabled` is off unless the user turns it on. No "helpful" default, no first-run
///     opt-out flow that everyone clicks through.
///   * A private window never asks, at all. Private browsing that phones home per keystroke
///     is not private browsing.
///   * Anything that could be a url, a host, a file path or a credential is withheld even
///     when the feature is on — `looksLikeURL` is deliberately over-eager. A false positive
///     costs one missing completion list; a false negative hands an internal hostname or a
///     pasted password to Bing.
///   * The request goes out on an ephemeral session: no cookies sent, none stored, no cache,
///     so consecutive queries are not trivially linkable to each other or to the user's
///     logged-in session with that engine.
///
/// ponytail: raw endpoint urls and JSONSerialization, no Codable models — these are two
/// array shapes between them and the engines have never versioned them. Ceiling: an engine
/// that changes shape degrades to "no completions", never to a crash.
@MainActor package enum SearchSuggestions {

    /// Swapped out by `check()` so the assertions never touch the user's real preferences.
    package static var defaults = UserDefaults.vane

    /// OFF by default — see the privacy note above. `object(forKey:)` is not consulted
    /// because there is no third state: absent means off, which is what `bool` returns.
    package static var enabled: Bool {
        get { defaults.bool(forKey: "searchSuggestions") }
        set { defaults.set(newValue, forKey: "searchSuggestions") }
    }

    /// Hard cap on completions. The address bar shows a handful; asking for more only
    /// widens what gets sent back and how much of the screen the list eats.
    package static let limit = 8
    /// Long enough that a fast typist's middle keystrokes never reach the wire, short
    /// enough that the list feels like it is keeping up.
    static let debounce = Duration.milliseconds(150)
    /// A completion that lands after the user finished typing is worthless, so failing
    /// fast is better than being right late.
    static let timeout: TimeInterval = 2

    // MARK: - Endpoints

    /// The two JSON shapes in the wild, both verified against live responses:
    ///   `.phrases`    → `[{"phrase":"swift concurrency"}, …]`            (DuckDuckGo)
    ///   `.openSearch` → `["swift conc", ["swift concurrency", …], …]`    (everyone else)
    package enum Shape { case phrases, openSearch }

    /// engine id → (endpoint prefix, response shape). An engine that is missing here — Kagi,
    /// which has no public completion endpoint, and every custom engine the user adds — is
    /// not an error: it simply has no completions, and `fetch` returns an empty array.
    package static let endpoints: [String: (prefix: String, shape: Shape)] = [
        "duckduckgo": ("https://duckduckgo.com/ac/?q=", .phrases),
        // UTF-8 both ways for Google: by default it may answer in Latin-1, which is not JSON.
        "google":     ("https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q=", .openSearch),
        "bing":       ("https://api.bing.com/osjson.aspx?query=", .openSearch),
        "brave":      ("https://search.brave.com/api/suggest?q=", .openSearch),
        "ecosia":     ("https://ac.ecosia.org/autocomplete?type=list&q=", .openSearch),
    ]

    /// Nothing is trusted about the body beyond "it is JSON": every cast is optional and
    /// every failure is an empty list.
    package static func parse(_ data: Data, engine id: String) -> [String] {
        guard let shape = endpoints[id]?.shape,
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let phrases: [String]
        switch shape {
        case .phrases:
            phrases = ((json as? [[String: Any]]) ?? []).compactMap { $0["phrase"] as? String }
        case .openSearch:
            // Element 0 echoes the query and later elements are engine-specific metadata
            // (Google ships a `google:suggestsubtypes` dictionary); only element 1 matters.
            phrases = ((json as? [Any])?.dropFirst().first as? [String]) ?? []
        }
        return Array(phrases.filter { !$0.isEmpty }.prefix(limit))
    }

    // MARK: - The privacy gate

    /// Everything that must be true before a keystroke is allowed to leave the machine.
    /// `isPrivate` is a parameter rather than global state because only the window knows.
    package static func shouldSend(_ query: String, isPrivate: Bool = false) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Two characters matches what Store.suggest already refuses to act on, and an empty
        // field is the one case where an outbound request would be pure telemetry.
        guard enabled, !isPrivate, q.count >= 2 else { return false }
        return !looksLikeURL(q)
    }

    /// Over-eager on purpose. The cheap explicit tests catch what the address bar would
    /// happily search for anyway — an email address, a pasted `user:pass@host`, an absolute
    /// path that does not exist on this machine — and the last line reuses the address bar's
    /// own decision table, so localhost, bare IPs, `host:port` and any real hostname are all
    /// withheld without a second copy of that logic living here.
    static func looksLikeURL(_ s: String) -> Bool {
        if s.contains("://") || s.contains("@") { return true }
        if s.hasPrefix("/") || s.hasPrefix("~/") { return true }
        // `name:something`, as Chrome does: the start of an address. With a space after it, it is
        // a search again (`site:example.com shoes`, `3:10 to Yuma`), but not a path: `nas:/My Files`.
        let word = s.prefix { !$0.isWhitespace }
        if word.dropLast().contains(":"),
           word.endIndex == s.endIndex || word.contains("/") || word.contains("\\") { return true }
        return Search.url(for: s) != Search.search(s)
    }

    // MARK: - Fetch

    /// Ephemeral, so a completion request carries no cookie and leaves none behind.
    private static let sessions = ProfileSessions {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.httpShouldSetCookies = false
        return c
    }

    /// "Which query is newest", per caller. The in-flight Task is cancelled when a newer
    /// query arrives, but cancellation is cooperative and a socket read that already
    /// completed cannot be un-completed — so the token is what actually guarantees a stale
    /// body is dropped instead of overwriting a newer list.
    ///
    /// Per caller, because "newer" only means something within one address bar: shared by
    /// every window, typing in one cancelled and discarded the other's suggestions.
    package struct Latest {
        private var counter = 0
        package init() {}
        package private(set) var current: [AnyHashable: Int] = [:]
        package mutating func stamp(_ owner: AnyHashable) -> Int {
            counter += 1
            current[owner] = counter
            return counter
        }
        package func isCurrent(_ token: Int, for owner: AnyHashable) -> Bool { current[owner] == token }
        /// Forget a caller whose newest query has finished, so closed windows leave nothing.
        package mutating func finish(_ token: Int, for owner: AnyHashable) {
            if current[owner] == token { current[owner] = nil }
        }
    }
    private static var latest = Latest()
    private static var inFlight: [AnyHashable: Task<[String], Never>] = [:]
    /// The owner of a caller that does not name one.
    package static let sharedOwner: AnyHashable = "shared"

    package static func stamp(_ owner: AnyHashable = sharedOwner) -> Int { latest.stamp(owner) }
    package static func isCurrent(_ token: Int, for owner: AnyHashable = sharedOwner) -> Bool {
        latest.isCurrent(token, for: owner)
    }

    /// Completions for `query` from the current engine. Empty — never a throw — for a
    /// suppressed query, an engine with no endpoint, a timeout, a broken body, or a
    /// response that a newer query has already made stale.
    static func fetch(_ query: String, isPrivate: Bool = false, owner: AnyHashable = sharedOwner,
                      profileID: UUID = ProfileManager.defaultID,
                      using requestSession: URLSession? = nil,
                      debounceSleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async -> [String] {
        guard !Task.isCancelled, shouldSend(query, isPrivate: isPrivate) else { return [] }
        let id = Search.current.id
        guard let endpoint = endpoints[id],
              let url = URL(string: endpoint.prefix + encode(query)) else { return [] }

        let token = stamp(owner)
        inFlight[owner]?.cancel()
        let task = Task { () -> [String] in
            // The debounce sits inside the cancellable Task, so a keystroke superseded
            // within the window never opens a connection at all.
            try? await debounceSleep(debounce)
            guard !Task.isCancelled, Search.current.id == id,
                  shouldSend(query, isPrivate: isPrivate),
                  let (data, _) = try? await (requestSession ?? sessions.session(for: profileID)).data(from: url) else { return [] }
            return parse(data, engine: id)
        }
        inFlight[owner] = task
        // This task is unstructured, so cancellation of the bar's originating task
        // must explicitly cancel both its debounce and any active URLSession request.
        let phrases = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        let current = isCurrent(token, for: owner)
        if current { inFlight[owner] = nil; latest.finish(token, for: owner) }
        guard !Task.isCancelled, current, Search.current.id == id,
              shouldSend(query, isPrivate: isPrivate) else { return [] }
        return phrases
    }

    /// RFC 3986 unreserved set, same rule as Search.encode — a query holding & or # must
    /// not be able to rewrite the endpoint url.
    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
    }

    // MARK: - Merge

    /// Run history and online completions independently. Publish either source as it
    /// arrives, then merge local pages first without holding online results behind a scan.
    static func stream(_ query: String,
                       local: @escaping @MainActor @Sendable () async -> [Suggestion],
                       remote: @escaping @MainActor @Sendable () async -> [String],
                       arrived: @MainActor (_ local: Bool, _ remote: Bool) -> Void = { _, _ in },
                       publish: @MainActor ([Suggestion]) -> Void) async {
        enum Result: Sendable {
            case local([Suggestion])
            case remote([String])
        }
        await withTaskGroup(of: Result.self) { group in
            group.addTask { .local(await local()) }
            group.addTask { .remote(await remote()) }
            var saved: [Suggestion] = []
            var phrases: [String] = []
            var localIn = false, remoteIn = false
            for await result in group {
                guard !Task.isCancelled else { group.cancelAll(); return }
                switch result {
                case .local(let rows): saved = rows; localIn = true
                case .remote(let rows): phrases = rows; remoteIn = true
                }
                // In the same turn as the rows, so a reader never sees a half marked in
                // before its rows are, or an empty answer mistaken for one still coming.
                arrived(localIn, remoteIn)
                publish(merge(query, local: saved, remote: phrases))
            }
        }
    }

    /// The pure half, so `check()` can prove the de-duplication with no network.
    ///
    /// A remote completion is expressed as an ordinary `Suggestion`: `title` is the phrase,
    /// `url` is where pressing Return on it goes, and `completion` is true — the one field
    /// that separates "a search you have not run yet" from "a page you have been to", which
    /// is what lets the command bar draw a magnifying glass here and a clock there.
    package static func merge(_ query: String, local: [Suggestion], remote: [String]) -> [Suggestion] {
        // A results page you visited is a search, not a place: "aa - Google'da Ara" becomes
        // the phrase "aa" — when the phrase is what matched, not the engine's url ("goo").
        // Two pages with the same title on the same host look identical in the bar, so only
        // the better-ranked one is kept.
        let match = SearchMatch(query)
        var pages: [Suggestion] = [], phrases: [String] = [], looks = Set<String>()
        for s in local {
            if !s.bookmarked, let phrase = searchedPhrase(s.url), match.score(phrase, fuzzy: false) != nil {
                phrases.append(phrase); continue
            }
            let host = URL(string: s.url)?.host.map(key) ?? key(s.url)
            if s.title.isEmpty || looks.insert(key(s.title) + "\n" + host).inserted { pages.append(s) }
        }
        var seen = Set(pages.flatMap { [key($0.title), key($0.url)] })
        seen.insert(key(query))          // never offer back exactly what was typed
        func searches(_ list: [String], into out: inout [Suggestion]) {
            for phrase in list {
                guard out.count < limit, let u = Search.search(phrase) else { continue }
                // Both keys: the phrase against local titles, and the url it would open against
                // local urls — otherwise two rows could share an id, which ForEach cannot draw.
                let fresh = seen.insert(key(phrase)).inserted
                guard seen.insert(key(u.absoluteString)).inserted, fresh else { continue }
                out.append(Suggestion(url: u.absoluteString, title: phrase, bookmarked: false,
                                      completion: true))
            }
        }
        // History leads but never takes every slot: the engine's completions (and your own
        // past searches) get the rest, and the remaining history follows them — still listed,
        // so no row vanishes when the engine answers and inline completion sees all of it.
        var out = Array(pages.prefix(localShare))
        searches(phrases + remote, into: &out)
        out += pages.dropFirst(localShare)
        return out
    }

    /// How many history rows lead before searches get a turn.
    nonisolated static let localShare = 4

    /// The phrase a visited results page of the current engine searched for, if it is one.
    static func searchedPhrase(_ url: String) -> String? {
        guard let page = URLComponents(string: url),
              let probe = Search.search("vane"), let template = URLComponents(url: probe, resolvingAgainstBaseURL: false),
              page.host == template.host, page.path == template.path,
              let name = template.queryItems?.first(where: { $0.value == "vane" })?.name,
              // Form encoding: "+" is a space, a real plus arrives as %2B.
              let phrase = page.percentEncodedQueryItems?.first(where: { $0.name == name })?.value?
                  .replacingOccurrences(of: "+", with: " ").removingPercentEncoding?
                  .trimmingCharacters(in: .whitespaces), !phrase.isEmpty else { return nil }
        return phrase
    }

    /// "https://www.Example.com/" and "example.com" are the same row to a user.
    nonisolated static func key(_ s: String) -> String {
        var t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["https://", "http://"] where t.hasPrefix(p) { t.removeFirst(p.count) }
        if t.hasPrefix("www.") { t.removeFirst(4) }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }
}
