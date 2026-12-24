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
    package static let timeout: TimeInterval = 6

    /// Instant Links has a fixed provider; ordinary Return still uses Search.current.
    static let provider = Search.builtIn.first { $0.id == "duckduckgo" }!

    package static let endpoint = "https://html.duckduckgo.com/html/?q="

    /// The endpoint tailors its markup to the agent and has served nothing at all to some.
    /// Same string WebKit sends, so what we parse is what the user would have seen.
    package nonisolated static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Hosts that are never an answer: a redirector we failed to unwrap, a settings link,
    /// an ad hop. If the top result really is duckduckgo.com the user can search for it.
    package static let engineHosts = ["duckduckgo.com", "duck.com", "duckduckgo.co"]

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
    /// A comma inside a number ("1,000 usd", "1,5 euro") or inside one address is not a list's.
    package static func split(_ input: String) -> [String] {
        let whole = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !whole.contains(where: \.isWhitespace), whole.components(separatedBy: "://").count < 3,
           Search.isExplicitNavigation(whole),
           !whole.split(separator: ",").allSatisfy({ Search.isExplicitNavigation(String($0)) }) { return [whole] }
        let characters = Array(input)
        func isNumber(_ i: Int) -> Bool { characters.indices.contains(i) && characters[i].isNumber }
        var out: [String] = []
        var segment = ""
        var quoted = false
        for (i, c) in characters.enumerated() {
            if c == "\"" { quoted.toggle(); segment.append(c) }
            else if c == ",", !quoted, !(isNumber(i - 1) && isNumber(i + 1)) { out.append(segment); segment = "" }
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
    static func targets(for input: String, isPrivate: Bool = false, profileID: UUID = ProfileManager.defaultID,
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
            let result = resolve ? await CommandsHooks.topResult(query, isPrivate, profileID,
                                                                requestSession) : nil
            out.append(result ?? fallback)
        }
        return out
    }
}
