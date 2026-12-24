import vane
import Foundation

/// Shift+Return's network half: fetch DuckDuckGo's results page and pick the first organic
/// result. Runs only after Return, never while typing; `InstantLinks.targets` (in `vane`)
/// reaches it through `CommandsHooks.topResult`.
extension InstantLinks {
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
    private static let sessions = ProfileSessions {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.httpShouldSetCookies = false
        c.httpAdditionalHeaders = ["User-Agent": userAgent]
        return c
    }

    /// The top organic result for `query`, or nil for a suppressed query, a request that
    /// failed or timed out, a body that does not parse, or a link that does not validate.
    /// Never a guess.
    ///
    /// The `statusCode == 200` line is load-bearing, not ceremony: the endpoint answers a
    /// too-fast caller with `202` and a CAPTCHA page that parses to nothing anyway, and
    /// checking the code turns that into an obvious no rather than a mysterious one.
    static func topResult(for query: String, isPrivate: Bool = false, profileID: UUID = ProfileManager.defaultID,
                          using requestSession: URLSession? = nil) async -> URL? {
        guard shouldResolve(query, isPrivate: isPrivate),
              let url = URL(string: endpoint + encode(query)) else { return nil }
        guard let (data, response) = try? await (requestSession ?? sessions.session(for: profileID)).data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return nil }
        return extract(html)
    }

    /// RFC 3986 unreserved set, same rule as Search.encode — a query holding & or # must
    /// not be able to rewrite the endpoint url.
    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
    }
}
