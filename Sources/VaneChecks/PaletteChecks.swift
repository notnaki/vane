import vane
import AppKit
import Combine

extension Palette {
    package static func check() -> [(String, Bool)] {
        // Force-unwrapped inside the assertions on purpose: a nil here is the failure the
        // line above it already checks for, so it can only fire if the checks disagree.
        let words = ["GitHub", "Gitlab", "git", "Hacker News"]
        let none: [String] = []
        let watched = MainActor.assumeIsolated { ChangeWatch.check() }
        // The bar at rest. The order is `TabSwitcher.recent`'s — ⌃⇥'s own — so the list ⌘T
        // opens on and the switcher's row can never disagree about which tab is "the last
        // one". Six tabs, named, with a clock each; the third is the one in front.
        let ids = (0..<6).map { _ in UUID() }
        let named = ["one", "two", "three", "four", "five", "six"]
        let clocks = [5.0, 9, 1, 7, 3, 8]
        let stamped = zip(ids, clocks).map { ($0, Date(timeIntervalSince1970: $1)) }
        let recent = TabSwitcher.recent(stamped, current: ids[2], limit: .max)
            .compactMap { id in ids.firstIndex(of: id) }.map { named[$0] }
        let atRest = empty(tabs: recent, report: "report")
        return [
            ("with nothing typed the bar is this window's tabs, the one in front first",
             atRest.first == "three"),
            ("…then the rest of them by when they were last looked at",
             Array(atRest.dropLast()) == ["three", "two", "six", "four", "one"]),
            ("…capped, so the bar opens as a glance rather than as the whole strip",
             atRest.count == Look.barEmptyTabs + 1 && !atRest.contains("five")),
            ("…and one row to report a problem, always last", atRest.last == "report"),
            ("⌘T at rest selects the previous tab, not the one in front",
             restingIndex(rowIDs: ["cur", "prev", "r"], currentID: "cur", previousIsTab: true) == 1),
            ("…but not the report row when the front tab is the only one",
             restingIndex(rowIDs: ["cur", "r"], currentID: "cur", previousIsTab: false) == 0),
            ("…and nothing moves when no tab is in front",
             restingIndex(rowIDs: ["prev", "r"], currentID: nil, previousIsTab: true) == 0),
            ("a refresh keeps the selected row wherever it moved",
             selectedIndex(selectedID: "url:b", rowIDs: ["typed", "url:new", "url:b"], reset: false) == 2),
            ("…and a vanished row goes back to the top, never to whatever took its index",
             selectedIndex(selectedID: "url:gone", rowIDs: ["typed", "url:a", "url:b"], reset: false) == 0),
            ("…but a forgotten row hands its slot to the next one, like Chrome",
             selectedIndex(selectedID: "url:gone", rowIDs: ["typed", "url:a", "url:b"], reset: false,
                           forgottenAt: 1) == 1
             && selectedIndex(selectedID: "url:gone", rowIDs: ["typed", "url:a"], reset: false,
                              forgottenAt: 2) == 1),
            ("a shorter list is not padded", empty(tabs: ["t1"], report: "r") == ["t1", "r"]),
            ("…and a window with no tabs is that one row alone",
             empty(tabs: none, report: "r") == ["r"]),
            ("the cap is a cap, whatever it is set to",
             empty(tabs: ["t1", "t2", "t3"], report: "r", cap: 2) == ["t1", "t2", "r"]),
            // Where Return loads (§4 of the Arc spec): ⌘T makes a tab, ⌘L replaces the page.
            ("⌘T's bar always opens in a new tab",
             opensInNewTab(mode: .newTab, commandHeld: false, hasActiveTab: true)),
            ("⌘L's bar replaces the page it was opened on",
             !opensInNewTab(mode: .address, commandHeld: false, hasActiveTab: true)),
            ("⌘Return opens in a new tab whichever way the bar was opened",
             opensInNewTab(mode: .address, commandHeld: true, hasActiveTab: true)
                && opensInNewTab(mode: .all, commandHeld: true, hasActiveTab: true)),
            ("with nothing open there is nothing to replace, so a tab is made",
             opensInNewTab(mode: .address, commandHeld: false, hasActiveTab: false)),
            ("⌘⇧P's bar replaces the page too — it is the same bar",
             !opensInNewTab(mode: .all, commandHeld: false, hasActiveTab: true)),
            ("a title that begins with the query is a strong tab",
             strong("git", title: "GitHub", url: "https://github.com")),
            ("a host that begins with the query is a strong tab",
             strong("you", title: "Never Gonna Give You Up", url: "https://www.youtube.com/watch")),
            ("letters found somewhere in the title are not",
             !strong("gpt", title: "Giant Purple Turtles", url: "https://example.com")),
            ("a word of the title counts once the query has three letters",
             strong("tur", title: "Giant Purple Turtles", url: "https://example.com")
                && !strong("tu", title: "Giant Purple Turtles", url: "https://example.com")),
            ("nothing typed makes nothing strong", !strong("", title: "GitHub", url: "https://github.com")),
            ("no strong tab means the search leads and the tabs follow the completions",
             arrange(tabs: ["t1", "t2"], typed: "q", suggestions: ["s1"], ai: nil, commands: none,
                     leadingTabs: 0) == ["q", "s1", "t1", "t2"]),
            ("a matching tab comes before what was typed",
             arrange(tabs: ["t1"], typed: "q", suggestions: ["s1"], ai: nil, commands: none) == ["t1", "q", "s1"]),
            ("at most three tabs lead; the rest follow the completions",
             arrange(tabs: ["t1", "t2", "t3", "t4"], typed: "q", suggestions: ["s1"], ai: nil, commands: none)
                == ["t1", "t2", "t3", "q", "s1", "t4"]),
            ("the assistant sits two rows under what was typed",
             arrange(tabs: ["t1"], typed: "q", suggestions: ["s1", "s2"], ai: "ai", commands: none)
                == ["t1", "q", "s1", "ai", "s2"]),
            ("…or right after it when there is nothing to complete to",
             arrange(tabs: none, typed: "q", suggestions: none, ai: "ai", commands: none) == ["q", "ai"]),
            ("commands are the tail",
             arrange(tabs: ["t1"], typed: "q", suggestions: none, ai: nil, commands: ["c"]) == ["t1", "q", "c"]),
            ("an archived tab or a Space follows the open tabs",
             arrange(tabs: ["t1"], typed: "q", suggestions: none, ai: nil, rest: ["archived"],
                     commands: none) == ["t1", "q", "archived"]),
            ("…and still comes before the commands",
             arrange(tabs: none, typed: "q", suggestions: none, ai: nil, rest: ["space"],
                     commands: ["c"]) == ["q", "space", "c"]),
            ("…and after every matching tab, not just the leading three",
             arrange(tabs: ["t1", "t2", "t3", "t4"], typed: "q", suggestions: none, ai: nil,
                     rest: ["archived"], commands: ["c"])
                == ["t1", "t2", "t3", "q", "t4", "archived", "c"]),
            ("…and under the completions and the assistant, which answer what was typed",
             arrange(tabs: none, typed: "q", suggestions: ["s1"], ai: "ai", rest: ["space"],
                     commands: none) == ["q", "s1", "ai", "space"]),

            // Actions are always in reach (Arc) from the first character, not held back
            // until three — and never under an empty field, where the bar is its tabs.
            ("nothing typed offers no actions: ⌘⇧P's bar at rest is tabs, not verbs",
             actions(query: "", mode: .all) == .none),
            ("one character searches the whole catalogue",
             actions(query: "r", mode: .all) == .matching),
            ("…in ⌘L's bar too", actions(query: "r", mode: .address) == .matching),
            ("…and in ⌘T's", actions(query: "r", mode: .newTab) == .matching),
            ("…and ⌘L's bar stays out of the way while it is still showing an address",
             actions(query: "", mode: .address) == .none),
            ("whitespace is not a query", actions(query: "   ", mode: .all) == .none),
            ("the tab search is tabs and nothing else",
             actions(query: "reload", mode: .tabs) == .none),
            // ⇥ is Arc's actions filter, and asks for the catalogue rather than the top of
            // it — whatever opened the bar, and whatever is in the field. (The field is
            // emptied on the way in: see the `.tab` case. ⌘L's bar is never empty, and its
            // prefilled url ranked against the catalogue matches no action at all.)
            ("⇥ hands the bar to the catalogue whichever key opened it",
             actions(query: "", mode: .address, filtered: true) == .matching
                && actions(query: "", mode: .all, filtered: true) == .matching
                && actions(query: "", mode: .newTab, filtered: true) == .matching),
            ("…and keeps filtering to them once something is typed at the scope",
             actions(query: "re", mode: .address, filtered: true) == .matching),
            ("…even in the tab search", actions(query: "", mode: .tabs, filtered: true) == .matching),

            ("⌘T over a closed bar opens it", toggled(current: nil, pressed: .newTab) == .newTab),
            ("⌘T over an open bar closes it",
             toggled(current: .newTab, pressed: .newTab) == nil),
            ("⌘L over a bar ⌘T opened closes it too — it is the same bar",
             toggled(current: .newTab, pressed: .address) == nil),
        ] + watched + [
            ("query characters match in order", score("gh", "GitHub") != nil),
            ("the same characters out of order do not match", score("hg", "GitHub") == nil),
            ("matched characters may be scattered", score("gtb", "GitHub") != nil),
            ("a query longer than the target never matches", score("github!", "GitHub") == nil),
            ("no match returns nothing, not a zero score", score("zzz", "GitHub") == nil),
            ("a partly-matching query still returns nothing", score("gitx", "GitHub") == nil),

            ("matching is case-insensitive", score("GH", "github") == score("gh", "GitHub")),
            ("case does not change the ranking",
             score("git", "Git") == score("GIT", "git")),

            ("a prefix match beats the same match mid-word",
             score("doc", "docs.rs")! > score("doc", "mydocs.rs")!),
            ("a word-start match beats the same match mid-word",
             score("doc", "my-docs")! > score("doc", "mydocs")!),
            ("contiguous characters beat scattered ones",
             score("abc", "abcxx")! > score("abc", "axbxc")!),
            ("on a tie the shorter target wins",
             score("ab", "ab")! > score("ab", "abab")!),

            ("an empty query matches everything", score("", "anything") == 0),
            ("an empty query scores every target the same",
             score("", "a") == score("", "a much longer target")),
            ("an empty query keeps the input order",
             rank("", words, key: { $0 }) == words),

            ("rank drops the targets that do not match",
             rank("git", words, key: { $0 }) == ["git", "GitHub", "Gitlab"]),
            ("rank on no match returns an empty list",
             rank("zzz", words, key: { $0 }).isEmpty),
            ("rank puts the best match first",
             rank("hn", words, key: { $0 }).first == "Hacker News"),
        ]
    }
}

extension ChangeWatch {
    /// A stand-in for a Tab, which needs WebKit: the same shape as far as the watch can see.
    private final class Probe: ObservableObject { @Published var value = 0 }

    package static func check() -> [(String, Bool)] {
        let watch = ChangeWatch()
        let a = Probe(), b = Probe()
        watch.watch([a])
        a.value = 1
        let bumped = watch.revision == 1
        b.value = 1
        let unwatchedIgnored = watch.revision == 1
        watch.watch([b])
        a.value = 2
        let dropped = watch.revision == 1
        b.value = 2
        let rewatched = watch.revision == 2
        return [
            ("a change on a watched tab bumps the revision", bumped),
            ("a tab that is not watched does not", unwatchedIgnored),
            ("watching a new set drops the old one", dropped),
            ("…and follows the new one", rewatched),
        ]
    }
}
