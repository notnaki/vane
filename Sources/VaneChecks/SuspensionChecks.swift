import vane
import VaneCore
import AppKit
import WebKit

extension SnapshotPersistence {
    package static func check() -> [(String, Bool)] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vane-snapshot-\(UUID())")
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { return [("snapshot fixture directory is available", false)] }
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.json")
        let first = Data("previous complete session".utf8), next = Data("new complete session".utf8)
        var out = [("a snapshot reaches disk", write(first, to: file))]
        let failed = write(next, to: file, writer: { _, _, options in
            guard options.contains(.atomic) else { throw CocoaError(.fileWriteUnknown) }
            throw CocoaError(.fileWriteOutOfSpace)
        })
        out.append(("a failed snapshot is reported and preserves the completed file",
                    !failed && (try? Data(contentsOf: file)) == first))
        out.append(("a later successful snapshot replaces the completed file",
                    write(next, to: file) && (try? Data(contentsOf: file)) == next))
        let missing = root.appendingPathComponent("missing/session.json")
        out.append(("a real filesystem error reports failure", !write(next, to: missing)))
        return out
    }
}

@MainActor extension Suspension {
    // MARK: Offline check

    /// Pure: a decision table, a sort, JSON round-trips in memory, and UserDefaults keys
    /// that are put back exactly as they were found. No window server, no network, no
    /// WKWebView.
    package static func check() -> [(String, Bool)] {
        var out = SnapshotPersistence.check()
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        let gb: UInt64 = 1 << 30
        assert("pages using more than a quarter of physical memory are over budget",
               isOverBudget(used: 4 * gb + 1, physical: 16 * gb))
        assert("pages at a quarter of physical memory are within budget",
               !isOverBudget(used: 4 * gb, physical: 16 * gb))

        // MARK: the decision table
        let hour: TimeInterval = 3600
        let idle = Facts(idle: hour)
        assert("an idle background tab suspends", shouldSuspend(idle, after: 30 * 60))
        assert("a tab idle for less than the interval does not",
               !shouldSuspend(Facts(idle: 60), after: 30 * 60))
        assert("a tab idle for exactly the interval does",
               shouldSuspend(Facts(idle: 30 * 60), after: 30 * 60))
        var active = idle; active.active = true
        assert("the active tab of a window never suspends", !shouldSuspend(active, after: 0))
        var pinned = idle; pinned.pinned = true
        assert("a pinned tab never suspends", !shouldSuspend(pinned, after: 0))
        // The pin exemption is about the row you can click, and a Space kept alive behind the
        // one on screen has no rows. Before Spaces stayed loaded a switch released these; now
        // the sweep is the only thing that does.
        var stashedPin = pinned; stashedPin.stashed = true
        assert("a pinned tab in a Space kept alive is due once it has been idle long enough",
               shouldSuspend(stashedPin, after: 30 * 60))
        assert("…while the pinned row on the strip still is not",
               !shouldSuspend(pinned, after: 30 * 60))
        assert("critical pressure reclaims a kept-alive Space's pinned tabs",
               shouldSuspend(stashedPin, after: 0))
        var stashedIdle = Facts(idle: 60); stashedIdle.stashed = true
        assert("a stashed tab is no more suspendable before the interval than any other",
               !shouldSuspend(stashedIdle, after: 30 * 60))
        var stashedPlaying = stashedPin; stashedPlaying.playing = true
        assert("a kept-alive Space still playing a video is left alone",
               !shouldSuspend(stashedPlaying, after: 0))
        var priv = idle; priv.isPrivate = true
        assert("a private tab never suspends", !shouldSuspend(priv, after: 0))
        var playing = idle; playing.playing = true
        assert("a tab playing media never suspends", !shouldSuspend(playing, after: 0))
        var typing = idle; typing.hasInput = true
        assert("a tab with unsubmitted form input never suspends", !shouldSuspend(typing, after: 0))
        var loading = idle; loading.loading = true
        assert("a loading tab is left alone", !shouldSuspend(loading, after: 0))
        var already = idle; already.suspended = true
        assert("an already suspended tab is not suspended twice", !shouldSuspend(already, after: 0))
        var blank = idle; blank.loaded = false
        assert("a tab with nothing loaded has nothing to reclaim", !shouldSuspend(blank, after: 0))
        assert("a zero interval suspends every eligible tab immediately",
               shouldSuspend(Facts(idle: 0), after: 0))
        // A page another page opened is not asked about anywhere in this table, and that is
        // the point: every `target="_blank"` and every `window.open` comes through WebKit's
        // popup path, so the commonest link on the web would otherwise make a tab that could
        // never be reclaimed. A `_blank` tab is the first row, and a popup floating as a
        // Little Vane is the "active tab of a window" row — the one page of a Little Vane is
        // always that window's current tab. `Tab.suspend` asks nothing extra either.
        var warm = stashedPin; warm.warm = true
        assert("a frequent Space's landing tab outlasts the idle timeout",
               !shouldSuspend(warm, after: 30 * 60))
        assert("…but memory pressure still reclaims it", shouldSuspend(warm, after: 0))
        var shownWarm = idle; shownWarm.warm = true
        assert("a tab the user keeps returning to outlasts it too", !shouldSuspend(shownWarm, after: 30 * 60))
        let habitStart = Date(timeIntervalSince1970: 0)
        assert("a swipe through a Space is not a visit",
               !Habits.counts(arrivedAt: habitStart, leftAt: habitStart.addingTimeInterval(1)))
        assert("staying a few seconds is", Habits.counts(arrivedAt: habitStart, leftAt: habitStart.addingTimeInterval(5)))
        let visits = [1.0, 2, 3].map { habitStart.addingTimeInterval($0 * hour) }
        assert("three visits within eight hours make a Space frequent",
               Habits.isFrequent(visits, now: habitStart.addingTimeInterval(4 * hour)))
        assert("two do not", !Habits.isFrequent(Array(visits.prefix(2)), now: habitStart.addingTimeInterval(4 * hour)))
        assert("the habit fades once the visits are old",
               !Habits.isFrequent(visits, now: habitStart.addingTimeInterval(10 * hour)))
        // Every "never" reason beats the timer, even at an hour idle.
        assert("no single exclusion is overridden by a long idle time",
               [active, pinned, priv, playing, typing, loading, already, blank]
                   .allSatisfy { !shouldSuspend($0, after: 0) })

        // MARK: waking from a long sleep
        assert("after a long sleep a background pin is refreshed", shouldRefreshAfterSleep(pinned))
        assert("…and a pin in a kept-alive Space", shouldRefreshAfterSleep(stashedPin))
        var shownPin = pinned; shownPin.active = true
        assert("…but not the pin on screen, which is only rebuilt if it stopped answering",
               !shouldRefreshAfterSleep(shownPin))
        assert("a Today tab is left to the idle sweep", !shouldRefreshAfterSleep(idle))
        var playingPin = pinned; playingPin.playing = true
        var typingPin = pinned; typingPin.hasInput = true
        var keptPin = pinned; keptPin.kept = true
        var privatePin = pinned; privatePin.isPrivate = true
        var parkedPin = pinned; parkedPin.suspended = true
        var blankPin = pinned; blankPin.loaded = false
        assert("a pin playing media, holding a draft, kept loaded, private, parked or blank is left alone",
               [playingPin, typingPin, keptPin, privatePin, parkedPin, blankPin].allSatisfy { !shouldRefreshAfterSleep($0) })
        var loadingPin = pinned; loadingPin.loading = true
        assert("a pin still loading after a night asleep is refreshed", shouldRefreshAfterSleep(loadingPin))
        let bedtime = Date(timeIntervalSince1970: 0)
        assert("a wake with no sleep seen is not a long sleep", !sleptLongEnough(from: nil, to: bedtime))
        assert("a short nap is not a long sleep",
               !sleptLongEnough(from: bedtime, to: bedtime.addingTimeInterval(longSleep - 1)))
        assert("a night is", sleptLongEnough(from: bedtime, to: bedtime.addingTimeInterval(8 * hour)))

        // MARK: keep-loaded sites
        let exact = KeepLoadedRule(host: "example.com")
        let wide = KeepLoadedRule(host: "example.com", subdomains: true)
        assert("an exact rule covers its host and nothing under it",
               exact.matches("example.com") && !exact.matches("app.example.com"))
        assert("a subdomain rule covers the host and everything under it",
               wide.matches("example.com") && wide.matches("app.example.com") && wide.matches("a.b.example.com"))
        assert("a subdomain rule stops at label boundaries",
               !wide.matches("notexample.com") && !wide.matches("example.com.other.test")
                   && !wide.matches("com") && !wide.matches(nil))
        assert("host case and a trailing dot do not matter", wide.matches("App.Example.COM."))
        assert("a rule is read out of a typed host or a pasted address",
               KeepLoadedRule.host(from: " Example.com ") == "example.com"
                   && KeepLoadedRule.host(from: "https://app.example.com:8443/inbox?x=1") == "app.example.com"
                   && KeepLoadedRule.host(from: "") == nil && KeepLoadedRule.host(from: "not a host") == nil
                   && KeepLoadedRule.host(from: "*.example.com") == "example.com"
                   && KeepLoadedRule.host(from: ".example.com") == "example.com"
                   && KeepLoadedRule.host(from: "example..com") == nil
                   && KeepLoadedRule.host(from: "a,b.com") == nil
                   && KeepLoadedRule.host(from: "vane://settings") == nil
                   && KeepLoadedRule.host(from: "bücher.de") == "xn--bcher-kva.de")
        assert("the rule follows the tab's current page, so navigating away ends it",
               KeepLoadedRule.matches(URL(string: "https://app.example.com/a"), in: [wide])
                   && !KeepLoadedRule.matches(URL(string: "https://other.test/"), in: [wide])
                   && !KeepLoadedRule.matches(nil, in: [wide]))
        var kept = idle; kept.kept = true
        var keptStashed = stashedPin; keptStashed.kept = true
        assert("a listed site stays loaded past the idle limit, in a kept-alive Space, and under pressure",
               !shouldSuspend(kept, after: 30 * 60) && !shouldSuspend(keptStashed, after: 30 * 60)
                   && !shouldSuspend(keptStashed, after: 0))
        assert("an unlisted tab beside it still suspends", shouldSuspend(idle, after: 30 * 60))
        let savedRules = UserDefaults.vane.object(forKey: "keepLoaded")
        Prefs.keepLoaded = [exact, wide]
        assert("the list round-trips through defaults", Prefs.keepLoaded == [exact, wide])
        UserDefaults.vane.set(savedRules, forKey: "keepLoaded")
        assert("…and is put back as it was found", UserDefaults.vane.object(forKey: "keepLoaded") as? Data == savedRules as? Data)

        // MARK: LRU under memory pressure
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let a = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!
        let c = UUID(uuidString: "00000000-0000-0000-0000-0000000000CC")!
        let d = UUID(uuidString: "00000000-0000-0000-0000-0000000000DD")!
        let order = lru([(id: b, lastActive: t0 + 300), (id: a, lastActive: t0),
                         (id: d, lastActive: t0 + 900), (id: c, lastActive: t0 + 600)])
        assert("lru puts the least recently used first", order == [a, b, c, d])
        assert("equal timestamps still give a stable total order",
               lru([(id: c, lastActive: t0), (id: a, lastActive: t0), (id: b, lastActive: t0)]) == [a, b, c])
        assert("a warning takes the older half, oldest first",
               victims(order, critical: false) == [a, b])
        assert("a warning with one candidate still takes it",
               victims([a], critical: false) == [a])
        assert("a warning with nothing eligible takes nothing",
               victims([UUID](), critical: false).isEmpty)
        assert("critical takes everything eligible", victims(order, critical: true) == [a, b, c, d])

        // MARK: session format round-trip
        let state = Data("interaction-state-bytes".utf8)
        let entries = [[Session.Entry(url: "https://a.example/", title: "Alpha",
                                      state: state.base64EncodedString()),
                        Session.Entry(url: "https://b.example/", title: "Beta", state: nil)],
                       [Session.Entry(url: "https://c.example/", title: "Gamma", state: nil)]]
        let encoded = Session.encode(entries) ?? Data()
        let decoded = Session.decode(encoded)
        assert("a session round-trips through the new format", decoded == entries)
        assert("the interaction state survives the round-trip",
               decoded.first?.first?.state.flatMap { Data(base64Encoded: $0) } == state)
        assert("window grouping survives the round-trip",
               decoded.count == 2 && decoded[0].count == 2 && decoded[1].count == 1)

        let firstID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
        let identityEntries = [[
            Session.Entry(id: firstID.uuidString, url: "https://same.example/",
                          title: "first", state: Data("first".utf8).base64EncodedString(),
                          kind: .today),
            Session.Entry(id: secondID.uuidString, url: "https://same.example/",
                          title: "second", state: Data("second".utf8).base64EncodedString(),
                          kind: .pinned, home: "https://pin.example/")
        ]]
        let identityData = Session.encode(identityEntries, selected: [secondID.uuidString]) ?? Data()
        let identityBack = Session.decode(identityData)
        assert("v4 keeps duplicate-url tabs as distinct identified entries",
               identityBack == identityEntries && identityBack[0][0].state != identityBack[0][1].state)
        assert("v4 remembers the selected tab by identity",
               Session.decodeSelected(identityData) == [secondID])
        assert("v4 remembers a wandered pin's section and home separately from its page",
               identityBack[0][1].kind == .pinned
               && identityBack[0][1].home == "https://pin.example/"
               && identityBack[0][1].url == "https://same.example/")

        let damaged = Session.normalizedEntries([
            identityEntries[0][0],
            Session.Entry(id: firstID.uuidString, url: "https://same.example/", state: "second"),
            Session.Entry(id: "broken", url: "https://other.example/", title: "Keep me")
        ])
        assert("damaged session IDs recover without collapsing duplicate tabs",
               Set(damaged.compactMap(\.id)).count == 3 && damaged[0] == identityEntries[0][0]
               && damaged[1].state == "second" && damaged[2].title == "Keep me")
        let damagedKind = Data("{\"version\":4,\"windows\":[[{\"url\":\"https://keep.example/\",\"title\":\"Keep\",\"kind\":\"broken\"},{\"url\":\"https://also.example/\",\"kind\":\(TabKind.pinned.rawValue)}]]}".utf8)
        let recovered = Session.decode(damagedKind)
        assert("an unknown tab kind does not discard the rest of a session",
               recovered.first?.count == 2 && recovered.first?.last?.kind == .pinned)

        // The bytes the original URL-only format wrote.
        let legacy = Data(#"[["https://a.example/","https://b.example/"],["https://c.example/"]]"#.utf8)
        let old = Session.decode(legacy)
        assert("an old url-only session file still reads",
               old.map { $0.map(\.url) } == [["https://a.example/", "https://b.example/"],
                                             ["https://c.example/"]])
        assert("an old session file simply has no extra fidelity",
               old.allSatisfy { $0.allSatisfy { $0.title == nil && $0.state == nil } })
        assert("an old session file parks nothing, so those tabs load as they always did",
               Session.parked(old[0]).isEmpty)
        assert("a new session file parks what it knows",
               Session.parked(entries[0]).count == 2
               && Session.parked(entries[0])["https://a.example/"]?.title == "Alpha"
               && Session.parked(entries[0])["https://a.example/"]?.state == state)
        assert("garbage in the session file decodes to nothing, not a crash",
               Session.decode(Data("not json at all".utf8)).isEmpty)
        assert("an empty session file decodes to nothing", Session.decode(Data()).isEmpty)

        // MARK: the per-space sidecar
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vane-suspend-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let profile = ProfileManager.defaultID
        let spaceA = UUID(), spaceB = UUID()
        assert("a space with no sidecar loads empty",
               SpaceState.load(space: spaceA, profileID: profile, in: root).isEmpty)
        SpaceState.save(["https://a.example/": Parked(title: "Alpha", state: state)],
                        space: spaceA, profileID: profile, in: root)
        SpaceState.save(["https://z.example/": Parked(title: "Zulu", state: nil)],
                        space: spaceB, profileID: profile, in: root)
        let backA = SpaceState.load(space: spaceA, profileID: profile, in: root)
        assert("a space's tab state round-trips",
               backA["https://a.example/"]?.state == state && backA["https://a.example/"]?.title == "Alpha")
        assert("writing one space leaves the other alone",
               SpaceState.load(space: spaceB, profileID: profile, in: root)["https://z.example/"]?.title == "Zulu")
        assert("the sidecar is per profile",
               SpaceState.load(space: spaceA, profileID: UUID(), in: root).isEmpty)
        assert("the sidecar file lands under the profile's own name",
               SpaceState.url(for: profile, in: root).lastPathComponent == "spacestate.json")
        assert("a row that never left home says nothing about where it is",
               backA["https://a.example/"]?.page == nil)

        // A pinned row browsed away from the page it was pinned at. The Space's list names it
        // by its home, so that is the key it has to be findable under — this is the round
        // trip a Space rebuilt from disk makes, and the one that used to come up empty and
        // leave the row named after its host. See `TabStore.saveCurrentSpace`.
        let home = "https://github.example/vane", pin = URL(string: home)!
        let wander = URL(string: "https://github.example/vane/pull/1")!
        let spaceC = UUID()
        SpaceState.save([home: Parked(title: "Pinned titles", state: state).on(wander)],
                        space: spaceC, profileID: profile, in: root)
        let backC = SpaceState.load(space: spaceC, profileID: profile, in: root)
        assert("a wandered pinned row is filed under the home its Space names it by",
               backC[home]?.title == "Pinned titles" && backC[home]?.state == state)
        assert("…and says which page that state came from, so the switch back is not a × home",
               backC[home]?.page == wander)

        // The rule that fills the file, driven with no tab in the room. See
        // `TabStore.sidecarEntry`, the one writer, and `TabStore.restore` at the other end.
        let row = Parked(title: "Pinned titles", state: state)
        let atHome = TabStore.sidecarEntry(page: pin, home: pin, snapshot: row)
        assert("a row on the page it was pinned at is filed under it, saying nothing about where it is",
               atHome?.key == home && atHome?.parked.state == state && atHome?.parked.page == nil)
        let wandered = TabStore.sidecarEntry(page: wander, home: pin, snapshot: row)
        assert("a wandered row is filed under its home alone, carrying the page it was on",
               wandered?.key == home && wandered?.parked.page == wander
                   && wandered?.parked.state == state)
        let today = TabStore.sidecarEntry(page: wander, home: nil, snapshot: Parked(title: "Pull 1"))
        assert("a Today tab has no home, so it is filed under the page it is on",
               today?.key == wander.absoluteString && today?.parked.page == nil)
        let pdf = URL(string: "file:///Users/someone/paper.pdf")!
        assert("a page that is not web stays out of a file every reader hands http urls to",
               TabStore.sidecarEntry(page: pdf, home: nil, snapshot: Parked(title: "paper.pdf")) == nil)
        assert("…and so does a row that has wandered onto one",
               TabStore.sidecarEntry(page: pdf, home: pin, snapshot: row) == nil)
        assert("a row whose whereabouts are unknown is not filed at all",
               TabStore.sidecarEntry(page: nil, home: pin, snapshot: row) == nil)

        // The bytes a sidecar written before the page field holds: `t` and nothing else.
        let oldRoot = fm.temporaryDirectory.appendingPathComponent("vane-spacestate-\(UUID().uuidString)")
        try? fm.createDirectory(at: oldRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: oldRoot) }
        let spaceD = UUID()
        try? Data(#"{"\#(spaceD.uuidString)":{"https://a.example/":{"t":"Alpha"}}}"#.utf8)
            .write(to: SpaceState.url(for: profile, in: oldRoot))
        let oldBack = SpaceState.load(space: spaceD, profileID: profile, in: oldRoot)
        assert("a sidecar written before the page field still reads, and parks at its key",
               oldBack["https://a.example/"]?.title == "Alpha"
                   && oldBack["https://a.example/"]?.page == nil)

        // MARK: defaults
        let defaults = UserDefaults.vane
        let hadToggle = defaults.object(forKey: "suspendTabs")
        let hadInterval = defaults.object(forKey: "suspendAfter")
        defer {
            defaults.set(hadToggle, forKey: "suspendTabs")
            defaults.set(hadInterval, forKey: "suspendAfter")
        }
        defaults.removeObject(forKey: "suspendTabs")
        defaults.removeObject(forKey: "suspendAfter")
        assert("suspension is on out of the box", Prefs.suspendTabs)
        assert("the default interval is 30 minutes", Prefs.suspendAfter == 30 * 60)
        Prefs.suspendTabs = false
        assert("the toggle round-trips off", Prefs.suspendTabs == false)
        Prefs.suspendTabs = true
        assert("the toggle round-trips on", Prefs.suspendTabs == true)
        Prefs.suspendAfter = 90
        assert("the interval round-trips", Prefs.suspendAfter == 90)
        defaults.set(0, forKey: "suspendAfter")
        assert("a zero interval in defaults falls back to the default, not to instant",
               Prefs.suspendAfter == 30 * 60)
        defaults.set(-5, forKey: "suspendAfter")
        assert("a negative interval in defaults falls back too", Prefs.suspendAfter == 30 * 60)

        return out
    }
}
