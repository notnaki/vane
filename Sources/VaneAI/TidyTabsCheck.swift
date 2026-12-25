import Foundation
import vane

// The offline self-check for `TidyTabs`, which stays in vane. Run by `vane selfcheck`.
extension TidyTabs {
    // MARK: - check

    /// Offline only. Not one assertion here needs Apple Intelligence, a window server, or a
    /// `Tab` — every rule that matters is a pure function over ids, and that is by design
    /// rather than by luck. The model half is exercised by using the browser.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        func id(_ n: Int) -> Tab.ID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", n))!
        }

        // --- Registrable domain ---
        assert("a plain host is its own registrable domain",
               registrableDomain("github.com") == "github.com")
        assert("a subdomain folds onto its apex",
               registrableDomain("news.ycombinator.com") == "ycombinator.com")
        assert("www is not a subdomain", registrableDomain("www.apple.com") == "apple.com")
        assert("a two-part suffix keeps three labels",
               registrableDomain("www.bbc.co.uk") == "bbc.co.uk")
        assert("host case is folded", registrableDomain("GitHub.COM") == "github.com")
        assert("an IP address is whole", registrableDomain("192.168.0.5") == "192.168.0.5"
               && name(forDomain: "192.168.0.5") == "192.168.0.5")
        assert("about:blank has no domain", registrableDomain("") == "")

        // --- Fallback: same domain ---
        let sameDomain = [
            Candidate(id: id(1), title: "swiftlang/swift", host: "github.com"),
            Candidate(id: id(2), title: "Pull requests", host: "www.github.com"),
            Candidate(id: id(3), title: "Issues · vane", host: "gist.github.com"),
        ]
        let dg = plan(candidates: sameDomain)
        assert("tabs on one domain become one group",
               dg.count == 1 && Set(dg[0].tabIDs) == Set([id(1), id(2), id(3)]))
        assert("a domain group is named after the apex label", dg.first?.name == "Github")

        // --- Fallback: shared title tokens across different domains ---
        let tokenish = [
            Candidate(id: id(1), title: "Swift Concurrency, explained", host: "a.example"),
            Candidate(id: id(2), title: "Understanding concurrency in Swift", host: "b.example"),
            Candidate(id: id(3), title: "Wirecutter: the best kettle", host: "c.example"),
            Candidate(id: id(4), title: "Kettle reviews 2026", host: "d.example"),
        ]
        let tg = plan(candidates: tokenish)
        assert("titles sharing a word group across domains",
               tg.contains { Set($0.tabIDs) == Set([id(1), id(2)]) })
        assert("a second shared word makes a second group",
               tg.contains { Set($0.tabIDs) == Set([id(3), id(4)]) })
        assert("token group names are short and readable",
               tg.allSatisfy { !$0.name.isEmpty && $0.name.count <= nameLimit })
        assert("nothing is grouped twice",
               Set(tg.flatMap(\.tabIDs)).count == tg.flatMap(\.tabIDs).count)

        // --- Fallback: singletons ---
        let strays = [
            Candidate(id: id(1), title: "swiftlang/swift", host: "github.com"),
            Candidate(id: id(2), title: "Pull requests", host: "github.com"),
            Candidate(id: id(3), title: "Weather", host: "weather.example"),
            Candidate(id: id(4), title: "Payroll", host: "hr.example"),
        ]
        let sg = plan(candidates: strays)
        assert("two tabs that fit nowhere become Other",
               sg.contains { $0.name == "Other" && Set($0.tabIDs) == Set([id(3), id(4)]) })
        let oneStray = [
            Candidate(id: id(1), title: "swiftlang/swift", host: "github.com"),
            Candidate(id: id(2), title: "Pull requests", host: "github.com"),
            Candidate(id: id(3), title: "Weather", host: "weather.example"),
        ]
        let og = plan(candidates: oneStray)
        assert("a single leftover is not given a group of its own",
               og.count == 1 && !og.flatMap(\.tabIDs).contains(id(3)))
        assert("no fallback group ever holds one tab",
               (dg + tg + sg + og).allSatisfy { $0.tabIDs.count >= 2 })
        // Forty tabs across nineteen domains: far more natural groups than the cap allows.
        let crowd = (1...40).map {
            Candidate(id: id($0), title: "Doc \($0)", host: "site\($0 / 2).example")
        }
        let cg = plan(candidates: crowd)
        assert("the fallback never exceeds the group cap", cg.count <= maxGroups)
        assert("over the cap, tabs are left loose rather than crammed in",
               cg.flatMap(\.tabIDs).count < crowd.count)
        assert("the fallback is a function of its input, not of hash order",
               plan(candidates: tokenish) == tg)
        assert("an empty window plans nothing", plan(candidates: []).isEmpty)

        // --- Names, made unique against the folders the Space already has ---
        let two = [Group(name: "Github", tabIDs: [id(1), id(2)]),
                   Group(name: "Kettles", tabIDs: [id(3), id(4)])]
        assert("a name nothing else uses is left exactly as it is",
               deduped(two, existing: ["Travel"]).map(\.name) == ["Github", "Kettles"])
        assert("a name a folder already has is numbered",
               deduped(two, existing: ["Github"]).map(\.name) == ["Github 2", "Kettles"])
        assert("…and numbered past the numbers already taken",
               deduped(two, existing: ["Github", "Github 2"]).map(\.name)
                   == ["Github 3", "Kettles"])
        assert("the match ignores case, because two lists cannot tell it apart either",
               deduped(two, existing: ["GITHUB"]).first?.name == "Github 2")
        assert("one tidy's own groups are made unique against each other",
               deduped([Group(name: "Github", tabIDs: [id(1), id(2)]),
                        Group(name: "Github", tabIDs: [id(3), id(4)])], existing: [])
                   .map(\.name) == ["Github", "Github 2"])
        assert("a numbered name still fits a strip header",
               deduped([Group(name: String(repeating: "n", count: nameLimit),
                              tabIDs: [id(1), id(2)])],
                       existing: [String(repeating: "n", count: nameLimit)])
                   .allSatisfy { $0.name.count <= nameLimit })
        assert("renaming never loses or reorders a group's tabs",
               deduped(two, existing: ["Github", "Kettles"]).map(\.tabIDs) == two.map(\.tabIDs))
        assert("nothing to name is nothing to do", deduped([], existing: ["Github"]).isEmpty)

        // --- The one rule: what the sidebar shows, and what it lets you press ---
        let stored = (UserDefaults.vane.object(forKey: "tidyTabs"),
                      UserDefaults.vane.object(forKey: "tidyTabsThreshold"))
        defer {
            UserDefaults.vane.set(stored.0, forKey: "tidyTabs")
            UserDefaults.vane.set(stored.1, forKey: "tidyTabsThreshold")
        }
        UserDefaults.vane.removeObject(forKey: "tidyTabs")
        UserDefaults.vane.removeObject(forKey: "tidyTabsThreshold")
        assert("the threshold defaults to the number the sidebar draws on",
               threshold == Look.tidyThreshold && threshold == 6)
        assert("tidying is on by default", enabled)
        threshold = 9
        let roundTrip = threshold
        threshold = 1
        let clampedLow = threshold
        threshold = 9_000
        let clampedHigh = threshold
        enabled = false
        let offRoundTrip = enabled
        let offeredWhenOff = shouldOffer(today: 50, threshold: 6, enabled: enabled)
        enabled = true
        assert("the threshold round-trips through UserDefaults", roundTrip == 9)
        assert("a junk threshold is clamped, not honoured",
               clampedLow == 2 && clampedHigh == 50)
        assert("the switch round-trips and off means never offer",
               offRoundTrip == false && offeredWhenOff == false)
        assert("an empty Space offers no housekeeping",
               !offersHousekeeping(today: 0, threshold: 6))
        assert("nor does one holding a handful of tabs you can already see",
               (1..<6).allSatisfy { !offersHousekeeping(today: $0, threshold: 6) })
        assert("hover reveals Clear even for a single Today tab",
               (1..<Look.tidyThreshold).allSatisfy { offersClear(today: $0, hovering: true) })
        assert("hover never offers Clear for an empty Today",
               !offersClear(today: 0, hovering: true) && !offersClear(today: 0))
        assert("Clear stays quiet below the threshold until hover",
               (1..<Look.tidyThreshold).allSatisfy { !offersClear(today: $0) })
        assert("Clear stays visible for a pile with or without hover",
               [false, true].allSatisfy { hover in
                   (Look.tidyThreshold...50).allSatisfy { offersClear(today: $0, hovering: hover) }
               })
        assert("the sixth Today tab is what brings Tidy and Clear out",
               offersHousekeeping(today: 6, threshold: 6))
        assert("…and they stay out as the pile grows",
               (6...50).allSatisfy { offersHousekeeping(today: $0, threshold: 6) })
        // Two controls, two numbers, and only one of them is a setting. Tidy is the AI
        // feature and moves with `TidyTabs.threshold`; Clear has no setting to move with, so
        // it appears on the fixed `Look.tidyThreshold` — a number in defaults meant for Tidy
        // used to hide Clear too.
        threshold = 12
        let clearFollowsLook = (0...50).allSatisfy {
            offersHousekeeping(today: $0, threshold: Look.tidyThreshold)
                == ($0 >= Look.tidyThreshold)
        }
        let tidyFollowsSetting = shouldOffer(today: 6, threshold: threshold, enabled: true) == false
            && shouldOffer(today: 12, threshold: threshold, enabled: true)
        threshold = 6
        assert("Clear's count is the fixed one, whatever the Tidy setting says",
               clearFollowsLook)
        assert("Tidy's count is the setting, and moves when the user moves it",
               tidyFollowsSetting)
        // The bug this replaces: Tidy used to be *drawn* at six and only *enabled* past
        // eight, so three counts of Today tabs showed a control that refused to work.
        assert("Tidy is shown and pressable on the same count, at every count",
               (0...50).allSatisfy {
                   shouldOffer(today: $0, threshold: 6, enabled: true)
                       == offersHousekeeping(today: $0, threshold: 6)
               })
        assert("the threshold left where it was found", threshold == Look.tidyThreshold)
        assert("switching tidying off takes Tidy away rather than greying it out",
               (0...50).allSatisfy { !shouldOffer(today: $0, threshold: 6, enabled: false) })
        assert("Clear does not care whether tidying is switched on",
               offersHousekeeping(today: 6, threshold: 6))
        assert("nothing is discounted: six Today tabs is six, whichever one is on screen",
               shouldOffer(today: 6, threshold: 6, enabled: true))
        assert("a lowered threshold shows Tidy and lets it be pressed on the same count",
               shouldOffer(today: 3, threshold: 2, enabled: true)
                   && offersHousekeeping(today: 3, threshold: 2))

        // --- What the Tidy control is, at a given moment ---
        assert("under the threshold there is no Tidy to press",
               control(today: 5, threshold: 6, enabled: true, running: false) == .hidden)
        assert("at the threshold it is there and pressable",
               control(today: 6, threshold: 6, enabled: true, running: false) == .tidy)
        assert("with tidying switched off it is not drawn at all",
               control(today: 20, threshold: 6, enabled: false, running: false) == .hidden)
        assert("while a tidy runs the control is a spinner",
               control(today: 20, threshold: 6, enabled: true, running: true) == .tidying)
        assert("and it stays a spinner even as the tidy empties the section under it",
               control(today: 0, threshold: 6, enabled: true, running: true) == .tidying)

        let strip = (1...9).map(id)
        let pinnedIDs: Set<Tab.ID> = [id(1), id(2)]
        let active = id(3)

        // --- Ordering: pinned first, active preserved, contiguous groups ---
        let groups = [Group(name: "Work", tabIDs: [id(7), id(4)]),
                      Group(name: "Reading", tabIDs: [id(9), id(5), id(3)])]
        let tidied = order(strip, pinned: pinnedIDs, groups: groups)
        assert("reordering loses and invents nothing",
               Set(tidied) == Set(strip) && tidied.count == strip.count)
        assert("pinned tabs stay first and in their original order",
               Array(tidied.prefix(2)) == [id(1), id(2)])
        assert("no pinned tab ends up behind an unpinned one",
               tidied.firstIndex(where: { !pinnedIDs.contains($0) })! == 2)
        assert("the active tab is still in the strip exactly once",
               tidied.filter { $0 == active }.count == 1)
        assert("each group lands as one contiguous run",
               groups.allSatisfy { g in
                   let idx = g.tabIDs.compactMap { tidied.firstIndex(of: $0) }.sorted()
                   return idx.count == g.tabIDs.count && idx.last! - idx.first! == idx.count - 1
               })
        assert("groups are laid out in the order they were given",
               tidied.firstIndex(of: id(4))! < tidied.firstIndex(of: id(3))!)
        assert("within a group tabs keep their current relative order",
               tidied.firstIndex(of: id(4))! < tidied.firstIndex(of: id(7))!)
        assert("tabs no group claimed sit under the folders, in their original order",
               Array(tidied.suffix(2)) == [id(6), id(8)])
        assert("…and with nothing filed by hand the tidy's own groups start Today, as "
               + "Arc's Tidy does",
               tidied.firstIndex(of: id(4))! == 2)
        assert("applying the same plan twice changes nothing",
               order(tidied, pinned: pinnedIDs, groups: groups) == tidied)
        assert("a plan naming tabs that are gone still orders the rest",
               order(strip, pinned: pinnedIDs,
                     groups: [Group(name: "Ghosts", tabIDs: [id(99), id(4), id(5)])])
                   .count == strip.count)
        assert("a plan that forgets a tab keeps it rather than dropping it",
               Set(order(strip, pinned: [], groups: [Group(name: "Some", tabIDs: [id(4)])]))
                   == Set(strip))
        assert("with no groups at all the strip is untouched",
               order(strip, pinned: pinnedIDs, groups: []) == strip)
        assert("a tab that was already filed keeps its place, above everything the tidy made",
               order(strip, pinned: pinnedIDs, groups: groups, filed: [id(8).uuidString])
                   == [id(1), id(2), id(8), id(4), id(7), id(3), id(5), id(9), id(6)])
        assert("a second tidy moves nothing: the first one's tabs are filed now, so they "
               + "anchor where they are",
               order(tidied, pinned: pinnedIDs, groups: [],
                     filed: Set(groups.flatMap(\.tabIDs).map(\.uuidString))) == tidied)

        // --- Folders: which groups get one, what goes in it, and in what order ---
        //
        // Driven through `Pins` itself, which is a plain Codable value — so this is the real
        // folder model, laid out the way `apply` lays it out, with no window and no `Tab`.
        let todayIDs = Set(strip.filter { !pinnedIDs.contains($0) })
        let made = folders(for: groups, placement: tidied, live: todayIDs)
        assert("every group of two or more becomes a folder", made.count == groups.count)
        assert("a folder is named after its group",
               made.map(\.name) == ["Work", "Reading"])
        assert("a group's tabs go in in the order the tidy laid them out, not the order "
               + "the model listed them",
               made.first?.tabIDs == [id(4), id(7)])
        assert("no tab is put in two folders",
               Set(made.flatMap(\.tabIDs)).count == made.flatMap(\.tabIDs).count)
        assert("a pinned tab is never swept into a folder",
               made.flatMap(\.tabIDs).allSatisfy { !pinnedIDs.contains($0) })
        assert("a group of one is a label on a tab, not a folder",
               folders(for: [Group(name: "Lonely", tabIDs: [id(4)])],
                       placement: tidied, live: todayIDs).isEmpty)
        assert("…and its tab is left loose for a later group to claim",
               folders(for: [Group(name: "Lonely", tabIDs: [id(4)]),
                             Group(name: "Real", tabIDs: [id(4), id(5)])],
                       placement: tidied, live: todayIDs)
                   .first?.tabIDs == [id(4), id(5)])
        assert("a plan naming a tab that has been closed makes no folder for it alone",
               folders(for: [Group(name: "Ghosts", tabIDs: [id(98), id(99)])],
                       placement: tidied, live: todayIDs).isEmpty)
        assert("all singletons means no folders at all — nothing to tidy",
               folders(for: [Group(name: "A", tabIDs: [id(4)]), Group(name: "B", tabIDs: [id(5)])],
                       placement: tidied, live: todayIDs).isEmpty)
        // --- Which section a folder can live in ---
        //
        // Two shapes, one value: the folder row, its menu and its drop target are written
        // once and told which of the two they are on. A tidy's folders are Today's, which is
        // the whole of this change — the tabs in them go on auto-archiving.
        assert("Today has a shape of its own for a tidy to put its folders in",
               TabStore.shape(of: .today) == \TabStore.todayShape)
        assert("Pinned's is the one it always had",
               TabStore.shape(of: .pinned) == \TabStore.pins)
        assert("a favourite is a tile in a grid, with nowhere for a folder row to go",
               TabStore.shape(of: .favourite) == nil)
        assert("the two are different instances, so neither tidy touches the other",
               TabStore.shape(of: .today) != TabStore.shape(of: .pinned))

        // The same plan, laid into the real Pins model.
        var section = Pins()
        var folderIDs: [UUID] = []
        for group in made {
            guard let folder = section.newFolder(named: group.name) else { continue }
            folderIDs.append(folder.id)
            for tab in group.tabIDs {
                section.entries.append(Pins.Entry(row: .tab(tab.uuidString), parent: nil))
                section.move(tab.uuidString, into: folder.id)
            }
        }
        assert("the section holds one folder per group",
               section.entries.compactMap(\.folder).map(\.name) == ["Work", "Reading"])
        assert("each folder holds exactly its own group's tabs, in order",
               folderIDs.map { section.children(of: $0) }
                   == made.map { $0.tabIDs.map(\.uuidString) })
        assert("nothing is left loose at the top of the section",
               section.entries.filter { $0.tab != nil && $0.parent == nil }.isEmpty)
        assert("dissolving the tidy's folders leaves every tab behind",
               { var s = section
                 folderIDs.forEach { s.remove(folder: $0) }
                 return s.tabs.count == made.flatMap(\.tabIDs).count
                     && s.entries.compactMap(\.folder).isEmpty }())

        // --- A folder the user made by hand ---
        //
        // Its tabs are filed, so `candidates` never offers them; no group names them; so the
        // relay keeps the folder they are in, and the undo — which takes back only the
        // folders the tidy made — leaves it exactly as it was.
        //
        // And *where* it is matters as much as that it survives: rows the user had already
        // filed keep their places, so "Mine" is still the first thing in Today afterwards,
        // with the tidy's own folder under it. It used to be swept to the bottom on every
        // tidy, since a filed tab is unclaimed by definition.
        var mine = Pins(entries: (1...4).map { Pins.Entry(row: .tab(id($0).uuidString),
                                                          parent: nil) })
        let hand = mine.newFolder(named: "Mine")!
        mine.move(id(1).uuidString, into: hand.id)
        assert("a tab the user filed in a Today folder is not a tidy candidate",
               mine.filed == [id(1).uuidString])
        let work = [Group(name: "Work", tabIDs: [id(2), id(3)])]
        let untouched = order([id(1), id(2), id(3), id(4)], pinned: [],
                              groups: work, filed: mine.filed)
        assert("with no folder of the user's to sit under, the tidy's own starts Today",
               order([id(1), id(2), id(3), id(4)], pinned: [], groups: work)
                   == [id(2), id(3), id(1), id(4)])
        let fromTidy = mine.newFolder(named: "Work")!
        for tab in [id(2), id(3)] { mine.move(tab.uuidString, into: fromTidy.id) }
        mine.relay(untouched.map(\.uuidString))
        assert("a tidy leaves the folder the user made standing",
               mine.folder(fromTidy.id) != nil && mine.children(of: hand.id) == [id(1).uuidString])
        assert("…and standing where it was, rather than sinking under the tidy's own folder",
               mine.index(of: hand.id)! < mine.index(of: fromTidy.id)!)
        assert("…with the rows of Today in the order the tidy laid them out: what was filed, "
               + "then the new folder, then the tab it could not place",
               mine.tabs == [id(1), id(2), id(3), id(4)].map(\.uuidString))
        assert("…and a second tidy over that leaves every row of it alone",
               order(untouched, pinned: [], groups: [], filed: mine.filed) == untouched)
        mine.remove(folder: fromTidy.id)
        mine.relay([id(1), id(2), id(3), id(4)].map(\.uuidString))
        assert("…and so does its undo, which has only its own folders to take back",
               mine.children(of: hand.id) == [id(1).uuidString]
                   && mine.tabs == [id(1), id(2), id(3), id(4)].map(\.uuidString))

        // --- Undo ---
        assert("undo restores the exact original order",
               restore(saved: strip, current: tidied) == strip)
        assert("undo is order-exact, not just set-exact",
               restore(saved: strip, current: tidied).elementsEqual(strip))
        let closed = tidied.filter { $0 != id(5) }
        assert("a tab closed since the tidy does not break undo",
               restore(saved: strip, current: closed) == strip.filter { $0 != id(5) })
        assert("a tab opened since the tidy survives undo, at the tail",
               restore(saved: strip, current: tidied + [id(20)]) == strip + [id(20)])

        // --- Validating the model's answer ---
        let eight = (1...8).map { Candidate(id: id($0), title: "T\($0)", host: "h\($0).example") }
        assert("one group holding every tab is rejected",
               sanitize([Group(name: "Tabs", tabIDs: eight.map(\.id))], candidates: eight) == nil)
        assert("a single group is rejected however it is named",
               sanitize([Group(name: "Work", tabIDs: [id(1), id(2)])], candidates: eight) == nil)
        assert("an empty answer is rejected", sanitize([], candidates: eight) == nil)
        let twenty = (1...20).map { Candidate(id: id($0), title: "T\($0)", host: "h\($0).example") }
        assert("an answer with more groups than the cap is rejected",
               sanitize((0..<9).map { Group(name: "G\($0)", tabIDs: [id($0 * 2 + 1), id($0 * 2 + 2)]) },
                        candidates: twenty) == nil)
        assert("the same answer inside the cap is accepted",
               sanitize((0..<8).map { Group(name: "G\($0)", tabIDs: [id($0 * 2 + 1), id($0 * 2 + 2)]) },
                        candidates: twenty)?.count == 8)
        let good = [Group(name: "  Work   stuff \n and a whole second line ", tabIDs: [id(1), id(2), id(1)]),
                    Group(name: String(repeating: "Reading ", count: 20), tabIDs: [id(3), id(4), id(99)]),
                    Group(name: "   ", tabIDs: [id(5), id(6)]),
                    Group(name: "Stray", tabIDs: [id(7)]),
                    Group(name: "Also stray", tabIDs: [id(8)])]
        let clean = sanitize(good, candidates: eight)
        assert("a workable answer survives validation", clean != nil)
        assert("a name that runs onto a second line is cut back to the first",
               clean?.first?.name == "Work stuff")
        assert("an enormous name is capped, not accepted",
               clean?.allSatisfy { $0.name.count <= nameLimit } == true)
        assert("a group whose name is only whitespace is dropped",
               clean?.contains { $0.tabIDs.contains(id(5)) } == false)
        assert("a repeated id is only placed once",
               clean?.first?.tabIDs == [id(1), id(2)])
        assert("an id the caller never passed in is dropped",
               clean?.flatMap(\.tabIDs).contains(id(99)) == false)
        assert("singleton groups are folded into Other",
               clean?.last?.name == "Other" && clean?.last?.tabIDs == [id(7), id(8)])

        // The model sees only the first tabs of a long list; the rest are still grouped.
        let long = [Candidate(id: id(1), title: "Actors", host: "swift.example"),
                    Candidate(id: id(2), title: "Sendable", host: "blog.example.org"),
                    Candidate(id: id(3), title: "Flights", host: "fly.example.net"),
                    Candidate(id: id(4), title: "Hotels", host: "stay.example.edu"),
                    Candidate(id: id(5), title: "Pulls", host: "github.com"),
                    Candidate(id: id(6), title: "Issues", host: "github.com")]
        let whole = completed([Group(name: "Swift", tabIDs: [id(1), id(2)]),
                               Group(name: "Travel", tabIDs: [id(3), id(4)])], from: long)
        assert("tabs the model was never shown get the plain grouping",
               whole.map(\.name) == ["Swift", "Travel", "Github"] && whole.last?.tabIDs == [id(5), id(6)])
        assert("a leftover group with a name the model used joins that group",
               completed([Group(name: "GitHub", tabIDs: [id(1), id(2)])], from: long).first?.tabIDs
                   == [id(1), id(2), id(5), id(6)])

        assert("a long name is cut between words",
               tidy("Software Development Tools") == "Software Development"
                   && tidy("Personal Finance Reading List") == "Personal Finance Reading"
                   && tidy(String(repeating: "x", count: 40))?.count == nameLimit
                   && AppleAI.tidyTitle("Introducing Swift Testing Features") == "Introducing Swift Testing")

        // Bulk Unpin / Pin / Favourite: `move` takes a row to the head of Today and to the
        // end of every other section, and the run still has to land in its drawn order.
        func landed(_ run: [Int], in kind: TabKind) -> [Int] {
            var section = [100, 101]
            for row in TabStore.bulkMoveOrder(run, to: kind) {
                if kind == .today { section.insert(row, at: 0) } else { section.append(row) }
            }
            return section
        }
        assert("a bulk unpin lands in Today in the order it was drawn",
               landed([1, 2, 3], in: .today) == [1, 2, 3, 100, 101])
        assert("a bulk pin lands in Pinned in the order it was drawn",
               landed([1, 2, 3], in: .pinned) == [100, 101, 1, 2, 3])
        assert("…and so does a bulk favourite",
               landed([1, 2, 3], in: .favourite) == [100, 101, 1, 2, 3])

        return out
    }
}
