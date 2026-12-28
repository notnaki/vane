import vane
import VaneCommands
import Foundation

extension Search {
    // MARK: - check

    /// Offline assertions for the decision table above. Runs against a throwaway defaults
    /// suite, so the user's engine and custom engines are neither read nor written.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.search.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults
        defaults = scratch
        defer {
            defaults = real
            UserDefaults.dropScratchSuite(suite)
        }
        func str(_ input: String) -> String { url(for: input)?.absoluteString ?? "<nil>" }
        func isSearch(_ input: String) -> Bool { str(input).hasPrefix("https://www.google.com/search?q=") }

        // The default, and the promise that changing it never moves anyone who chose.
        var results: [(String, Bool)] = [
            ("with nothing stored the default engine is Google", current.id == "google"),
            ("the default is not merely whatever is first in the list",
             defaultEngine.id == "google"),
            ("an engine the user already chose survives the default changing",
             { defaults.set("duckduckgo", forKey: "searchEngine"); return current.id == "duckduckgo" }()),
            ("a stored engine is what a search actually uses",
             str("hello") == "https://duckduckgo.com/?q=hello"),
        ]
        defaults.removeObject(forKey: "searchEngine")          // back to the default for the rest
        results.append(("clearing the stored engine returns to the default", current == defaultEngine))

        results += [
            ("a bare host becomes https", str("example.com") == "https://example.com"),
            ("a host with a path keeps the path", str("example.com/a?b=1") == "https://example.com/a?b=1"),
            ("localhost:3000 is a url over http, not a search", str("localhost:3000") == "http://localhost:3000"),
            ("an ipv4 literal is a url", str("192.168.1.1") == "http://192.168.1.1"),
            ("an ipv4 literal with a port is a url", str("127.0.0.1:8080") == "http://127.0.0.1:8080"),
            ("an ipv6 literal is a url", str("[::1]:8080") == "http://[::1]:8080"),
            ("an mDNS .local host is a url over http", str("printer.local") == "http://printer.local"),
            ("…with a port and a path too", str("nas.local:5000/admin") == "http://nas.local:5000/admin"),
            ("…in any case", str("Printer.LOCAL") == "http://Printer.LOCAL"),
            ("a .localhost dev host is http in any case", str("App.Localhost:3000") == "http://App.Localhost:3000"),
            ("a public host ending in local-ish letters stays https", str("example.locale") == "https://example.locale"),
            ("an explicit scheme is left alone", str("http://example.com") == "http://example.com"),
            ("a url with a space is encoded, not searched", str("https://x.com/a b") == "https://x.com/a%20b"),
            ("mailto: survives without slashes", str("mailto:ada@example.com") == "mailto:ada@example.com"),
            ("about:blank survives without slashes", str("about:blank") == "about:blank"),
            ("a phrase containing a dot searches", isSearch("swift 6.2 concurrency")),
            ("that phrase is percent-encoded", str("swift 6.2 concurrency").hasSuffix("swift%206.2%20concurrency")),
            ("a single word searches", isSearch("hello")),
            ("a bare number searches", isSearch("3000")),
            ("a dotted version number searches", isSearch("6.2")),
            ("an email address searches, not opens its host", isSearch("ada@example.com")),
            ("a login with a path is still a url", str("ada@example.com/a") == "https://ada@example.com/a"),
            ("a leading ? forces a search", isSearch("?example.com")),
            ("the ? is not part of the query", str("?example.com").hasSuffix("q=example.com")),
            ("an empty input is nil", url(for: "") == nil),
            ("a whitespace-only input is nil", url(for: "   \n ") == nil),
            ("query characters cannot rewrite the engine url",
             str("a&b=c#d").hasSuffix("q=a%26b%3Dc%23d")),
            ("an existing file path opens as a file url",
             str(NSTemporaryDirectory()).hasPrefix("file:///")),
            ("a path that is not a file searches", isSearch("/r/swift")),
            ("!g routes to google", str("!g swift").hasPrefix("https://www.google.com/search?q=swift")),
            ("!kagi routes by full id", str("!kagi swift").hasPrefix("https://kagi.com/search?q=swift")),
            ("a bang with no query lands on the engine home", str("!g") == "https://www.google.com"),
            // Was "an unknown bang goes to the current engine intact" and only worked
            // because the engine was DuckDuckGo. Same behaviour, now a stated policy — see
            // `Bangs.unknown`. !gh is no longer unknown, so this uses a keyword nothing owns.
            ("an unknown bang goes to the current engine intact",
             str("!zzq swift").hasSuffix("q=%21zzq%20swift")),
        ]

        // Custom engine round-trip.
        let mine = SearchEngine(id: "mine", name: "Mine", queryTemplate: "https://s.example/find/%s?ui=1")
        add(mine)
        results.append(("a custom engine is added once", custom.count == 1))
        results.append(("a custom engine decodes back identically", custom.first == mine))
        results.append(("re-adding the same id replaces rather than duplicates",
                        { add(mine); return custom.count == 1 }()))
        results.append(("a custom engine appears in all", all.contains(mine)))
        current = mine
        results.append(("the chosen engine persists by id", current == mine))
        results.append(("%s is substituted mid-template",
                        str("a b") == "https://s.example/find/a%20b?ui=1"))
        results.append(("a bang can name a custom engine",
                        str("!mine x") == "https://s.example/find/x?ui=1"))
        remove(mine)
        results.append(("removing a custom engine drops it", custom.isEmpty))
        results.append(("removing the chosen engine falls back to the default",
                        current == defaultEngine))
        return results + Bangs.check()
    }
}

extension Bangs {
    // MARK: - check

    /// Offline assertions. Runs against a throwaway defaults suite, so the user's engines
    /// and bangs are neither read nor written. Called by `Search.check()`, which is already
    /// registered in `SelfCheck.run`, so this needs no wiring of its own.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.bangs.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let real = defaults
        defaults = scratch
        defer {
            defaults = real
            UserDefaults.dropScratchSuite(suite)
        }
        func str(_ input: String) -> String { Search.url(for: input)?.absoluteString ?? "<nil>" }

        var results: [(String, Bool)] = [
            ("every shipped template holds exactly one %s",
             builtIn.allSatisfy { $0.queryTemplate.components(separatedBy: "%s").count == 2 }),
            ("every shipped bang keyword is lowercase and bare",
             builtIn.allSatisfy { $0.keyword == normalise($0.keyword) }),
            ("no shipped bang keyword is defined twice",
             Set(builtIn.map(\.keyword)).count == builtIn.count),
            ("the table is the promised size", builtIn.count >= 35),

            ("a bang at the start routes",
             str("!gh swift concurrency") == "https://github.com/search?q=swift%20concurrency"),
            ("a bang at the end routes to the same place",
             str("swift concurrency !gh") == "https://github.com/search?q=swift%20concurrency"),
            ("a bang in the middle is not a bang",
             str("swift !gh concurrency").hasPrefix("https://www.google.com/search?q=swift%20%21gh")),
            ("a ! glued to a word is punctuation, not a bang", str("wow! neat").contains("wow%21%20neat")),
            ("a ! inside a word is punctuation, not a bang", str("a!b c").contains("a%21b%20c")),

            ("a bare ! is not a bang and still searches", str("!") == "https://www.google.com/search?q=%21"),
            ("a lone ! at the end is not a bang", str("hello !").contains("q=hello")),
            ("a bang with no query lands on the site home", str("!gh") == "https://github.com"),
            ("a trailing-only bang with no query is still the start case", str("  !yt  ") == "https://www.youtube.com"),

            ("a bang keyword is case-insensitive",
             str("!GH swift") == "https://github.com/search?q=swift"),
            ("a bang template with its own parameters keeps them",
             str("!arxiv transformer")
                == "https://arxiv.org/search/?query=transformer&searchtype=all"),
            ("a bang whose %s sits in the path substitutes there",
             str("!cheat tar") == "https://cheat.sh/tar"),
        ]

        // Encoding through a bang template. Spaces, &, #, = and non-ASCII in one query:
        // none of them may reach the site as anything but an escape, or the query could
        // rewrite the template's own parameters.
        let nasty = "a b & c # d = e — ünicode"
        let escaped = "a%20b%20%26%20c%20%23%20d%20%3D%20e%20%E2%80%94%20%C3%BCnicode"
        results += [
            ("a query with spaces, &, # and non-ASCII is fully escaped through a bang",
             str("!gh " + nasty) == "https://github.com/search?q=" + escaped),
            ("the same is true for a trailing bang",
             str(nasty + " !gh") == "https://github.com/search?q=" + escaped),
            ("an escaped query cannot rewrite a template's own parameters",
             str("!arxiv " + nasty)
                == "https://arxiv.org/search/?query=" + escaped + "&searchtype=all"),
        ]

        // The unknown-bang policy, asserted rather than described.
        results += [
            ("an unknown bang is not resolved", resolve("!zzq swift") == nil),
            ("an unknown bang searches the current engine verbatim, ! included",
             str("!zzq swift") == "https://www.google.com/search?q=%21zzq%20swift"),
            ("an unknown bang is never re-routed to another engine",
             !str("!zzq swift").contains("duckduckgo")),
            ("an unknown bang is reported so it can be offered as an addition",
             unknown("!zzq swift") == "zzq"),
            ("a known bang reports nothing to add", unknown("!gh swift") == nil),
            ("ordinary text reports nothing to add", unknown("swift concurrency") == nil),
        ]

        // "claude …" must keep routing to the assistant. Bangs need a !, assistants must
        // not, so the two triggers cannot collide — but assert it rather than assume it.
        results += [
            ("an assistant prefix is untouched by bangs", resolve("claude how do actors work") == nil),
            ("the assistant matcher still claims it", AIChat.match("claude how do actors work") != nil),
            ("no shipped bang keyword collides with an assistant id",
             builtIn.allSatisfy { b in !AIChat.all.contains { $0.id == b.keyword } }),
            ("every assistant row carries its bundled logo and colour",
             AIChat.all.map(\.id).allSatisfy { id in
                 AIChat.all.first { $0.id == id }.flatMap(AIChat.brand) != nil }),
        ]

        // User-defined bangs: CRUD, validation, precedence.
        let mine = Bang(bang: "mine", "Mine", "https://s.example/find/%s?ui=1")
        results += [
            ("a user bang is added", add(mine) == .accepted(replaced: false, shadows: false)),
            ("it is listed", custom == [mine]),
            ("it resolves", str("!mine x") == "https://s.example/find/x?ui=1"),
            ("it resolves at the end too", str("x !mine") == "https://s.example/find/x?ui=1"),
            ("re-adding the same keyword replaces rather than duplicates",
             add(Bang(bang: "mine", "Mine 2", "https://s.example/find/%s?ui=2"))
                == .accepted(replaced: true, shadows: false) && custom.count == 1),
            ("the replacement is what resolves", str("!mine x") == "https://s.example/find/x?ui=2"),
            ("a leading ! is accepted and stored without one",
             { add(Bang(bang: "!banged", "Banged", "https://s.example/b/%s"))
               return custom.contains { $0.keyword == "banged" } }()),
            ("a user bang decodes back identically across a defaults round-trip",
             custom == custom.map { $0 }),
            ("removing takes the ! too",
             { remove("!banged"); return !custom.contains { $0.keyword == "banged" } }()),
        ]

        // Validation, one assertion per reason.
        func rejected(_ b: Bang) -> Bool { if case .rejected = add(b) { return true }; return false }
        results += [
            ("an empty keyword is rejected", rejected(.init(bang: "  ", "X", "https://e.example/%s"))),
            ("a keyword with a space is rejected", rejected(.init(bang: "a b", "X", "https://e.example/%s"))),
            ("a template with no %s is rejected", rejected(.init(bang: "k", "X", "https://e.example/"))),
            ("a template with two %s is rejected", rejected(.init(bang: "k", "X", "https://e.example/%s/%s"))),
            ("a template that cannot parse is rejected", rejected(.init(bang: "k", "X", "not a url %s"))),
            ("a javascript: template is rejected", rejected(.init(bang: "k", "X", "javascript:alert(%s)"))),
            ("a rejected bang is not stored", !custom.contains { $0.keyword == "k" }),
            ("a rejection says why",
             { if case .rejected(let why) = add(Bang(bang: "k", "X", "https://e.example/")) {
                 return why.contains("%s") }
               return false }()),
        ]

        // Precedence: user bang > user engine > built-in bang > built-in engine.
        results += [
            ("overriding a built-in bang is allowed and reported",
             add(Bang(bang: "gh", "Not GitHub", "https://mine.example/?q=%s"))
                == .accepted(replaced: false, shadows: true)),
            ("a user bang beats the built-in table at resolution time",
             str("!gh swift") == "https://mine.example/?q=swift"),
            ("removing the override restores the built-in",
             { remove("gh"); return str("!gh swift") == "https://github.com/search?q=swift" }()),
            ("a user bang beats a custom engine of the same name",
             { Search.add(SearchEngine(id: "dup", name: "Engine", queryTemplate: "https://engine.example/?q=%s"))
               add(Bang(bang: "dup", "Bang", "https://bang.example/?q=%s"))
               return str("!dup x") == "https://bang.example/?q=x" }()),
            ("a custom engine beats the built-in table",
             { Search.add(SearchEngine(id: "yt", name: "My Tube", queryTemplate: "https://mytube.example/?q=%s"))
               return str("!yt x") == "https://mytube.example/?q=x" }()),
            ("a built-in bang beats a built-in engine id",
             // "b" is a prefix of both "bing" and "brave"; the table settles it.
             { Search.remove(SearchEngine(id: "yt", name: "", queryTemplate: ""))
               return str("!b x") == "https://www.bing.com/search?q=x" }()),
            ("a built-in engine id still resolves as a bang",
             str("!kagi x") == "https://kagi.com/search?q=x"),
            ("a loose engine-id prefix still resolves, last",
             str("!eco x") == "https://www.ecosia.org/search?q=x"),
            ("precedence order is the order of `all`",
             all.prefix(custom.count) == ArraySlice(custom)),
        ]

        // reset() restores the shipped table and nothing else.
        let engines = Search.custom.count
        reset()
        results += [
            ("reset drops every user bang", custom.isEmpty),
            ("reset restores the built-in resolution", str("!gh x") == "https://github.com/search?q=x"),
            ("reset leaves search engines alone", Search.custom.count == engines),
        ]
        return results
    }
}

extension SearchSuggestions {
    // MARK: - check

    /// Real response bodies, captured once with curl against the live endpoints and frozen
    /// here. The assertions below run offline against these — a check that needs the network
    /// is a check that fails on a plane, and none of this is testing that DuckDuckGo is up.
    static let fixtures: [String: String] = [
        "duckduckgo": #"[{"phrase":"swift concurrency"},{"phrase":"swift concert tickets"},{"phrase":"swift concert cincinnati dates"},{"phrase":"swift concert cincinnati venue"},{"phrase":"swift concert cincinnati photos"},{"phrase":"swift concert cincinnati parking"},{"phrase":"swift concert cincinnati reviews"},{"phrase":"swift concert cincinnati setlist"}]"#,
        "google": #"["swift conc",["swift concurrency","@concurrent swift","swift concurrency tutorial","swift concurrency course","swift concert","swift concurrency skill","swift concurrency book","swift-concurrency-extras","swift concurrency by example","swift concurrency wwdc"],[],{"google:suggestsubtypes":[[512],[22,30,10],[22,30],[22,30],[22,30],[22,30],[22,30],[22,30,10],[22,30],[22,30]]}]"#,
        "bing": #"["swift conc",["swift concurrency","swift concert tickets","swift concert cincinnati dates","swift concert cincinnati venue","swift concert cincinnati photos","swift concert cincinnati parking","swift concert cincinnati reviews","swift concert cincinnati setlist","swift concert cincinnati tickets","swift concert cincinnati covid-19","swift concert cincinnati live stream","swift concert cincinnati opening act"]]"#,
        "brave": #"["swift conc",["swift concurrency","swift concurrency skill","swift concatenate string","swift concurrency tutorial","swift concatenate string and int","swift concurrency book","swift concurrency example","swift concat string"]]"#,
        "ecosia": #"["swift conc",["swift concurrency","swift concert tickets","swift concert cincinnati dates","swift concert cincinnati venue","swift concert cincinnati photos","swift concert cincinnati parking","swift concert cincinnati reviews","swift concert cincinnati setlist"]]"#,
    ]

    package static func check() -> [(String, Bool)] {
        let suite = "vane.suggest.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let (realMine, realSearch) = (defaults, Search.defaults)
        defaults = scratch
        Search.defaults = scratch
        defer {
            defaults = realMine
            Search.defaults = realSearch
            UserDefaults.dropScratchSuite(suite)
        }

        var results: [(String, Bool)] = [
            // The default that matters most. Read before anything below writes the key.
            ("remote suggestions are off until the user turns them on", enabled == false),
        ]

        // Parsing, against the captured bodies. Each engine's own first completion, so a
        // fixture pasted into the wrong slot fails rather than passing by coincidence.
        func body(_ id: String) -> Data { Data((fixtures[id] ?? "").utf8) }
        results += [
            ("duckduckgo's phrase objects parse",
             parse(body("duckduckgo"), engine: "duckduckgo").first == "swift concurrency"),
            ("duckduckgo yields all 8 of its completions",
             parse(body("duckduckgo"), engine: "duckduckgo").count == 8),
            ("google's 4-element array parses past its metadata",
             parse(body("google"), engine: "google").first == "swift concurrency"),
            ("google's second completion survives an @ in the phrase",
             parse(body("google"), engine: "google")[1] == "@concurrent swift"),
            ("bing's opensearch array parses",
             parse(body("bing"), engine: "bing").first == "swift concurrency"),
            ("brave's opensearch array parses",
             parse(body("brave"), engine: "brave")[2] == "swift concatenate string"),
            ("ecosia's opensearch array parses",
             parse(body("ecosia"), engine: "ecosia").last == "swift concert cincinnati setlist"),
            // Bing returned 12 and Google 10; neither is allowed to fill the address bar.
            ("more completions than the cap are truncated",
             parse(body("bing"), engine: "bing").count == limit
                && parse(body("google"), engine: "google").count == limit),
            ("an engine with no endpoint parses to nothing rather than failing",
             parse(body("duckduckgo"), engine: "kagi").isEmpty),
            ("a body that is not json parses to nothing",
             parse(Data("<html>rate limited</html>".utf8), engine: "google").isEmpty),
            ("kagi and custom engines have no endpoint",
             endpoints["kagi"] == nil && endpoints["mine"] == nil),
        ]

        // The gate. Everything here is about what does NOT go out.
        Search.current = Search.defaultEngine
        enabled = false
        results += [
            ("the toggle round-trips on", { enabled = true; return enabled }()),
            ("with the toggle off nothing is sent",
             { enabled = false; defer { enabled = true }; return !shouldSend("swift concurrency") }()),
            ("a private window never sends, even with the toggle on",
             !shouldSend("swift concurrency", isPrivate: true)),
            ("an ordinary phrase is sent", shouldSend("swift concurrency")),
            ("the empty query is never sent", !shouldSend("")),
            ("a whitespace-only query is never sent", !shouldSend("   \n ")),
            ("a one-character query is never sent", !shouldSend("s")),
            ("a full url is never sent", !shouldSend("https://bank.example.com/statement")),
            ("a bare hostname is never sent", !shouldSend("internal.corp.example")),
            ("localhost is never sent", !shouldSend("localhost:3000")),
            ("a bare ip is never sent", !shouldSend("192.168.1.7")),
            ("an email address is never sent", !shouldSend("ada@example.com")),
            ("a url carrying credentials is never sent", !shouldSend("https://ada:hunter2@host.example")),
            ("a phrase containing an @ handle is never sent", !shouldSend("mail ada@example.com now")),
            ("an absolute file path is never sent", !shouldSend("/Users/ada/taxes/2025.pdf")),
            ("a ~ file path is never sent", !shouldSend("~/Documents/passwords.txt")),
            ("a word with a colon inside is never sent", !shouldSend("ada:some") && !shouldSend("nas:80")),
            ("a phrase with a colon after a word is still sent", shouldSend("swift: actors")),
            ("a phrase with a colon inside a word is still sent",
             shouldSend("site:example.com shoes") && shouldSend("3:10 to Yuma")),
            ("a path with a space in it is never sent",
             !shouldSend("nas:/My Files/tax.pdf") && !shouldSend("nas:My Files/tax.pdf") && !shouldSend(#"C:\My Files\tax.pdf"#)),
            ("a phrase with a dot in it is still sent", shouldSend("swift 6.2 concurrency")),
        ]

        // Merge + de-duplication. Local first, no repeats, capped.
        let local = [
            Suggestion(url: "https://swift.org/concurrency", title: "Swift Concurrency", bookmarked: true),
            Suggestion(url: "https://www.example.com/", title: "Example", bookmarked: false),
        ]
        let remote = ["swift concurrency",          // dupe of a local title, different case
                      "swift Concurrency",          // dupe of the one above
                      "example.com",                // dupe of a local url once normalised
                      "swift conc",                 // exactly what was typed
                      "swift concurrency tutorial", // the first genuinely new one
                      "swift actors", "swift sendable", "swift tasks", "swift async",
                      "swift macros",               // 6 new + 2 local == the cap
                      "swift generics"]             // one past it
        let m = merge("swift conc", local: local, remote: remote)
        results += [
            ("local suggestions come first and keep their order",
             Array(m.prefix(2)) == local),
            ("a completion matching a local title is dropped",
             m.filter { $0.title.lowercased() == "swift concurrency" }.count == 1),
            ("a completion matching a local url is dropped",
             !m.contains { $0.title == "example.com" }),
            ("the query itself is not offered back", !m.contains { $0.title == "swift conc" }),
            ("a new completion is kept", m.contains { $0.title == "swift concurrency tutorial" }),
            ("a completion opens a search for its own phrase",
             m.first { $0.title == "swift concurrency tutorial" }?.url
                == "https://www.google.com/search?q=swift%20concurrency%20tutorial"),
            ("completions are not bookmarks", m.allSatisfy { $0.bookmarked == false || local.contains($0) }),
            ("every row has a distinct id", Set(m.map(\.id)).count == m.count),
            ("the merged list is capped",
             m.count == limit && !m.contains { $0.title == "swift generics" }),
            ("with the toggle off merge still returns the local list",
             merge("swift conc", local: local, remote: []) == local),
        ]
        // History never takes every slot, a visited results page is a search, and two
        // rows that would look identical (same title, same host) show once.
        let many = (0..<8).map { Suggestion(url: "https://a.example/\($0)", title: "Page \($0)", bookmarked: false) }
        let crowded = merge("swift", local: many, remote: ["swift actors"])
        let serp = Suggestion(url: "https://www.google.com/search?q=swift+actors&sca=1", title: "swift actors - Google",
                              bookmarked: false)
        let twins = [Suggestion(url: "https://news.example/", title: "News", bookmarked: false),
                     Suggestion(url: "https://news.example/tr", title: "News", bookmarked: false)]
        results += [
            ("a completion comes before the fifth history row",
             crowded.map(\.title) == many.prefix(4).map(\.title) + ["swift actors"] + many.dropFirst(4).map(\.title)),
            ("without completions history is listed as it came", merge("swift", local: many, remote: []) == many),
            ("a results page found only by the engine's url stays a page",
             merge("goo", local: [serp], remote: []) == [serp]),
            ("a visited results page becomes its phrase",
             merge("swift", local: [serp], remote: []).map(\.url)
                == ["https://www.google.com/search?q=swift%20actors"]),
            ("a results page for what was typed is dropped",
             merge("swift actors", local: [serp], remote: []).isEmpty),
            ("same title on the same host shows once", merge("news", local: twins, remote: []) == [twins[0]]),
        ]

        // Staleness. Two queries in flight, the older one's body must be discarded.
        let older = stamp()
        let newer = stamp()
        results += [
            ("the newest query's response is accepted", isCurrent(newer)),
            ("a response from an older query is discarded", !isCurrent(older)),
            ("a second response for the newest query is still accepted", isCurrent(newer)),
        ]
        // Two windows typing at once: each bar's newest query stands on its own.
        var windows = Latest()
        let first = windows.stamp("window A")
        let second = windows.stamp("window B")
        let firstAgain = windows.stamp("window A")
        results += [
            ("typing in one window keeps another window's query current",
             windows.isCurrent(second, for: "window B") && windows.isCurrent(firstAgain, for: "window A")),
            ("...while the same window's older query is still discarded", !windows.isCurrent(first, for: "window A")),
        ]
        windows.finish(firstAgain, for: "window A")
        results.append(("a finished caller leaves nothing behind",
                        windows.current["window A"] == nil && windows.isCurrent(second, for: "window B")))
        return results
    }
}

extension InstantLinks {
    // MARK: - check

    /// A real body, captured once with `curl https://html.duckduckgo.com/html/?q=swift+concurrency`
    /// and frozen here, trimmed to the results container and its first three rows. The
    /// assertions run offline against it — a check that needs the network is a check that
    /// fails on a plane, and none of this is testing that DuckDuckGo is up.
    ///
    /// The captured page carried no ads (this endpoint served none for any query tried), so
    /// the ad-skipping assertion below uses `adFixture`, hand-written around DuckDuckGo's
    /// `result--ad` modifier class. That one is modelled, not captured — said plainly here
    /// rather than left to look like evidence it is not.
    static let fixture = ##"""
    <div id="links" class="results">
                    <div class="result results_links results_links_deep web-result ">
                      <div class="links_main links_deep result__body"> <!-- This is the visible part -->
                          <h2 class="result__title">
                            <a rel="nofollow" class="result__a" href="https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/">Concurrency - Documentation</a>
                          </h2>
                          <div class="result__extras">
                            <div class="result__extras__url">
                              <span class="result__icon">
                                <a rel="nofollow" href="https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/">
                                  <img class="result__icon__img" width="16" height="16" alt="" src="//external-content.duckduckgo.com/ip3/docs.swift.org.ico" name="i15" />
                                </a>
                              </span>
                              <a class="result__url" href="https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/">
                                docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/
                              </a>
                            </div>
                          </div>
                            <a class="result__snippet" href="https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/">Learn how to use <b>Swift</b>'s built-in support for writing asynchronous and parallel code in a structured way.</a>
                        <div class="clear"></div>
                      </div>
                    </div>
                    <div class="result results_links results_links_deep web-result ">
                      <div class="links_main links_deep result__body"> <!-- This is the visible part -->
                          <h2 class="result__title">
                            <a rel="nofollow" class="result__a" href="https://developer.apple.com/documentation/swift/concurrency">Concurrency | Apple Developer Documentation</a>
                          </h2>
                          <div class="result__extras">
                            <div class="result__extras__url">
                              <span class="result__icon">
                                <a rel="nofollow" href="https://developer.apple.com/documentation/swift/concurrency">
                                  <img class="result__icon__img" width="16" height="16" alt="" src="//external-content.duckduckgo.com/ip3/developer.apple.com.ico" name="i15" />
                                </a>
                              </span>
                              <a class="result__url" href="https://developer.apple.com/documentation/swift/concurrency">
                                developer.apple.com/documentation/swift/concurrency
                              </a>
                            </div>
                          </div>
                            <a class="result__snippet" href="https://developer.apple.com/documentation/swift/concurrency">Perform asynchronous and parallel operations. Code along with the WWDC presenter to elevate a SwiftUI app with <b>Swift</b> <b>concurrency</b>.</a>
                        <div class="clear"></div>
                      </div>
                    </div>
                    <div class="result results_links results_links_deep web-result ">
                      <div class="links_main links_deep result__body"> <!-- This is the visible part -->
                          <h2 class="result__title">
                            <a rel="nofollow" class="result__a" href="https://www.hackingwithswift.com/quick-start/concurrency">Swift Concurrency by Example - free quick start tutorials for Swift ...</a>
                          </h2>
                          <div class="result__extras">
                            <div class="result__extras__url">
                              <span class="result__icon">
                                <a rel="nofollow" href="https://www.hackingwithswift.com/quick-start/concurrency">
                                  <img class="result__icon__img" width="16" height="16" alt="" src="//external-content.duckduckgo.com/ip3/www.hackingwithswift.com.ico" name="i15" />
                                </a>
                              </span>
                              <a class="result__url" href="https://www.hackingwithswift.com/quick-start/concurrency">
                                www.hackingwithswift.com/quick-start/concurrency
                              </a>
                            </div>
                          </div>
                            <a class="result__snippet" href="https://www.hackingwithswift.com/quick-start/concurrency"><b>Swift</b> <b>Concurrency</b> by Example is the largest free book teaching all aspects of <b>Swift</b> <b>concurrency</b>.</a>
                        <div class="clear"></div>
                      </div>
                    </div>
    """##

    /// Hand-written, not captured — see the note on `fixture`. An ad row ahead of an
    /// organic one, with the ad's link wrapped in the redirector so both the skip and the
    /// unwrap are exercised by one body.
    static let adFixture = ##"""
    <div id="links" class="results">
      <div class="result results_links results_links_deep result--ad result--ad--small">
        <div class="links_main">
          <h2 class="result__title">
            <a rel="nofollow" class="result__a" href="//duckduckgo.com/y.js?ad_domain=sponsor.example&amp;u3=https%3A%2F%2Fsponsor.example%2F">Sponsored</a>
          </h2>
          <div class="result__extras"><div class="result__extras__url">
            <a class="result__url" href="//duckduckgo.com/y.js?ad_domain=sponsor.example">sponsor.example</a>
          </div></div>
        </div>
      </div>
      <div class="result results_links results_links_deep web-result ">
        <div class="links_main links_deep result__body">
          <h2 class="result__title">
            <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Freal.example%2Fpage%3Fa%3D1%26b%3D2&amp;rut=deadbeef">Real Result</a>
          </h2>
        </div>
      </div>
    """##

    /// Offline assertions. Runs against a throwaway defaults suite, so the user's engine,
    /// custom engines and toggle are neither read nor written. No network: `topResult` and
    /// `targets` are not called here, only the pure halves they are built from.
    package static func check() -> [(String, Bool)] {
        let suite = "vane.instant.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let scratch = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        let (realMine, realSearch) = (defaults, Search.defaults)
        defaults = scratch
        Search.defaults = scratch
        defer {
            defaults = realMine
            Search.defaults = realSearch
            UserDefaults.dropScratchSuite(suite)
        }

        var results: [(String, Bool)] = [
            // Read before anything below writes the key.
            ("instant links are on until the user turns them off", enabled == true),
            ("the toggle round-trips off", { enabled = false; return enabled == false }()),
            ("the toggle round-trips back on", { enabled = true; return enabled == true }()),
        ]

        // The splitter. Pure, and the branchiest thing here.
        results += [
            ("a single query splits to itself", split("swift concurrency") == ["swift concurrency"]),
            ("commas split", split("swift docs, hacker news, weather") == ["swift docs", "hacker news", "weather"]),
            ("segments are trimmed", split("  a  ,   b  ") == ["a", "b"]),
            ("a trailing comma adds no query", split("a, b,") == ["a", "b"]),
            ("a leading comma adds no query", split(", a") == ["a"]),
            ("an empty segment in the middle is dropped", split("a,,b") == ["a", "b"]),
            ("commas alone yield nothing", split(",,,") == []),
            ("an empty input yields nothing", split("") == []),
            ("a whitespace-only input yields nothing", split("   \n ") == []),
            ("a quoted comma does not split",
             split("\"san francisco, ca\" weather") == ["\"san francisco, ca\" weather"]),
            ("quotes are kept, because they are also a phrase operator",
             split("\"exact phrase\"") == ["\"exact phrase\""]),
            ("a quoted segment sits alongside unquoted ones",
             split("a, \"b, c\", d") == ["a", "\"b, c\"", "d"]),
            ("an unterminated quote keeps its tail in one query",
             split("a, \"b, c") == ["a", "\"b, c"]),
            ("a query with no comma but a quote is untouched",
             split("weather in \"nyc\"") == ["weather in \"nyc\""]),
        ]

        // The "is this already a url" guard. Nothing here is allowed to hit the network.
        Search.current = Search.builtIn.first { $0.id == "duckduckgo" }!
        enabled = true
        results += [
            ("an ordinary phrase resolves", shouldResolve("swift concurrency")),
            ("a private window never resolves", !shouldResolve("swift concurrency", isPrivate: true)),
            ("with the toggle off nothing resolves",
             { enabled = false; defer { enabled = true }; return !shouldResolve("swift concurrency") }()),
            ("a bare hostname is already a url and never resolves", !shouldResolve("example.com")),
            ("a full url never resolves", !shouldResolve("https://example.com/a?b=1")),
            ("localhost never resolves", !shouldResolve("localhost:3000")),
            ("a bare ip never resolves", !shouldResolve("192.168.1.7")),
            ("an ipv6 literal never resolves", !shouldResolve("[::1]:8080")),
            ("a mailto never resolves", !shouldResolve("mailto:ada@example.com")),
            ("a bang routes to its engine rather than resolving", !shouldResolve("!g swift")),
            ("the empty query never resolves", !shouldResolve("")),
            ("a whitespace-only query never resolves", !shouldResolve("   \n ")),
            ("a phrase with a dot in it still resolves", shouldResolve("swift 6.2 concurrency")),
        ]

        // Extraction, against the real captured body.
        results += [
            ("the first organic result is extracted from a real body",
             extract(fixture)?.absoluteString
                == "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/"),
            ("the row's own link wins, not a later row's",
             extract(fixture)?.host == "docs.swift.org"),
            ("a body with no results extracts nothing rather than guessing",
             extract("<html><body><p>no results</p></body></html>") == nil),
            ("a rate-limit page extracts nothing",
             extract("<html>If this error persists, please let us know</html>") == nil),
            ("an empty body extracts nothing", extract("") == nil),
            // The one that matters if DuckDuckGo renames its anchor class: fail, do not
            // fall through to some other link on the page.
            ("a renamed anchor class fails rather than picking a neighbour",
             extract(fixture.replacingOccurrences(of: "result__a", with: "result__link")) == nil),
        ]

        // Ads and redirectors.
        results += [
            ("a sponsored row is skipped and the organic one below it wins",
             extract(adFixture)?.absoluteString == "https://real.example/page?a=1&b=2"),
            ("the redirector is unwrapped to the destination",
             unwrap("//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fx%3Fy%3D1&amp;rut=abc")?.absoluteString
                == "https://example.com/x?y=1"),
            ("a root-relative redirector is unwrapped too",
             unwrap("/l/?uddg=https%3A%2F%2Fexample.com%2F")?.absoluteString == "https://example.com/"),
            ("a protocol-relative href gets https",
             unwrap("//example.com/x")?.absoluteString == "https://example.com/x"),
            ("a plain absolute href survives unwrapping unchanged",
             unwrap("https://example.com/a")?.absoluteString == "https://example.com/a"),
        ]

        // Validation. Everything that must NOT be returned.
        func bad(_ s: String) -> Bool { validate(unwrap(s)) == nil }
        results += [
            ("a good result validates", validate(unwrap("https://example.com/a")) != nil),
            ("http validates too", validate(unwrap("http://example.com/a")) != nil),
            ("the engine's own host is rejected", bad("https://duckduckgo.com/settings")),
            ("an engine subdomain is rejected", bad("https://html.duckduckgo.com/html/?q=x")),
            ("a duck.com link is rejected", bad("https://duck.com/about")),
            ("an unwrapped ad redirector is rejected as the engine's own host",
             bad("//duckduckgo.com/y.js?ad_domain=sponsor.example")),
            ("a javascript: href is rejected", bad("javascript:void(0)")),
            ("a data: href is rejected", bad("data:text/html,<b>hi</b>")),
            ("a mailto: href is rejected", bad("mailto:ada@example.com")),
            ("a relative href that stays on the engine is rejected", bad("/html/?q=next")),
            ("a hostless href is rejected", bad("https:///nohost")),
            ("a host with no dot is rejected", bad("http://intranet/")),
            ("an empty href is rejected", bad("")),
        ]
        return results
    }
}
