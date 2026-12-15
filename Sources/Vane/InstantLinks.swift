import Foundation

/// Shift+Return opens DuckDuckGo's first organic result, regardless of the selected engine.
/// A cookie-free HTML resolver falls back to DuckDuckGo's results page on failure.
/// Resolution never runs while typing or privately.
/// Comma-separated input resolves several queries, one tab each.
@MainActor package enum InstantLinks {

    /// Swapped out by `check()` so the assertions never touch the user's real preferences.
    package static var defaults = UserDefaults.vane

    /// ON by default, unlike remote suggestions. The gesture *is* the consent: a user who
    /// never presses Shift+Return never sends a byte, and a user who does has asked for
    /// exactly this. `object(forKey:)` is consulted because absent must mean on, and
    /// `bool(forKey:)` returns false for absent.
    package static var enabled: Bool {
        get { defaults.object(forKey: "instantLinks") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "instantLinks") }
    }

    /// Bound background resolution before falling back to the ordinary results page.
    static let timeout: TimeInterval = 6

    /// Instant Links has a fixed provider; ordinary Return still uses Search.current.
    static let provider = Search.builtIn.first { $0.id == "duckduckgo" }!

    static let endpoint = "https://html.duckduckgo.com/html/?q="

    /// The endpoint tailors its markup to the agent and has served nothing at all to some.
    /// Same string WebKit sends, so what we parse is what the user would have seen.
    package nonisolated static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Hosts that are never an answer: a redirector we failed to unwrap, a settings link,
    /// an ad hop. If the top result really is duckduckgo.com the user can search for it.
    static let engineHosts = ["duckduckgo.com", "duck.com", "duckduckgo.co"]

    // MARK: - Splitting a multi-query input

    /// `swift docs, hacker news, weather` → three queries, three tabs.
    ///
    /// Comma, because that is what Arc uses and what a user typing a list already reaches
    /// for. A quoted segment protects its commas, so `"san francisco, ca" weather` stays
    /// one query. The quotes are left in the query rather than stripped: they are also a
    /// phrase operator on every engine, and a user who typed them meant them.
    ///
    /// Empty and whitespace-only segments are dropped, so a trailing comma — which is what
    /// a half-typed list looks like — costs nothing.
    package static func split(_ input: String) -> [String] {
        var out: [String] = []
        var segment = ""
        var quoted = false
        for c in input {
            if c == "\"" { quoted.toggle(); segment.append(c) }
            else if c == "," && !quoted { out.append(segment); segment = "" }
            else { segment.append(c) }
        }
        out.append(segment)                        // an unterminated quote keeps its tail
        return out.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    // MARK: - The gate

    /// Respect the preference, private-window boundary, and ordinary URL/bang checks.
    package static func shouldResolve(_ query: String, isPrivate: Bool = false) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !isPrivate, !q.isEmpty, Bangs.unknown(q) == nil else { return false }
        return Search.url(for: q) == Search.search(q)
    }

    // MARK: - Extraction

    /// The first organic result in a DuckDuckGo HTML results body, or nil.
    ///
    /// nil is a perfectly good answer — the caller opens the results page instead. Every
    /// branch below prefers nil to a link it is not sure about, because a wrong tab is
    /// worse than a results page.
    package static func extract(_ html: String) -> URL? {
        // Each result row opens `<div class="result …">`. Splitting on that is all the
        // structure this page needs; the chunk that follows runs past the row's end, but
        // the row's own `result__a` is the first one in it, so "first match wins" is right.
        for chunk in html.components(separatedBy: "<div class=\"result").dropFirst() {
            let classes = chunk.prefix { $0 != "\"" }
            // `result` has to have been a whole class token. Without this, the row's inner
            // `result__extras` / `result__body` divs match too and an ad row's skip could
            // be undone by its own children.
            guard classes.isEmpty || classes.first == " " else { continue }
            // Ads and sponsored rows carry a modifier class. Skipping the row (not just
            // the link) is what keeps the ad's own children from being reconsidered.
            guard !classes.contains("--ad"), !classes.contains("sponsored") else { continue }
            guard let href = anchor(class: "result__a", in: chunk),
                  let url = validate(unwrap(href)) else { continue }
            return url
        }
        return nil
    }

    /// The href of the first anchor carrying `class`. Bounded to that one tag — `<` before
    /// and `>` after — so an attribute order of `href` then `class` cannot make this return
    /// the *next* link's url, which is the one failure mode that would be silent.
    static func anchor(class name: String, in html: some StringProtocol) -> String? {
        guard let c = html.range(of: "class=\"\(name)\""),
              let open = html[..<c.lowerBound].lastIndex(of: "<"),
              let close = html[c.upperBound...].firstIndex(of: ">") else { return nil }
        let tag = html[open...close]
        guard let h = tag.range(of: "href=\"") else { return nil }
        return String(tag[h.upperBound...].prefix { $0 != "\"" })
    }

    /// Absolutises and un-redirects an href.
    ///
    /// DuckDuckGo wraps some results as `/l/?uddg=<the real url>&rut=…` (and the `&` comes
    /// back HTML-escaped). Following it here rather than letting the tab do it means the
    /// history row and the address bar show the destination, not the hop.
    package static func unwrap(_ href: String) -> URL? {
        var s = href.replacingOccurrences(of: "&amp;", with: "&")
        if s.hasPrefix("//") { s = "https:" + s }
        else if s.hasPrefix("/") { s = "https://duckduckgo.com" + s }
        guard let c = URLComponents(string: s) else { return nil }
        // queryItems percent-decodes for us, so the wrapped url comes back whole.
        if let inner = c.queryItems?.first(where: { $0.name == "uddg" })?.value {
            return URL(string: inner)
        }
        return c.url
    }

    /// The last line of defence: absolute http(s), a real host, not the engine's own.
    package static func validate(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), host.contains(".") else { return nil }
        // Any duckduckgo host means we are still inside the engine — an unwrapped
        // redirector, a `y.js` ad hop, a "settings" link — not a result.
        guard !engineHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return url
    }

    // MARK: - Fetch

    /// Ephemeral, so a resolution carries no cookie and leaves none behind.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.httpShouldSetCookies = false
        c.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: c)
    }()

    /// The top organic result for `query`, or nil for a suppressed query, a request that
    /// failed or timed out, a body that does not parse, or a link that does not validate.
    /// Never a guess.
    ///
    /// The `statusCode == 200` line is load-bearing, not ceremony: the endpoint answers a
    /// too-fast caller with `202` and a CAPTCHA page that parses to nothing anyway, and
    /// checking the code turns that into an obvious no rather than a mysterious one.
    static func topResult(for query: String, isPrivate: Bool = false,
                          using requestSession: URLSession? = nil) async -> URL? {
        guard shouldResolve(query, isPrivate: isPrivate),
              let url = URL(string: endpoint + encode(query)) else { return nil }
        guard let (data, response) = try? await (requestSession ?? session).data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return nil }
        return extract(html)
    }

    /// One url per query, in the order typed. Eligible searches fall back to DuckDuckGo's
    /// results page. Addresses and bangs keep their ordinary destinations, as do all
    /// inputs when Instant Links is disabled or the window is private.
    ///
    /// Sequential, and that is not laziness for its own sake: resolving three queries in a
    /// TaskGroup was measured against the live endpoint and DuckDuckGo answered the burst
    /// with `202` and a CAPTCHA page, so two of the three fell back. One at a time, the same
    /// three all resolved. ponytail: ceiling is that a five-query input takes five round
    /// trips and may still trip the limiter — at which point the extra tabs open on their
    /// DuckDuckGo results pages.
    static func targets(for input: String, isPrivate: Bool = false,
                        using requestSession: URLSession? = nil) async -> [URL] {
        // Worked out up front: every query already has an answer before a single request
        // goes out, which is what makes "fall back" a one-liner instead of a code path.
        let planned = split(input).compactMap { q -> (String, URL, Bool)? in
            guard let ordinary = Search.url(for: q) else { return nil }
            let resolve = shouldResolve(q, isPrivate: isPrivate)
            let fallback = resolve ? (Search.search(q, using: provider) ?? ordinary) : ordinary
            return (q, fallback, resolve)
        }
        var out: [URL] = []
        for (query, fallback, resolve) in planned {
            let result = resolve ? await topResult(for: query, isPrivate: isPrivate,
                                                  using: requestSession) : nil
            out.append(result ?? fallback)
        }
        return out
    }

    /// RFC 3986 unreserved set, same rule as Search.encode — a query holding & or # must
    /// not be able to rewrite the endpoint url.
    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
    }
}
