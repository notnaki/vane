import Foundation

/// A bang is a `SearchEngine` with a keyword where its id would be — same record, same
/// `%s` template, same `home`, same encoder, same `Codable` shape.
///
/// ponytail: this is the whole reconciliation with "custom engines already act as bangs by
/// id". There is no second type, no second persistence format and no second resolver. A
/// bang and an engine differ only in *which list* they live in, and that is the difference
/// that matters: engines show up in the Search Engine picker and can be `Search.current`,
/// bangs do not and cannot. Same data, two lists, one lookup.
package typealias Bang = SearchEngine

extension SearchEngine {
    /// Reads better than `.init(id:name:queryTemplate:)` in a forty-row table.
    package init(bang: String, _ name: String, _ template: String) {
        self.init(id: bang, name: name, queryTemplate: template)
    }

    /// The bang spelling of `id`, so call sites do not have to pretend a keyword is an id.
    package var keyword: String { id }
}

/// `!gh swift concurrency` → GitHub. `swift concurrency !gh` → the same place.
///
/// WHY THIS EXISTS AT ALL. Until Google became the default engine, Vane shipped no bang
/// table: an unrecognised bang was handed to the current engine intact, and that was the
/// right answer *only* because DuckDuckGo resolves thousands of its own server-side. On
/// Google, `!gh swift` is a literal search for the string "!gh swift". Changing the default
/// engine broke a feature nobody had written down, so the feature is written down here.
///
/// The table covers developer tools and everyday sites, rather than mirroring DuckDuckGo's
/// index. Some sites render search client-side, require sign-in, or challenge automated
/// requests. These shortcuts navigate directly to each site's search using its own session.
///
/// ponytail: no bang *index*, no download, no update channel. A table compiled in, plus
/// whatever the user adds. Ceiling: the table goes stale and a site changes its query
/// parameter — which is why `Bangs.add` exists, so a user can fix one without a release.
@MainActor package enum Bangs {

    // MARK: - The table

    /// Direct site search routes. `%s` is the percent-encoded query.
    ///
    /// A few of these are jumps rather than searches, because the site has no server-side
    /// search worth pointing at: `!man` uses manpages.debian.org's `/jump`, `!brew` goes
    /// straight to the formula page (and 404s on a name that is not a formula), and `!w`
    /// / `!dict` / `!aw` use MediaWiki's search box, which lands on the article when the
    /// query names one exactly and shows results when it does not.
    package static let builtIn: [Bang] = [
        // Engines. `!g`, `!ddg` and `!b` are here rather than left to engine-id matching so
        // that `!b` is unambiguously Bing — as an id prefix it also matches "brave".
        .init(bang: "g",        "Google",           "https://www.google.com/search?q=%s"),
        .init(bang: "ddg",      "DuckDuckGo",       "https://duckduckgo.com/?q=%s"),
        .init(bang: "b",        "Bing",             "https://www.bing.com/search?q=%s"),

        // Development.
        .init(bang: "gh",       "GitHub",           "https://github.com/search?q=%s"),
        .init(bang: "gitlab",   "GitLab",           "https://gitlab.com/search?search=%s"),
        .init(bang: "devto",    "DEV.to",           "https://dev.to/search?q=%s"),
        .init(bang: "gist",     "GitHub Gist",      "https://gist.github.com/search?q=%s"),
        .init(bang: "mdn",      "MDN",              "https://developer.mozilla.org/en-US/search?q=%s"),
        .init(bang: "npm",      "npm",              "https://www.npmjs.com/search?q=%s"),
        .init(bang: "pypi",     "PyPI",             "https://pypi.org/search/?q=%s"),
        .init(bang: "crates",   "crates.io",        "https://crates.io/search?q=%s"),
        .init(bang: "docsrs",   "docs.rs",          "https://docs.rs/releases/search?query=%s"),
        .init(bang: "go",       "Go Packages",      "https://pkg.go.dev/search?q=%s"),
        .init(bang: "docker",   "Docker Hub",       "https://hub.docker.com/search?q=%s"),
        .init(bang: "man",      "Man Pages",        "https://manpages.debian.org/jump?q=%s"),
        .init(bang: "brew",     "Homebrew",         "https://formulae.brew.sh/formula/%s"),
        .init(bang: "cheat",    "cheat.sh",         "https://cheat.sh/%s"),
        .init(bang: "caniuse",  "Can I Use",        "https://caniuse.com/?search=%s"),
        .init(bang: "rfc",      "RFC Editor",       "https://www.rfc-editor.org/search/?q=%s"),

        // Reference.
        .init(bang: "w",        "Wikipedia",        "https://en.wikipedia.org/w/index.php?search=%s"),
        .init(bang: "wa",       "Wolfram Alpha",    "https://www.wolframalpha.com/input?i=%s"),
        .init(bang: "dict",     "Wiktionary",       "https://en.wiktionary.org/w/index.php?search=%s"),
        .init(bang: "ud",       "Urban Dictionary", "https://www.urbandictionary.com/define.php?term=%s"),
        .init(bang: "scholar",  "Google Scholar",   "https://scholar.google.com/scholar?q=%s"),
        .init(bang: "arxiv",    "arXiv",            "https://arxiv.org/search/?query=%s&searchtype=all"),
        .init(bang: "aw",       "Arch Wiki",        "https://wiki.archlinux.org/index.php?search=%s"),

        // Tools.
        .init(bang: "tr",       "Google Translate", "https://translate.google.com/?sl=auto&tl=en&op=translate&text=%s"),
        .init(bang: "maps",     "Google Maps",      "https://www.google.com/maps/search/%s"),
        .init(bang: "osm",      "OpenStreetMap",    "https://www.openstreetmap.org/search?query=%s"),
        .init(bang: "archive",  "Wayback Machine",  "https://web.archive.org/web/*/%s"),
        .init(bang: "gimg",     "Google Images",    "https://www.google.com/search?q=%s&udm=2"),
        .init(bang: "emoji",    "Emojipedia",       "https://emojipedia.org/search?q=%s"),
        .init(bang: "unicode",  "Unicode Explorer", "https://unicode-explorer.com/search/?q=%s"),

        // Media.
        .init(bang: "yt",       "YouTube",          "https://www.youtube.com/results?search_query=%s"),
        .init(bang: "steam",    "Steam",            "https://store.steampowered.com/search/?term=%s"),
        .init(bang: "spotify",  "Spotify",          "https://open.spotify.com/search/%s"),
        .init(bang: "twitch",   "Twitch",           "https://www.twitch.tv/search?term=%s"),
        .init(bang: "tiktok",   "TikTok",           "https://www.tiktok.com/search?q=%s"),
        .init(bang: "imdb",     "IMDb",             "https://www.imdb.com/find/?q=%s"),
        .init(bang: "soundcloud", "SoundCloud",      "https://soundcloud.com/search?q=%s"),
        .init(bang: "vimeo",    "Vimeo",            "https://vimeo.com/search?q=%s"),
        .init(bang: "letterboxd", "Letterboxd",      "https://letterboxd.com/search/%s/"),

        // Reading and design.
        .init(bang: "goodreads", "Goodreads",        "https://www.goodreads.com/search?q=%s"),
        .init(bang: "medium",   "Medium",           "https://medium.com/search?q=%s"),
        .init(bang: "dribbble", "Dribbble",         "https://dribbble.com/search/%s"),
        .init(bang: "behance",  "Behance",          "https://www.behance.net/search/projects?search=%s"),
        .init(bang: "unsplash", "Unsplash",         "https://unsplash.com/s/photos/%s"),
        .init(bang: "pexels",   "Pexels",           "https://www.pexels.com/search/%s/"),

        // Shopping.
        .init(bang: "a",        "Amazon",           "https://www.amazon.com/s?k=%s"),
        .init(bang: "ebay",     "eBay",             "https://www.ebay.com/sch/i.html?_nkw=%s"),
        .init(bang: "etsy",     "Etsy",             "https://www.etsy.com/search?q=%s"),
        .init(bang: "target",   "Target",           "https://www.target.com/s?searchTerm=%s"),

        // Social.
        .init(bang: "hn",       "Hacker News",      "https://hn.algolia.com/?q=%s"),
        .init(bang: "r",        "Reddit",           "https://www.reddit.com/search/?q=%s"),
        .init(bang: "x",        "X",                "https://x.com/search?q=%s"),
        .init(bang: "bluesky",  "Bluesky",          "https://bsky.app/search?q=%s"),
        .init(bang: "pinterest", "Pinterest",        "https://www.pinterest.com/search/pins/?q=%s"),
        .init(bang: "lobsters", "Lobsters",         "https://lobste.rs/search?q=%s"),
    ]

    // MARK: - User-defined bangs

    /// The same defaults object `Search` uses, so `check()` swapping one swaps both and a
    /// bang assertion can never touch the user's real list.
    package static var defaults: UserDefaults {
        get { Search.defaults }
        set { Search.defaults = newValue }
    }

    /// Persisted as `[SearchEngine]` under its own key — a separate list from
    /// `customSearchEngines` precisely so a user's bang never appears in the Search Engine
    /// picker and can never become `Search.current` by accident.
    package static var custom: [Bang] {
        get { Search.stored("customBangs") }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "customBangs") }
    }

    /// What `add` decided. `.accepted` still carries what happened, because "I replaced the
    /// one you already had" and "this now overrides a built-in" are both things a settings
    /// screen should be able to say out loud instead of silently doing.
    package enum AddResult: Equatable {
        case accepted(replaced: Bool, shadows: Bool)
        case rejected(String)
    }

    /// Validates, normalises and stores. The keyword may be typed with or without its `!`
    /// and is stored without one, lowercased — otherwise `!GH` and `!gh` would be two rows
    /// and only one of them would ever fire.
    ///
    /// Rejection returns the reason as a sentence rather than a bool, because the caller is
    /// a text field and the user needs to know which of four things was wrong.
    @discardableResult
    package static func add(_ bang: Bang) -> AddResult {
        let keyword = normalise(bang.keyword)
        guard !keyword.isEmpty else { return .rejected("A bang needs a keyword.") }
        guard !keyword.contains(where: \.isWhitespace) else {
            return .rejected("A bang keyword cannot contain spaces.")
        }
        let template = bang.queryTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard template.components(separatedBy: "%s").count == 2 else {
            return .rejected("The address needs exactly one %s where the search words go.")
        }
        // Substituting a probe is the only honest parse test: the raw template contains %s,
        // which is not a legal percent-escape, so URL(string:) rejects it before it is filled.
        guard let probe = URL(string: template.replacingOccurrences(of: "%s", with: "vane")),
              let scheme = probe.scheme?.lowercased(), probe.host != nil else {
            return .rejected("That address does not parse once the search words are filled in.")
        }
        // http/https only. A bang is a keystroke away from an address bar; a javascript: or
        // file: template with a %s in it is a hole, not a feature.
        guard scheme == "http" || scheme == "https" else {
            return .rejected("A bang address has to be http or https.")
        }
        guard Search.validTemplate(template) else {
            return .rejected("A bang address cannot include a username or password.")
        }
        let name = bang.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = custom
        let replaced = list.contains { $0.keyword == keyword }
        list.removeAll { $0.keyword == keyword }
        list.append(.init(bang: keyword, name.isEmpty ? "!" + keyword : name, template))
        custom = list
        return .accepted(replaced: replaced, shadows: builtIn.contains { $0.keyword == keyword })
    }

    /// Accepts `gh` or `!gh`, same as `add`.
    package static func remove(_ keyword: String) {
        let k = normalise(keyword)
        custom = custom.filter { $0.keyword != k }
    }

    /// Back to the shipped table only. Deliberately not "restore defaults" — it never
    /// touches search engines, only the user's own bangs.
    package static func reset() { defaults.removeObject(forKey: "customBangs") }

    package static func normalise(_ keyword: String) -> String {
        String(keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop { $0 == "!" }).lowercased()
    }

    // MARK: - Precedence

    /// Every bang that resolves, in the order they resolve. Precedence *is* this array, so
    /// there is one place to read it and one place to assert it:
    ///
    ///   1. the user's own bangs        — they typed it, it wins over everything
    ///   2. the user's custom engines   — also their data, same tier, exact id only
    ///   3. this file's table           — what Vane ships
    ///   4. the built-in engines        — `!kagi`, `!ecosia`, `!brave` and friends
    ///
    /// User data above shipped data is the whole rule. Within a tier the more specific
    /// entry wins, which is why an exact match anywhere in this list beats the loose
    /// engine-id *prefix* match in `lookup` — `!a` is Amazon, not a prefix of nothing.
    ///
    /// A settings screen can render this list directly and get the real answer to "what
    /// does `!g` do", including overrides, without recomputing precedence.
    package static var all: [Bang] { custom + Search.custom + builtIn + Search.builtIn }

    /// Exact keywords, site names and aliases, then the legacy loose engine-id prefix
    /// (`!goo` → Google) last, where it cannot shadow anything specific.
    static func lookup(_ keyword: String) -> Bang? {
        let k = normalise(keyword)
        guard !k.isEmpty else { return nil }
        return wordLookup(k) ?? Search.all.first { $0.id.hasPrefix(k) }
    }

    /// Words are exact, so ordinary typing cannot select a site by a loose prefix.
    private static func wordLookup(_ word: String) -> Bang? {
        let entries = all
        if let engine = entries.first(where: { $0.keyword == word }) { return engine }
        if let engine = entries.first(where: {
            $0.name.lowercased().filter { !$0.isWhitespace } == word
        }) { return engine }
        if word == "twitter" { return entries.first { $0.keyword == "x" } }
        return nil
    }

    // MARK: - Reading a bang out of what was typed

    struct Activation {
        let engine: Bang
        let query: String
    }

    /// Explicit bangs become chips after a delimiter; words require Tab or a click.
    /// Exact keywords win before display names, preserving custom shortcut precedence.
    static func activation(_ input: String, explicitOnly: Bool = false) -> Activation? {
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("?") else { return nil }
        if let parts = split(input), let engine = lookup(parts.keyword) {
            let text = input.drop(while: \.isWhitespace)
            let delimited = text.hasPrefix("!")
                ? text.contains(where: \.isWhitespace) : input.last?.isWhitespace == true
            guard !explicitOnly || delimited else { return nil }
            return Activation(engine: engine, query: parts.query)
        }
        guard !explicitOnly else { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = text.firstIndex(where: \.isWhitespace) ?? text.endIndex
        let word = String(text[..<end]).lowercased()
        guard !word.isEmpty, !word.hasPrefix("!"), !word.hasPrefix("?") else { return nil }
        guard let engine = wordLookup(word) else { return nil }
        return Activation(engine: engine,
                          query: String(text[end...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Inside a chip, punctuation, URLs, assistant names and other bangs are query text.
    static func scopedURL(_ query: String, using engine: Bang) -> URL? {
        Search.search(query, using: engine) ?? engine.home
    }

    nonisolated static func contains(_ url: URL?, in engine: Bang) -> Bool {
        func site(_ host: String) -> String {
            let host = host.lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        guard let host = url?.host, let home = engine.home?.host else { return false }
        return site(host) == site(home) || site(host).hasSuffix("." + site(home))
    }

    /// The bang keyword and the rest of the query, or nil when there is no bang token.
    ///
    /// Start or end only, because that is how people type: `!gh swift concurrency` when
    /// they decided up front, `swift concurrency !gh` when they decided after. A `!` in the
    /// middle is punctuation far more often than it is a command — "wow! neat", "a!b" —
    /// and a browser that hijacks those is worse than one with no bangs at all.
    static func split(_ input: String) -> (keyword: String, query: String)? {
        let parts = input.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first, let last = parts.last else { return nil }
        let leading = first.hasPrefix("!")
        guard leading || (parts.count > 1 && last.hasPrefix("!")) else { return nil }
        let token = leading ? first : last
        let rest = leading ? parts.dropFirst() : parts.dropLast()
        let keyword = normalise(token)
        guard !keyword.isEmpty else { return nil }              // a bare "!" is not a bang
        return (keyword, rest.joined(separator: " "))
    }

    /// The url for a recognised bang, or nil — nil meaning "not mine", so `Search.url(for:)`
    /// carries on down its decision table exactly as if this function did not exist.
    ///
    /// A recognised bang with nothing after it lands on that site's home page, which is the
    /// only useful reading of `!gh` on its own.
    package static func resolve(_ input: String) -> URL? {
        guard let (keyword, query) = split(input), let bang = lookup(keyword) else { return nil }
        return Search.search(query, using: bang) ?? bang.home
    }

    /// The keyword of a bang-shaped token this browser does not know, or nil.
    ///
    /// THE UNKNOWN-BANG POLICY, and why it is this one.
    ///
    /// `resolve` returns nil for an unknown bang, so `Search.url(for:)` falls through and
    /// searches the whole string — `!` and all — on the engine the user chose. Verified
    /// live: Google answers `!zzq swift concurrency` with an ordinary results page for
    /// "swift concurrency", and DuckDuckGo, if that is what the user picked, still resolves
    /// its own thousands of bangs server-side exactly as it did before this file existed.
    ///
    /// The alternative was to quietly re-route unknown bangs to DuckDuckGo so it could
    /// resolve them. That is rejected: it sends the user's query to a search engine they
    /// did not choose, for a feature they did not ask for, and it does so invisibly. For
    /// the kind of person who picks their own search engine that is a worse outcome than a
    /// search that did not do what they hoped. Silently *stripping* the unknown token is
    /// rejected for the same reason in miniature — it throws away something they typed and
    /// gives no clue why.
    ///
    /// The cost of the chosen policy is a query that does not do what the user meant, so it
    /// is made observable rather than mysterious: the `!gh` sits there in the engine's own
    /// search box, and this function hands the address bar the keyword so it can offer
    /// "add !gh…" without guessing. That is the honest failure mode — visible, local, and
    /// one click from being fixed for good.
    package static func unknown(_ input: String) -> String? {
        guard let (keyword, _) = split(input), lookup(keyword) == nil else { return nil }
        return keyword
    }
}
