import vane
import AppKit
import WebKit

extension Archive {
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        let t0 = Date(timeIntervalSince1970: 0)
        let a = Entry(url: "https://a.example", title: "A", at: t0)
        let b = Entry(url: "https://b.example", title: "B", at: t0)
        out.append(("archiving puts the newest entry first",
                    merged([a], adding: b, limit: 10).map(\.url) == [b.url, a.url]))
        var again = a; again.title = "A again"
        out.append(("re-archiving a url moves it to the top instead of listing it twice",
                    merged([a, b], adding: again, limit: 10) == [again, b]))
        out.append(("the list is capped, oldest off the end",
                    merged([a, b], adding: Entry(url: "https://c.example", title: "C", at: t0),
                           limit: 2).count == 2))

        // The on-disk format: an archive written before entries knew about Spaces must still
        // decode, or upgrading would empty everybody's Library.
        let old = Data(#"[{"url":"https://a.example","title":"A","at":0}]"#.utf8)
        let decoded = try? JSONDecoder().decode([Entry].self, from: old)
        out.append(("an entry written before Spaces and Little Arc existed still decodes",
                    decoded?.count == 1 && decoded?.first?.space == nil
                        && decoded?.first?.isLittleArc == false))
        out.append(("a new entry round-trips its Space and its Little Arc flag", {
            var e = a
            e.space = UUID()
            e.littleArc = true
            guard let d = try? JSONEncoder().encode([e]),
                  let back = try? JSONDecoder().decode([Entry].self, from: d) else { return false }
            return back == [e] && back[0].isLittleArc
        }()))

        let hour: TimeInterval = 3600
        out.append(("an idle Today tab is due after the interval",
                    due(kind: .today, idle: 13 * hour, after: 12 * hour, active: false, loaded: true)))
        out.append(("a Today tab inside the interval is not",
                    !due(kind: .today, idle: 11 * hour, after: 12 * hour, active: false, loaded: true)))
        out.append(("a pinned tab never auto-archives",
                    !due(kind: .pinned, idle: 400 * hour, after: 12 * hour, active: false, loaded: true)))
        out.append(("a favourite never auto-archives",
                    !due(kind: .favourite, idle: 400 * hour, after: 12 * hour, active: false, loaded: true)))
        out.append(("the tab being looked at never auto-archives",
                    !due(kind: .today, idle: 400 * hour, after: 12 * hour, active: true, loaded: true)))
        out.append(("a tab with nothing loaded is not archived out from under the user",
                    !due(kind: .today, idle: 400 * hour, after: 12 * hour, active: false, loaded: false)))
        // `archiveIdleToday` passes `TabAddress.restorable` as `loaded`: a file:// tab
        // has no archive entry to come back from, so it is never swept.
        out.append(("a file tab counts as unloaded for the idle sweep; a web page does not",
                    !TabAddress.restorable(URL(string: "file:///tmp/a.html"))
                        && TabAddress.restorable(URL(string: "https://a.example"))))
        out.append(("\"Never\" means never",
                    !due(kind: .today, idle: 4000 * hour, after: 0, active: false, loaded: true)))

        // The media exemption, driven off a stand-in for `TabAudio.playingIDs`.
        let noisy = UUID(), quiet = UUID()
        let playing: Set<UUID> = [noisy]
        func sweepable(_ id: UUID, idle: TimeInterval) -> Bool {
            due(kind: .today, idle: idle, after: 12 * hour, active: false, loaded: true,
                playing: playing.contains(id))
        }
        out.append(("a tab playing media is never auto-archived", !sweepable(noisy, idle: 400 * hour)))
        out.append(("the tab beside it still is", sweepable(quiet, idle: 400 * hour)))

        // Where the idle clock starts. `lastQuiet` is what stops eight hours of playback
        // being read as eight hours of idling the moment the sound stops.
        let clicked = t0, stopped = t0.addingTimeInterval(8 * hour)
        out.append(("the clock runs from the last click when nothing ever played",
                    idle(now: stopped, lastActive: clicked, lastQuiet: .distantPast) == 8 * hour))
        out.append(("…and from the moment the sound stopped when it did",
                    idle(now: stopped, lastActive: clicked, lastQuiet: stopped) == 0))
        out.append(("a tab that has just gone quiet is not archived on the next sweep",
                    !due(kind: .today,
                         idle: idle(now: stopped, lastActive: clicked, lastQuiet: stopped),
                         after: 12 * hour, active: false, loaded: true)))
        out.append(("a click after the sound stopped still wins",
                    idle(now: stopped.addingTimeInterval(hour), lastActive: stopped.addingTimeInterval(hour),
                         lastQuiet: stopped) == 0))
        // The clock a tab comes back from disk with.
        out.append(("a clock written down carries on, time spent quit included",
                    clock(saved: clicked, notBefore: .distantPast, now: stopped) == clicked))
        out.append(("…but one from a restored backup starts at the restore",
                    clock(saved: clicked, notBefore: stopped, now: stopped) == stopped))
        out.append(("…and one from a clock since put back is not in the future",
                    clock(saved: stopped, notBefore: .distantPast, now: clicked) == clicked))
        out.append(("every offered interval but Never is a real duration",
                    Prefs.archiveChoices.filter { $0.after > 0 }.count == 4
                        && Prefs.archiveChoices.last?.after == 0))
        return out
    }
}

extension LinkContextWebView {
    package nonisolated static func check() -> [(String, Bool)] {
        let first = URL(string: "https://example.test/actual-link?q=one")!
        let timely: [String: Any] = ["url": first.absoluteString, "at": 1_000_100.0]
        let stale: [String: Any] = ["url": first.absoluteString, "at": 999_900.0]
        let rounded: [String: Any] = ["url": first.absoluteString, "at": 999_995.0]
        let sourceProfile = UUID(), otherProfile = UUID()
        let gh = URL(string: "https://github.com/notnaki/vane/pulls")!
        return [
            ("a parked row is called what was saved for it",
             TabStore.parkedTitle(saved: "Pull requests · notnaki/vane", remembered: nil, url: gh)
                == "Pull requests · notnaki/vane"),
            ("…but a saved host label is not a name, and history gets its turn",
             TabStore.parkedTitle(saved: "github.com", remembered: "Pull requests", url: gh) == "Pull requests"),
            ("…and a host label in both is a host label the page will replace, not a name",
             TabStore.parkedTitle(saved: "github.com", remembered: "New Tab", url: gh) == "github.com"),
            ("script URLs cannot open through the menu", link(from: "javascript:alert(1)") == nil),
            ("external-app URLs are not offered as tabs", link(from: "mailto:me@example.test") == nil),
            ("relative messages cannot reuse the current page URL", link(from: "/relative") == nil),
            ("web URLs retain their complete destination", link(from: first.absoluteString) == first),
            ("the current right-click accepts its trusted context event",
             link(from: timely, armedAt: 1_000.0, now: 1_000.2) == first),
            ("millisecond script timestamps tolerate native clock precision",
             link(from: rounded, armedAt: 1_000.0, now: 1_000.1) == first),
            ("a context event arriving after its menu closed is ignored",
             link(from: timely, armedAt: nil, now: 1_000.2) == nil),
            ("a delayed context event cannot attach to the next right-click",
             link(from: stale, armedAt: 1_000.0, now: 1_000.2) == nil),
            ("an unreasonably delayed context event is ignored",
             link(from: timely, armedAt: 1_000.0, now: 1_003.0) == nil),
            ("a floating link can use its matching ordinary window", acceptsDestination(
                sourceProfile: sourceProfile, sourcePrivate: false,
                targetProfile: sourceProfile, targetPrivate: false, targetIsLittle: false)),
            ("a floating link cannot cross profiles", !acceptsDestination(
                sourceProfile: sourceProfile, sourcePrivate: false,
                targetProfile: otherProfile, targetPrivate: false, targetIsLittle: false)),
            ("a private floating link cannot enter ordinary browsing", !acceptsDestination(
                sourceProfile: sourceProfile, sourcePrivate: true,
                targetProfile: sourceProfile, targetPrivate: false, targetIsLittle: false)),
            ("a context-menu tab cannot be another floating window", !acceptsDestination(
                sourceProfile: sourceProfile, sourcePrivate: false,
                targetProfile: sourceProfile, targetPrivate: false, targetIsLittle: true)),
        ]
    }
}

extension TabRowGlyph {
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        assert("a Today tab's × closes it, loaded or not",
               decide(kind: .today, suspended: false, pane: false) == .close
                   && decide(kind: .today, suspended: true, pane: false) == .close)
        assert("a favourite keeps the tile behaviour it had",
               decide(kind: .favourite, suspended: false, pane: false) == .close
                   && decide(kind: .favourite, suspended: true, pane: false) == .close)
        assert("a loaded pinned tab unloads rather than closing",
               decide(kind: .pinned, suspended: false, pane: false) == .unload)
        assert("a pinned tab with nothing loaded unpins",
               decide(kind: .pinned, suspended: true, pane: false) == .unpin)
        assert("no state of a pinned row closes it",
               ![true, false].map { decide(kind: .pinned, suspended: $0, pane: false) }
                   .contains(.close))
        assert("only a pinned tab is ever unloaded or unpinned",
               TabKind.allCases.filter { $0 != .pinned }.allSatisfy { k in
                   [true, false].allSatisfy { decide(kind: k, suspended: $0, pane: false) == .close }
               })
        assert("unloading is offered exactly once, and only while there is a page",
               decide(kind: .pinned, suspended: false, pane: false) == .unload
                   && decide(kind: .pinned, suspended: true, pane: false) != .unload)

        // --- A pane closes as a pane, whatever it is a pane of ---
        assert("a pinned tab used as a pane closes, rather than unloading",
               decide(kind: .pinned, suspended: false, pane: true) == .close)
        assert("…and a parked one closes rather than unpinning",
               decide(kind: .pinned, suspended: true, pane: true) == .close)
        assert("no pane of any kind, in any state, is a two-step",
               TabKind.allCases.allSatisfy { k in
                   [true, false].allSatisfy { decide(kind: k, suspended: $0, pane: true) == .close }
               })

        // --- The state a × meets right after a parked pinned row is clicked ---
        // `resume` clears `parkedURL` before `WKWebView.url` has caught up with the load it
        // was just handed, so for the width of that gap the tab has no url at all. It is not
        // suspended, so it is a page being loaded and the press unloads it — the old input,
        // "suspended *or* it has no url", read the same instant as "nothing left to unload"
        // and took the pin off in one click.
        assert("a pinned tab that has just resumed and has no url yet still unloads",
               decide(kind: .pinned, suspended: false, pane: false) == .unload)
        // …and the unload it asked for finds nothing to park, because `WKWebView.url` has
        // not caught up. That must not fall through to taking the pin off.
        assert("an unload with a page on its way in does not go on to unpin",
               !unpinsWithNothingParked(hasEverLoaded: true))
        assert("an unload on a pinned row that never held a page takes the pin off instead",
               unpinsWithNothingParked(hasEverLoaded: false))

        // --- The last pane of a split being dissolved is still a pane ---
        // "Close Split View" archives the split's tabs one at a time, and `dropPane` folds a
        // split back into a plain tab at two panes — so `splits` says the last id is no pane
        // at all by the time it is closed. Both halves have to read as a pane, or that last
        // one unloads, or unpins itself, instead of leaving the split.
        assert("a pane the splits still know about is a pane", isPane(inSplit: true, forced: false))
        assert("…and so is one a dissolving split has already let go of",
               isPane(inSplit: false, forced: true))
        assert("an ordinary close is no pane close", !isPane(inSplit: false, forced: false))
        assert("the last pane of a dissolving split closes, parked or not",
               [true, false].allSatisfy { parked in
                   decide(kind: .pinned, suspended: parked,
                          pane: isPane(inSplit: false, forced: true)) == .close
               })
        assert("…while the same pinned row closed on its own is still the two-step",
               decide(kind: .pinned, suspended: true,
                      pane: isPane(inSplit: false, forced: false)) == .unpin)
        // --- A row that has wandered off its own page: page → home → unpin ---
        // `atHome` is the only new input, and it only ever speaks about a *parked* pinned
        // row: one with a page still loaded already unloads, and every other row closes.
        assert("a parked pinned row browsed away from its page goes home, not out of Pinned",
               decide(kind: .pinned, suspended: true, pane: false, atHome: false) == .unload)
        assert("…and the press after that, on a row back on its own page, takes the pin off",
               decide(kind: .pinned, suspended: true, pane: false, atHome: true) == .unpin)
        assert("a loaded pinned row unloads whether it has wandered or not",
               [true, false].allSatisfy {
                   decide(kind: .pinned, suspended: false, pane: false, atHome: $0) == .unload
               })
        assert("the × on a wandered parked row draws the minus, not the × that would unpin",
               decide(kind: .pinned, suspended: true, pane: false, atHome: false).symbol == "minus")
        assert("a wandered row is never closed, and never a two-step twice over",
               [true, false].allSatisfy {
                   decide(kind: .pinned, suspended: $0, pane: false, atHome: false) == .unload
               })
        assert("a pane is a pane wherever its tab has been",
               TabKind.allCases.allSatisfy { k in
                   decide(kind: k, suspended: true, pane: true, atHome: false) == .close
               })
        assert("nothing outside Pinned reads home at all",
               TabKind.allCases.filter { $0 != .pinned }.allSatisfy { k in
                   decide(kind: k, suspended: true, pane: false, atHome: false) == .close
               })
        // A row with no home — pinned while it was still blank — is at home by definition,
        // so `Tab.atHome` hands `true` in and the whole table is the one it always was.
        assert("with no home to go back to, every answer is the one from before",
               TabKind.allCases.allSatisfy { k in
                   [true, false].allSatisfy { s in
                       [true, false].allSatisfy { p in
                           decide(kind: k, suspended: s, pane: p)
                               == decide(kind: k, suspended: s, pane: p, atHome: true)
                       }
                   }
               })

        // --- The favicon's return arrow, at the other end of the same row ---
        assert("a wandered row offers to go home under the pointer",
               showsGoHome(stays: true, atHome: false, hovering: true))
        assert("a row at home keeps its favicon, and so does every Today tab",
               !showsGoHome(stays: true, atHome: true, hovering: true)
                   && !showsGoHome(stays: false, atHome: false, hovering: true))
        assert("nothing swaps a favicon out from under a pointer that is not there",
               ![true, false].contains { showsGoHome(stays: true, atHome: $0, hovering: false) })

        assert("the minus is only ever the unload glyph",
               TabRowGlyph.allCases.filter { $0.symbol == "minus" } == [.unload])
        assert("every state says out loud what it will do",
               TabRowGlyph.allCases.allSatisfy {
                   !$0.verb.isEmpty && !$0.spoken.isEmpty && $0.verb.hasSuffix("Tab")
               })
        return out
    }
}

extension Files {
    // MARK: - check

    package nonisolated static func check() -> [(String, Bool)] {
        let pdf = URL(fileURLWithPath: "/tmp/report.pdf")
        let folder = URL(fileURLWithPath: "/tmp/papers", isDirectory: true)
        let zip = URL(fileURLWithPath: "/tmp/archive.zip")
        let page = URL(fileURLWithPath: "/tmp/index.html")
        let shot = URL(fileURLWithPath: "/tmp/shot.PNG")
        let remote = URL(string: "https://example.com/a.pdf")!
        let wwwRemote = URL(string: "https://www.example.com/a.pdf")!
        return [
            ("a pdf is opened", opens([pdf]) == [pdf]),
            ("html, png, jpeg, gif, svg and webp are opened",
             opens(["a.html", "b.png", "c.jpeg", "d.gif", "e.svg", "f.webp"]
                .map { URL(fileURLWithPath: "/tmp/\($0)") }).count == 6),
            ("a folder is refused", opens([folder]).isEmpty),
            ("an unsupported type is refused", opens([zip]).isEmpty),
            ("an extensionless file is refused", opens([URL(fileURLWithPath: "/tmp/README")]).isEmpty),
            ("an http url is refused — this is the *file* filter", opens([remote]).isEmpty),
            ("the extension is matched case-insensitively", opens([shot]) == [shot]),
            ("a mixed drop keeps only the openable files, in order",
             opens([zip, pdf, folder, page]) == [pdf, page]),
            ("an empty drop opens nothing", opens([]).isEmpty),

            ("a page's own title wins", title(page: "Hello", url: pdf) == "Hello"),
            ("a file with no page title falls back to its name",
             title(page: "", url: pdf) == "report.pdf"),
            ("a titleless remote document falls back to its URL filename",
             title(page: nil, url: remote) == "a.pdf"),
            ("no page at all is New Tab", title(page: nil, url: nil) == "New Tab"),
            ("a waking pinned tab keeps its cached title before WebKit reloads",
             restoredTitle(cached: "Readable title", placeholderURL: remote,
                           page: nil, url: remote).title == "Readable title"),
            ("live suspension starts the cached-title placeholder lifecycle",
             restoredTitle(cached: "Readable title",
                           placeholderURL: restorationPlaceholder(for: remote),
                           page: nil, url: remote).title == "Readable title"),
            ("a waking pinned tab keeps its cached title before WebKit restores its URL",
             restoredTitle(cached: "Readable title", placeholderURL: remote,
                           page: nil, url: nil).title == "Readable title"),
            ("a waking pinned tab keeps its cached title through WebKit's provisional host title",
             restoredTitle(cached: "Readable title", placeholderURL: remote,
                           page: "example.com", url: remote)
                == (title: "Readable title", placeholderURL: remote)),
            ("a settled raw-host title replaces stale cached text",
             settledRestoredTitle(cached: "Readable title", placeholderURL: remote,
                                  page: "example.com", url: remote)
                == (title: "example.com", placeholderURL: nil)),
            ("a settled stripped-www title replaces stale cached text",
             settledRestoredTitle(cached: "Readable title", placeholderURL: wwwRemote,
                                  page: "example.com", url: wwwRemote)
                == (title: "example.com", placeholderURL: nil)),
            ("a settled titleless page keeps cached text without keeping the placeholder",
             settledRestoredTitle(cached: "Readable title", placeholderURL: remote,
                                  page: nil, url: remote)
                == (title: "Readable title", placeholderURL: nil)),
            ("a live page title replaces the cached pinned title",
             restoredTitle(cached: "Readable title", placeholderURL: remote,
                           page: "Live title", url: remote)
                == (title: "Live title", placeholderURL: nil)),
            ("navigation drops a pinned title placeholder",
             restoredTitle(cached: "Readable title", placeholderURL: remote,
                           page: nil, url: URL(string: "https://example.org")!)
                == (title: "example.org", placeholderURL: nil)),

            ("the pill shows a file by name", pillLabel(pdf) == "report.pdf"),
            ("the pill shows a site by host", pillLabel(remote) == "example.com"),
            ("the pill drops www.",
             pillLabel(URL(string: "https://www.example.com/a")!) == "example.com"),
            ("the pill keeps a host that merely starts with www",
             pillLabel(URL(string: "https://wwwx.example.com")!) == "wwwx.example.com"),
            ("the pill has nothing to say about about:blank",
             pillLabel(URL(string: "about:blank")!) == nil),
            ("the pill has nothing to say with no page", pillLabel(nil) == nil),
        ]
    }
}

extension AirTraffic {
    // MARK: - check

    package nonisolated static func check() -> [(String, Bool)] {
        let work = Space(name: "Work", profileID: UUID())
        let gone = UUID()
        let spaces = [work]
        func rule(_ match: Match, _ pattern: String, _ to: Destination) -> Rule {
            Rule(match: match, pattern: pattern, destination: to.tag)
        }
        let gh = URL(string: "https://github.com/vane/pulls?q=is%3Aopen")!
        let ex = URL(string: "https://example.com/A")!
        func equals(_ pattern: String, _ link: String) -> Bool {
            route(url: URL(string: link)!, rules: [rule(.isEqualTo, pattern, .littleArc)], spaces: spaces) == .littleArc
        }
        let schemeless = equals("github.com/", "https://github.com/notnaki")
            && equals("localhost:3000", "http://localhost:3000/")
            && equals("github.com/notnaki", "https://github.com/notnaki")
            && !equals("localhost:3000", "http://localhost:3000/a")

        var out: [(String, Bool)] = [
            ("a \u{201C}contains\u{201D} rule matches anywhere in the url",
             route(url: gh, rules: [rule(.contains, "pulls", .littleArc)], spaces: spaces)
                == .littleArc),
            ("\u{2026}including in the host",
             route(url: gh, rules: [rule(.contains, "github.com", .space(work.id))], spaces: spaces)
                == .space(work.id)),
            ("\u{201C}contains\u{201D} is case-insensitive",
             route(url: gh, rules: [rule(.contains, "GitHub.COM", .littleArc)], spaces: spaces)
                == .littleArc),
            ("a \u{201C}contains\u{201D} rule that is nowhere in the url does not match",
             route(url: gh, rules: [rule(.contains, "figma", .littleArc)], spaces: spaces) == nil),
            ("\u{201C}is equal to\u{201D} matches the host on its own",
             route(url: gh, rules: [rule(.isEqualTo, "github.com", .mostRecentSpace)], spaces: spaces)
                == .mostRecentSpace),
            ("\u{2026}case-insensitively",
             route(url: gh, rules: [rule(.isEqualTo, "GITHUB.COM", .littleArc)], spaces: spaces)
                == .littleArc),
            ("\u{201C}is equal to\u{201D} matches the whole url",
             route(url: gh, rules: [rule(.isEqualTo, gh.absoluteString, .littleArc)], spaces: spaces)
                == .littleArc),
            ("\u{201C}is equal to\u{201D} is not \u{201C}contains\u{201D}",
             route(url: gh, rules: [rule(.isEqualTo, "github", .littleArc)], spaces: spaces) == nil),
            ("a rule in the user's own letters matches the encoded url",
             [("münchen.de", Match.isEqualTo), ("münchen.de", .contains), ("Übung", .contains), ("https://münchen.de/Übung", .isEqualTo)]
                .allSatisfy { route(url: URL(string: "https://münchen.de/Übung")!, rules: [rule($0.1, $0.0, .littleArc)], spaces: spaces) == .littleArc }),
            ("a site's address matches with or without its last slash",
             route(url: URL(string: "https://github.com/")!, rules: [rule(.isEqualTo, "https://github.com", .littleArc)], spaces: spaces) == .littleArc),
            ("…and an address typed without its scheme is the same page, port and path included",
             schemeless),
            ("a path is compared case-sensitively, unlike a host",
             route(url: ex, rules: [rule(.isEqualTo, "https://example.com/a", .littleArc)],
                   spaces: spaces) == nil),
            ("the first matching rule wins",
             route(url: gh, rules: [rule(.contains, "github", .littleArc),
                                    rule(.contains, "github", .mostRecentSpace)],
                   spaces: spaces) == .littleArc),
            ("\u{2026}and rules before it that do not match are stepped over",
             route(url: gh, rules: [rule(.contains, "figma", .mostRecentSpace),
                                    rule(.contains, "github", .littleArc)],
                   spaces: spaces) == .littleArc),
            ("a rule pointing at a deleted Space is skipped",
             route(url: gh, rules: [rule(.contains, "github", .space(gone))], spaces: spaces) == nil),
            ("\u{2026}and the rules under it still get their turn",
             route(url: gh, rules: [rule(.contains, "github", .space(gone)),
                                    rule(.contains, "github", .littleArc)],
                   spaces: spaces) == .littleArc),
            ("an empty pattern never matches",
             route(url: gh, rules: [rule(.contains, "", .littleArc)], spaces: spaces) == nil),
            ("\u{2026}nor does one that is only spaces",
             route(url: gh, rules: [rule(.isEqualTo, "   ", .littleArc)], spaces: spaces) == nil),
            ("no rules at all means the preference decides",
             route(url: gh, rules: [], spaces: spaces) == nil),
            ("a rule whose destination is not a tag we know is skipped",
             route(url: gh, rules: [Rule(match: .contains, pattern: "github", destination: "?")],
                   spaces: spaces) == nil),
            ("a destination survives the round-trip through its tag",
             Destination(tag: Destination.littleArc.tag) == .littleArc
                && Destination(tag: Destination.mostRecentSpace.tag) == .mostRecentSpace
                && Destination(tag: Destination.space(work.id).tag) == .space(work.id)),
            ("a rule round-trips through JSON, which is how it is stored", {
                let one = rule(.isEqualTo, "figma.com", .space(work.id))
                guard let data = try? JSONEncoder().encode([one]) else { return false }
                return decode(data) == [one]
            }()),
            ("userinfo is not part of the url a rule reads", {
                // `https://github.com@evil.com/` is served by evil.com. A rule that files
                // github.com under a Space must not file this page there too.
                let spoof = URL(string: "https://github.com@evil.com/x")!
                return route(url: spoof, rules: [rule(.contains, "github.com", .littleArc)],
                             spaces: spaces) == nil
            }()),
            ("\u{2026}and the host it really is still matches",
             route(url: URL(string: "https://github.com@evil.com/x")!,
                   rules: [rule(.contains, "evil.com", .littleArc)], spaces: spaces)
                == .littleArc),
            ("a url with no userinfo is read exactly as it arrived",
             matchable(gh) == gh.absoluteString),
            ("a pattern's surrounding whitespace and newlines are ignored",
             route(url: gh, rules: [rule(.isEqualTo, " github.com \n", .littleArc)],
                   spaces: spaces) == .littleArc),
        ]

        // Reordering. The arithmetic that decides what "first match wins" means.
        let (a, b, c) = (UUID(), UUID(), UUID())
        out += [
            ("dragging the first rule onto the last one lands it above the last",
             reordered([a, b, c], moving: a, onto: c) == [b, a, c]),
            ("dragging the last rule onto the first one puts it first",
             reordered([a, b, c], moving: c, onto: a) == [c, a, b]),
            ("dragging a rule one row down leaves it where it was, which is above that row",
             reordered([a, b, c], moving: a, onto: b) == [a, b, c]),
            ("dragging a rule one row up swaps the pair",
             reordered([a, b, c], moving: b, onto: a) == [b, a, c]),
            ("dragging a rule onto itself is not a move",
             reordered([a, b, c], moving: a, onto: a) == nil),
            ("a drag carrying something that is not one of these rules is refused",
             reordered([a, b, c], moving: UUID(), onto: b) == nil),
            ("\u{2026}and so is a drop on a rule that is no longer there",
             reordered([a, b, c], moving: a, onto: UUID()) == nil),
            ("every rule survives a reorder",
             reordered([a, b, c], moving: a, onto: c)?.count == 3),
        ]

        // Decoding. One unreadable rule must not cost the user the rest of the list.
        let good = #"{"id":"\#(a.uuidString)","match":"contains","pattern":"x","destination":"little"}"#
        let good2 = #"{"id":"\#(b.uuidString)","match":"isEqualTo","pattern":"y","destination":"recent"}"#
        let bad = #"{"id":"\#(c.uuidString)","match":"startsWith","pattern":"z","destination":"little"}"#
        out += [
            ("a stored list decodes", decode(Data("[\(good),\(good2)]".utf8)).count == 2),
            ("one rule written by a newer Vane is dropped, not the whole list",
             decode(Data("[\(good),\(bad),\(good2)]".utf8)).map(\.pattern) == ["x", "y"]),
            ("\u{2026}and the surviving rules keep their order",
             decode(Data("[\(bad),\(good2),\(good)]".utf8)).map(\.pattern) == ["y", "x"]),
            ("a list that is not a list at all decodes as no rules",
             decode(Data("not json".utf8)).isEmpty),
            ("nothing stored means no rules", decode(nil).isEmpty),
        ]

        return out
    }
}

extension Predictive {
    package static func check() -> [(String, Bool)] {
        func o(_ s: String) -> String? { origin(URL(string: s))?.absoluteString }
        return [
            ("a public https link warms its origin only", o("https://Example.com/a/b?q=secret#x") == "https://example.com"),
            ("the default port is warmed", o("https://example.com:443/x") == "https://example.com"),
            ("another port is not", o("https://example.com:8443/x") == nil),
            ("a hex IPv4 host is not warmed", o("https://0x7f.1/") == nil && o("https://0xc0.0xa8.1.1/") == nil),
            ("a host ending in a number is not warmed", o("https://127.0.0.0x1/") == nil && o("https://10.0.0.010/") == nil),
            ("plain http is not warmed", o("http://example.com/") == nil),
            ("an IP literal is not warmed", o("https://192.168.1.1/") == nil),
            ("an IPv6 literal is not warmed", o("https://[::1]/") == nil),
            ("localhost is not warmed", o("https://localhost/") == nil),
            ("a .local host is not warmed", o("https://printer.local/") == nil),
            ("a single-label intranet host is not warmed", o("https://intranet/") == nil),
            ("credentials in a link are not warmed", o("https://user:pw@example.com/") == nil),
            ("a non-web scheme is not warmed", o("file:///etc/passwd") == nil),
        ]
    }
}

extension URLHandling {
    // MARK: - check

    /// Pure url-vetting assertions; nothing here touches LaunchServices or the network.
    package static func check() -> [(String, Bool)] {
        [
            ("https url from another app is accepted",
             normalize("https://example.com/a?b=c#d")?.absoluteString == "https://example.com/a?b=c#d"),
            ("http url is accepted", normalize("http://example.com") != nil),
            ("file url is accepted (Open With on a .html file)", normalize("file:///tmp/x.html") != nil),
            ("surrounding whitespace is tolerated", normalize("  https://example.com \n") != nil),
            ("javascript: url is refused", normalize("javascript:alert(1)") == nil),
            ("data: url is refused", normalize("data:text/html,<h1>hi") == nil),
            ("scheme match is case-insensitive", normalize("HTTPS://example.com") != nil),
            ("a bare hostname is refused (GetURL always carries a scheme)",
             normalize("example.com") == nil),
            ("empty input is refused", normalize("") == nil),
            // Vane's own scheme is read inside a page, in `decidePolicyFor`, and nowhere
            // else. A GetURL event is attacker-reachable, and the bundle deliberately
            // declares no `vane:` handler, precisely so this can never be how a live
            // folder's sign-in "comes back" — see `ExternalApps.ownScheme`.
            ("vane: from another app is refused, sign-in redirect and all",
             normalize("vane://oauth/github?code=abc&state=xyz") == nil),
            ("percent-escapes survive normalization",
             normalize("https://example.com/a%20b")?.absoluteString == "https://example.com/a%20b"),
        ]
    }
}

extension VanePages {
    // MARK: check

    package static func check() -> [(String, Bool)] {
        func url(_ s: String) -> URL { URL(string: s)! }
        let settings = url("vane://settings"), extensions = url("vane://extensions")
        return [
            ("vane://settings opens the first section", VanePage(settings) == .settings(.passwords)),
            ("a section is read from the path", VanePage(url("vane://settings/privacy")) == .settings(.privacy)
                && VanePage(url("vane://settings/search")) == .settings(.search)
                && VanePage(url("vane://Settings/Passwords")) == .settings(.passwords)),
            ("an unknown section opens the first one", VanePage(url("vane://settings/nope")) == .settings(.passwords)),
            ("clear browsing data is Privacy with its dialog",
             VanePage(url("vane://settings/clearBrowserData")) == .settings(.clearBrowserData)
                && VaneSettingsSection.clearBrowserData.pane == .privacy
                && VaneSettingsSection.clearBrowserData.privacyRequest == .clearData
                && VanePage.settings(.siteData).url.absoluteString == "vane://settings/privacy"),
            ("vane://extensions is an alias of the Extensions section",
             VanePage(extensions) == .settings(.extensions) && VanePage(url("vane://Extensions")) == .extensions
                && VanePage(url("vane://settings/extensions")) == .extensions),
            ("addresses are canonical", VanePage.settings(.search).url.absoluteString == "vane://settings/search"
                && VanePage.extensions.url.absoluteString == "vane://settings/extensions"),
            ("query, fragment, port, credentials and deeper paths are refused",
             [url("vane://settings/passwords?profile=x"), url("vane://settings#passwords"),
              url("vane://settings:80"), url("vane://me@settings"), url("vane://settings/passwords/x"),
              url("vane://extensions/abc")].allSatisfy { VanePage($0) == nil }),
            ("other schemes and Vane's other addresses are not internal pages",
             [url("https://settings"), url("vane://easel/\(UUID().uuidString)"),
              url("vane://oauth/github")].allSatisfy { VanePage($0) == nil }),
            ("web content can never open an internal page",
             VanePage.route(settings, from: .web) == .refuse
                && VanePage.route(extensions, from: .web) == .refuse
                && VanePage.route(url("vane://settings/extensions"), from: .web) == .refuse
                && VanePage.route(url("vane://settings/clearBrowserData"), from: .web) == .refuse),
            ("…and WebKit cancels every vane: navigation before that",
             ExternalApps.isOwn(settings.scheme) && ExternalApps.isOwn("VANE")),
            ("…and another app's GetURL event is refused", URLHandling.normalize("vane://settings") == nil),
            ("app code and typed addresses open them",
             VanePage.route(settings, from: .app) == .page(.settings(.passwords))
                && VanePage.route(extensions, from: .app) == .page(.settings(.extensions))),
            ("web addresses are not routed", VanePage.route(url("https://example.com"), from: .web) == .notInternal),
            ("the address bar resolves vane://settings to the page",
             VanePage(Search.url(for: "vane://settings/privacy")) == .settings(.privacy)
                && VanePage(Search.url(for: "  vane://extensions ")) == .settings(.extensions)),
            ("typing a section's name searches rather than opening a page",
             VanePage(Search.url(for: "passwords")) == nil),
            ("internal pages restore after relaunch, old vane://extensions tabs too", TabAddress.restorable(settings)
                && TabAddress.restorable(url("vane://settings/search")) && TabAddress.restorable(extensions)
                && TabAddress.restorable(url("vane://settings/extensions"))),
            ("…but not malformed ones", !TabAddress.restorable(url("vane://settings/passwords?x=1"))),
            ("search settings are app-wide; the rest follow the profile menu",
             !VaneSettingsSection.search.perProfile && VaneSettingsSection.passwords.perProfile
                && VaneSettingsSection.siteData.perProfile && VaneSettingsSection.extensions.perProfile),
            ("the command bar lists every section",
             Set(VanePage.catalog.map(\.page.url)) == Set(VaneSettingsSection.navigable.map { VanePage.settings($0).url })),
            ("…under vane://, all of them", VanePage.catalog(for: "vane://").count == VanePage.catalog.count
                && VanePage.catalog(for: "Vane://ext").contains { $0.page == .extensions }),
            ("…but by name, extensions is left to the Manage Extensions action",
             !VanePage.catalog(for: "extensions").contains { $0.page == .extensions }
                && VanePage.catalog(for: "passwords").contains { $0.page == .settings(.passwords) }),
        ]
    }
}

extension QuitAsk {
    package nonisolated static func check() -> [(String, Bool)] {
        [("⌘Q is a quit chord", isQuitChord(type: .keyDown, characters: "q", flags: .command)),
         ("a click never reads the keystroke it does not have",
          !isQuitChord(type: .leftMouseUp, characters: { preconditionFailure("read") }(), flags: []))]
    }
}

extension MediaTray {
    /// Offline checks for the report gate and the rate limit's memory.
    package static func check() -> [(String, Bool)] {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var spent = Bucket(at: t0)
        _ = spent.take(t0)
        var drained = Bucket(at: t0)
        for _ in 0..<Int(Bucket.burst) { _ = drained.take(t0) }
        let buckets = ["fresh": Bucket(at: t0), "spent": spent, "drained": drained]
        let soon = Bucket.pruned(buckets, at: t0)
        let later = Bucket.pruned(buckets, at: t0 + Bucket.burst / Bucket.refill)
        return [
            ("a goodbye from a document with no row is dropped before the rate limit",
             !admitsNewSource(["source": "a", "playing": false, "gone": true])),
            ("a goodbye from a playing document is still not a new source",
             !admitsNewSource(["source": "a", "playing": true, "gone": true])),
            ("an empty report from a new document is dropped",
             !admitsNewSource(["source": "a", "playing": false, "hasMedia": false, "title": "", "artist": ""])),
            ("a new document with a player is admitted",
             admitsNewSource(["source": "a", "playing": false, "hasMedia": true])),
            ("a new document with a title is admitted",
             admitsNewSource(["source": "a", "playing": false, "title": "Song"])),
            ("a full bucket is forgotten: it limits nothing a new one would not",
             soon["fresh"] == nil),
            ("a bucket still refilling is kept, so going quiet never resets a limit",
             soon["spent"] != nil && soon["drained"] != nil),
            ("a bucket is forgotten once it has refilled",
             later.isEmpty),
            ("a drained bucket still refuses after pruning",
             { var b = soon["drained"]!; return !b.take(t0) }()),
        ]
    }
}
