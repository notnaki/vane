import vane
import VaneCore
import AppKit
import Foundation

extension Spaces {
    // MARK: - Offline check

    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }
        func u(_ s: String) -> URL { URL(string: "https://example.com/\(s)")! }

        // Every tab lives in a Space: the Space a spaceless profile is folded into.
        let pid = UUID()
        let first = firstSpace(profileID: pid, name: "Personal", colorHex: "#6E7DD2",
                               pinned: [u("p1"), u("p2")], today: [u("t1"), u("t2")])
        assert("a migrated profile's first space is named after the profile",
               first.name == "Personal" && first.profileID == pid)
        assert("it wears the profile's colour and Arc's default icon",
               first.colorHex == "#6E7DD2" && first.icon == "cloud")
        assert("the profile-level pinned rows become the space's Pinned section",
               first.pinnedTabURLs?.map(\.lastPathComponent) == ["p1", "p2"])
        assert("the spaceless session tabs become the space's Today tabs",
               first.tabURLs.map(\.lastPathComponent) == ["t1", "t2"])
        assert("favourites are not migrated in — they are the profile's, in every space",
               first.pinnedURLs.isEmpty)
        assert("a url that was both pinned and open stays pinned, and is not also a tab",
               firstSpace(profileID: pid, name: "P", colorHex: nil,
                          pinned: [u("a")], today: [u("a"), u("b")]).tabURLs
                   .map(\.lastPathComponent) == ["b"])
        assert("the same page twice in the session comes back once",
               firstSpace(profileID: pid, name: "P", colorHex: nil,
                          pinned: [], today: [u("a"), u("a")]).tabURLs.count == 1)
        assert("a blank or non-web tab is not a page to migrate",
               firstSpace(profileID: pid, name: "P", colorHex: nil, pinned: [],
                          today: [URL(string: "about:blank")!, u("a")]).tabURLs.count == 1)
        assert("a profile with nothing to migrate still gets its space",
               firstSpace(profileID: pid, name: "Work", colorHex: nil, pinned: [], today: [])
                   .name == "Work")
        assert("a profile whose name is blank falls back to Arc's \u{201C}Personal\u{201D}",
               firstSpace(profileID: pid, name: "  ", colorHex: nil, pinned: [], today: []).name
                   == "Personal")

        // …and which Space an ordinary window resolves to.
        let a = Space(name: "A", profileID: pid), b = Space(name: "B", profileID: pid)
        assert("a window asked for a space opens in it",
               pick(asked: b, last: a.id, from: [a, b])?.id == b.id)
        assert("a window asked for none opens in the profile's last-used space",
               pick(asked: nil, last: b.id, from: [a, b])?.id == b.id)
        assert("with no last-used space it opens in the first",
               pick(asked: nil, last: nil, from: [a, b])?.id == a.id)
        assert("a last-used space that has since been deleted falls back to the first",
               pick(asked: nil, last: UUID(), from: [a, b])?.id == a.id)
        assert("only a profile with no spaces at all resolves to nothing",
               pick(asked: nil, last: nil, from: []) == nil)
        assert("a space that is not this profile's is not opened just because it was asked for",
               pick(asked: Space(name: "Gone", profileID: pid), last: b.id, from: [a, b])?.id == b.id)

        // The one strip that runs across every profile: what the swipe, ⌥⌘←/→, ⌃1…9 and the
        // footer dots all walk. Profiles in their own order, each profile's Spaces in theirs.
        let one = UUID(), two = UUID(), three = UUID()
        let owned: [UUID: [Space]] = [
            one: [Space(name: "Personal", profileID: one), Space(name: "Reading", profileID: one)],
            two: [Space(name: "School", profileID: two)],
            three: [Space(name: "Dev", profileID: three)],
        ]
        let whole = Spaces.strip(profiles: [one, two, three]) { owned[$0] ?? [] }
        assert("the strip is every profile's spaces end to end, in profile order",
               whole.map(\.name) == ["Personal", "Reading", "School", "Dev"])
        assert("a profile with no spaces at all simply takes up no room on it",
               Spaces.strip(profiles: [one, UUID(), two]) { owned[$0] ?? [] }.map(\.name)
                   == ["Personal", "Reading", "School"])
        assert("and no profiles at all is an empty strip, not a crash",
               Spaces.strip(profiles: [UUID]()) { owned[$0] ?? [] }.isEmpty)
        assert("a saved order interleaves profiles, and a Space it does not name stays beside its own",
               Spaces.strip(profiles: [one, two, three], spacesOf: { owned[$0] ?? [] },
                            order: [whole[2].id, whole[0].id, whole[3].id]).map(\.name)
                   == ["School", "Personal", "Reading", "Dev"])
        let order = whole.map(\.id)
        assert("the next space along is a step forwards, whichever profile owns it",
               Spaces.direction(from: order[1], to: order[2], in: order) == 1)
        assert("\u{2026}and the one before it a step back, across the same profile boundary",
               Spaces.direction(from: order[2], to: order[1], in: order) == -1)
        assert("two spaces of the same profile are ordered by the strip like any other pair",
               Spaces.direction(from: order[0], to: order[1], in: order) == 1
                   && Spaces.direction(from: order[1], to: order[0], in: order) == -1)
        assert("the last profile's last space back round to the first is a step back",
               Spaces.direction(from: order[3], to: order[0], in: order) == -1)
        assert("a space deleted from under the window slides forwards rather than refusing",
               Spaces.direction(from: UUID(), to: order[0], in: order) == 1
                   && Spaces.direction(from: nil, to: order[0], in: order) == 1)

        // …and which *tab* it lands on once it is showing. The strip as `switchTo` rebuilds
        // it: the profile's favourites, then the Space's pinned rows, then its Today tabs.
        let strip: [(url: String?, kind: TabKind)] = [
            ("https://fav.example", .favourite),
            ("https://pin.example", .pinned),
            ("https://t1.example", .today),
            ("https://t2.example", .today),
        ]
        assert("switching back lands on the tab the space was left on",
               landing(on: strip, last: "https://t2.example") == 3)
        assert("…even when that tab is a pinned row",
               landing(on: strip, last: "https://pin.example") == 1)
        assert("a space nobody has left yet lands on its first Today tab",
               landing(on: strip, last: nil) == 2)
        assert("a remembered page that is no longer open falls back the same way",
               landing(on: strip, last: "https://gone.example") == 2)
        assert("a space with only pinned rows lands on the first of them",
               landing(on: Array(strip.prefix(2)), last: nil) == 1)
        assert("a space with nothing but favourites lands on nothing: the pill goes empty",
               landing(on: Array(strip.prefix(1)), last: nil) == nil)
        assert("an empty space lands on nothing", landing(on: [], last: "https://t1.example") == nil)
        assert("a blank tab has no url and is never landed on by name",
               landing(on: [(nil, .today), ("https://t1.example", .today)], last: nil) == 0)

        // The row itself, against a throwaway suite: the user's own defaults are never read.
        let suite = "vane.check.spaces.\(ProcessInfo.processInfo.processIdentifier)"
        if let scratch = UserDefaults(suiteName: suite) {
            defer { UserDefaults.dropScratchSuite(suite) }
            assert("a space nobody has left yet remembers nothing",
                   lastTab(in: a.id, defaults: scratch) == nil)
            rememberTab("https://t2.example", in: a.id, defaults: scratch)
            rememberTab("https://other.example", in: b.id, defaults: scratch)
            assert("leaving a space writes down the tab it was left on",
                   lastTab(in: a.id, defaults: scratch) == "https://t2.example")
            assert("each space remembers its own",
                   lastTab(in: b.id, defaults: scratch) == "https://other.example")
            rememberTab(nil, in: a.id, defaults: scratch)
            assert("leaving a space on a blank tab forgets rather than writing a row that never matches",
                   lastTab(in: a.id, defaults: scratch) == nil
                       && lastTab(in: b.id, defaults: scratch) == "https://other.example")
        } else {
            assert("scratch defaults suite is available", false)
        }

        // Pinned rows stranded at profile level, merged into a Space that already exists.
        assert("stranded rows go after the space's own, in their own order",
               mergedPins([u("a")], [u("b"), u("c")]).map(\.lastPathComponent) == ["a", "b", "c"])
        assert("a stranded row the space already pins is not pinned twice",
               mergedPins([u("a"), u("b")], [u("b")]).map(\.lastPathComponent) == ["a", "b"])
        assert("the same stranded row listed twice lands once",
               mergedPins([], [u("a"), u("a")]).count == 1)
        assert("a blank or non-web stranded row is not a page to pin",
               mergedPins([], [URL(string: "about:blank")!, u("a")]).map(\.lastPathComponent) == ["a"])
        assert("nothing stranded leaves the space's rows exactly as they are",
               mergedPins([u("a"), u("b")], []).map(\.lastPathComponent) == ["a", "b"])

        // Favourites migration: the union, in space order, deduped, capped.
        assert("the profile's own favourites come first",
               mergedFavourites(existing: [u("a")], perSpace: [[u("b")]]).map(\.lastPathComponent)
                   == ["a", "b"])
        assert("every space's grid is merged in, in space order",
               mergedFavourites(existing: [], perSpace: [[u("a"), u("b")], [u("c")]])
                   .map(\.lastPathComponent) == ["a", "b", "c"])
        assert("a favourite in two spaces is kept once, at its first position",
               mergedFavourites(existing: [], perSpace: [[u("a"), u("b")], [u("b"), u("c")]])
                   .map(\.lastPathComponent) == ["a", "b", "c"])
        assert("the merged grid keeps Arc's cap of twelve",
               mergedFavourites(existing: (0..<9).map { u("e\($0)") },
                                perSpace: [(0..<9).map { u("s\($0)") }]).count == favouritesCap)
        assert("the cap keeps the profile's own favourites, not the spaces'",
               mergedFavourites(existing: (0..<12).map { u("e\($0)") }, perSpace: [[u("s")]])
                   .allSatisfy { $0.lastPathComponent.hasPrefix("e") })
        assert("nothing to merge leaves the list alone",
               mergedFavourites(existing: [u("a"), u("b")], perSpace: [[], []])
                   .map(\.lastPathComponent) == ["a", "b"])
        assert("an empty everything merges to nothing",
               mergedFavourites(existing: [], perSpace: []).isEmpty)

        // Moving a tab into a Space: appended, and never twice.
        assert("a moved tab lands at the end of the target section",
               appending(u("c"), to: [u("a"), u("b")]).map(\.lastPathComponent) == ["a", "b", "c"])
        assert("moving a tab to a space it is already in changes nothing",
               appending(u("a"), to: [u("a"), u("b")]).count == 2)
        assert("a moved tab is the only thing in an empty space",
               appending(u("a"), to: []).map(\.lastPathComponent) == ["a"])

        // Reordering the footer dots.
        assert("a dot dragged right lands after the dot it was dropped on",
               reordered([1, 2, 3, 4], from: 0, to: 3) == [2, 3, 1, 4])
        assert("a dot dragged left lands before it",
               reordered([1, 2, 3, 4], from: 3, to: 1) == [1, 4, 2, 3])
        assert("a dot dropped on itself does nothing", reordered([1, 2, 3], from: 1, to: 1) == [1, 2, 3])
        assert("a dot dragged to the end goes to the end",
               reordered([1, 2, 3], from: 0, to: 3) == [2, 3, 1])
        assert("an out-of-range drag is refused rather than crashing",
               reordered([1, 2, 3], from: 9, to: 0) == [1, 2, 3])

        // The theme. What the editor's canvas, its "+"/"−" and its grain dial write down.
        var themed = Space(name: "T", profileID: pid, colorHex: "#4CAF6E")
        assert("a space that predates the gradient reads as the one colour it has",
               themeColors(of: themed) == ["#4CAF6E"])
        assert("a space with no colour at all has no stops to mix",
               themeColors(of: Space(name: "T", profileID: pid)).isEmpty)
        setThemeColors(["#4CAF6E", "#5A9BD5"], on: &themed)
        assert("the list is what a space with several colours reads back",
               themeColors(of: themed) == ["#4CAF6E", "#5A9BD5"])
        assert("…and colorHex is kept as the first of them, for everything that knows one",
               themed.colorHex == "#4CAF6E")
        setThemeColors(["#4CAF6E", "#5A9BD5", "#E48FB1", "#E3C34A"], on: &themed)
        assert("a fourth colour is refused rather than stored", themed.colors?.count == maxThemeColors)
        setThemeColors([], on: &themed)
        assert("clearing the colours clears both fields, not just the list",
               themed.colors == nil && themed.colorHex == nil && themeColors(of: themed).isEmpty)

        // The canvas is a wheel: angle is hue, distance from the centre is strength — black
        assert("mid-grey reopens half-way out in its own range", themePoint(hex: "#808080").map { abs($0.x - 0.75) < 0.002 && abs($0.y - 0.5) < 0.002 } == true)
        assert("invalid colours have no point", themePoint(hex: "sky") == nil)

        // The grain dial: three quarters of a turn, clockwise from bottom-left, and turned
        // by how far the finger sweeps rather than by where it lands.
        assert("straight up is the middle of the sweep", dialAngle(0.5) == 0)
        assert("the sweep's ends are a dead quarter apart at the bottom",
               abs(dialAngle(1) - dialAngle(0) - dialSweep) < 0.001)
        assert("a point straight up is at angle zero", dialRadians(dx: 0, dy: -1) == 0)
        assert("…and one to the right is a quarter turn clockwise",
               abs(dialRadians(dx: 1, dy: 0) - .pi / 2) < 0.001)
        assert("a drawn angle and a measured one agree", [0, 0.25, 0.5, 0.75, 1].allSatisfy { v in
            abs(dialRadians(dx: sin(dialAngle(v)), dy: -cos(dialAngle(v))) - dialAngle(v)) < 0.001
        })
        assert("a knob that has not been swept keeps its value",
               dialTurn(from: 1, to: 1, value: 0.4) == 0.4)
        assert("a sweep of the whole range turns the knob from one end to the other",
               abs(dialTurn(from: dialAngle(0), to: dialAngle(0) + dialSweep / 2,
                            value: 0) - 0.5) < 0.001)
        assert("sweeping backwards turns it back",
               abs(dialTurn(from: 0, to: -dialSweep / 4, value: 0.5) - 0.25) < 0.001)
        assert("a sweep across the wrap takes the short way round, not the long one",
               abs(dialTurn(from: 3.0, to: -3.0, value: 0.5) - (0.5 + (2 * .pi - 6) / dialSweep))
                   < 0.001)
        assert("sweeping past an end parks there rather than snapping to the other one",
               dialTurn(from: 0, to: 3, value: 0.95) == 1 && dialTurn(from: 0, to: -3, value: 0.05) == 0)

        // The swipe. A 300pt sidebar with three Spaces, standing in the middle one, unless
        // an assertion says otherwise.
        let w: CGFloat = 300
        func swipe(_ steps: [(CGFloat, Swipe.Phase)], dt: Double = 1.0 / 60,
                   count: Int = 3, index: Int = 1) -> (last: CGFloat?, commits: [Int]) {
            var s = Swipe(), last: CGFloat?, commits: [Int] = []
            for (dx, phase) in steps {
                let r = s.feed(dx: dx, dt: dt, phase: phase, width: w, count: count, index: index)
                last = r.offset
                if let c = r.commit { commits.append(c) }
            }
            return (last, commits)
        }
        // Which way a gesture is going, asked before any of it reaches the strip.
        assert("a pixel of noise has no direction yet",
               Swipe.sideways(horizontal: 4, vertical: 3) == nil)
        assert("a scroll down the list is never a swipe",
               Swipe.sideways(horizontal: 3, vertical: 6) == false
                   && Swipe.sideways(horizontal: 9, vertical: 6) == false
                   && Swipe.sideways(horizontal: 20, vertical: 60) == false)
        assert("a sideways flick is a swipe",
               Swipe.sideways(horizontal: 12, vertical: 3) == true)
        // A busy main thread gets the flick's first frames merged into one event.
        assert("a flick whose first event is already long keeps its direction, drift and all",
               Swipe.sideways(horizontal: 60, vertical: 8) == true)

        // Slow, so the flick rule never fires and the distance rule is what is being tested.
        func slow(_ total: CGFloat, steps: Int = 20) -> [(CGFloat, Swipe.Phase)] {
            [(0, .began)] + (0..<steps).map { _ in (total / CGFloat(steps), Swipe.Phase.changed) }
                + [(0, .ended)]
        }

        assert("the strip tracks the fingers one for one",
               swipe([(0, .began), (-30, .changed), (-30, .changed)]).last == -60)
        assert("crossing the distance threshold stays under the fingers until release",
               swipe([(0, .began), (-200, .changed)]).commits.isEmpty)
        assert("a short slow drag springs back rather than switching",
               swipe(slow(-w * 0.2, steps: 60), dt: 0.05).commits.isEmpty)
        do {
            var s = Swipe()
            _ = s.feed(dx: 0, dt: 0, phase: .began, width: w, count: 2, index: 1, create: true)
            let half = s.feed(dx: -w * 0.225, dt: 0.1, phase: .changed, width: w, count: 2, index: 1,
                              create: true)
            let ring = s.feed(dx: -w * 0.225, dt: 0.1, phase: .changed, width: w, count: 2, index: 1,
                              create: true)
            let solid = s.feed(dx: -w * 0.45, dt: 0.1, phase: .changed, width: w, count: 2, index: 1,
                               create: true)
            let released = s.feed(dx: 0, dt: 0.01, phase: .ended, width: w, count: 2, index: 1,
                                  create: true)
            let after = s.feed(dx: -w, dt: 0.1, phase: .momentum, width: w, count: 2, index: 1,
                               create: true)
            assert("a pull past the last space keeps the deliberate creation threshold",
                   half.commit == nil && abs(half.pull - 0.5) < 0.001
                       && abs(half.offset ?? 0) <= w * Swipe.bandCap)
            assert("…a full ring is not yet a space: the circle still has to fill",
                   ring.commit == nil && abs(ring.pull - 1) < 0.001)
            assert("…a solid circle waits for release and ignores the momentum tail",
                   solid.commit == nil && solid.pull == Swipe.pullFull && released.commit == 1 && after.commit == nil)
            assert("…while the same pull with nothing to create only bands",
                   Swipe.pull(-w * 0.5, width: w, count: 2, index: 1, create: false) == 0
                       && Swipe.pull(-w * 0.5, width: w, count: 2, index: 0, create: true) == 0)
        }
        assert("past three tenths of the sidebar switches to the next space",
               swipe(slow(-w * 0.4, steps: 60), dt: 0.05).commits == [1])
        assert("dragging the other way goes to the previous space",
               swipe(slow(w * 0.4, steps: 60), dt: 0.05).commits == [-1])
        assert("a short fast flick commits on velocity alone",
               swipe([(0, .began), (-20, .changed), (-20, .changed), (0, .ended)],
                     dt: 1.0 / 120).commits == [1])
        assert("a short flick back the way it came is a cancellation, not a commit",
               swipe([(0, .began), (-60, .changed), (50, .changed), (0, .ended)],
                     dt: 1.0 / 120).commits.isEmpty)
        assert("the strip never travels further than one sidebar width",
               swipe([(0, .began), (-2000, .changed)]).last == -w)

        // Rubber band at the ends.
        assert("the first space gives only a fraction of the travel rightwards",
               swipe([(0, .began), (100, .changed)], index: 0).last == 30)
        assert("and never past the cap",
               swipe([(0, .began), (1000, .changed)], index: 0).last == w * Swipe.bandCap)
        assert("the first space still tracks fully leftwards, where there is a space to go to",
               swipe([(0, .began), (-100, .changed)], index: 0).last == -100)
        assert("the last space rubber-bands leftwards",
               swipe([(0, .began), (-100, .changed)], index: 2).last == -30)
        assert("a rubber-banded gesture commits nothing, however far it went",
               swipe(slow(1000, steps: 60), dt: 0.05, index: 0).commits.isEmpty)
        assert("a lone space has nowhere to go and only ever bands",
               swipe([(0, .began), (-500, .changed)], count: 1, index: 0).last == -w * Swipe.bandCap)

        // Momentum, and one commit per gesture.
        assert("momentum after the fingers leave moves nothing",
               swipe([(0, .began), (-200, .changed), (0, .ended), (-400, .momentum)]).last == nil)
        assert("a whole momentum tail switches space exactly once",
               swipe([(0, .began), (-200, .changed), (0, .ended)]
                       + Array(repeating: (-400, Swipe.Phase.momentum), count: 8),
                     dt: 0.05).commits == [1])
        var once = Swipe()
        _ = once.feed(dx: 0, dt: 0, phase: .began, width: w, count: 3, index: 1)
        assert("crossing the distance threshold keeps tracking",
               once.feed(dx: -200, dt: 0.05, phase: .changed, width: w, count: 3, index: 1).commit == nil)
        assert("fingers-up commits the destination exactly once",
               once.feed(dx: 0, dt: 0, phase: .ended, width: w, count: 3, index: 1).commit == 1)
        assert("a second fingers-up in the same gesture does not",
               once.feed(dx: 0, dt: 0, phase: .ended, width: w, count: 3, index: 1).commit == nil)
        assert("and the strip is not dragged any further either",
               once.feed(dx: -99, dt: 0.05, phase: .changed, width: w, count: 3, index: 1).offset == nil)
        assert("a new gesture re-arms it",
               once.feed(dx: 0, dt: 0, phase: .began, width: w, count: 3, index: 1).offset == 0
                   && once.armed)
        assert("fingers up on an untouched strip springs back rather than committing",
               swipe([(0, .began), (0, .ended)]).commits.isEmpty)
        assert("travel is signed, so left then right cancels out",
               swipe([(0, .began), (-30, .changed), (30, .changed)]).last == 0)
        // The monitor only claims a gesture once it has a direction, which is several events
        // after the `.began` that opened it — so the state machine is routinely handed a
        // gesture that starts in the middle.
        assert("a gesture that arrives without its beginning still tracks",
               swipe([(-40, .changed), (-40, .changed), (-40, .changed)], dt: 0.05).last == -120)
        assert("…and still commits on the same rule",
               swipe([(-40, .changed), (-40, .changed), (-40, .changed), (0, .ended)],
                     dt: 0.05).commits == [1])
        // Coalesced events: a crawl's worth of travel delivered with no gap between samples,
        // which without the floor reads as forty times the speed the fingers were going.
        assert("a coalesced burst cannot fake a flick",
               swipe([(0, .began), (-2, .changed), (-2, .changed), (0, .ended)],
                     dt: 0.0001).commits.isEmpty)
        assert("…while the same travel at a real frame rate is still just a crawl",
               swipe([(0, .began), (-2, .changed), (-2, .changed), (0, .ended)],
                     dt: 1.0 / 120).commits.isEmpty)

        // A Space's tabs, kept alive behind the one being shown. See `Stash`.
        func shown(_ rows: (String, TabKind)...) -> [(id: String, kind: TabKind)] {
            rows.map { (id: $0.0, kind: $0.1) }
        }
        let open = shown(("fav", .favourite), ("pin", .pinned), ("t1", .today), ("t2", .today))
        assert("leaving a Space puts its own tabs in the stash, in strip order",
               Stash.leaving(open) == ["pin", "t1", "t2"])
        assert("a favourite never enters a stash — the grid is the profile's, not the Space's",
               !Stash.leaving(open).contains("fav"))
        assert("coming back puts the same tabs back in the same order, behind the grid",
               Stash.entering(shown(("fav", .favourite)), stashed: Stash.leaving(open))
                   == open.map(\.id))
        assert("a Space of nothing but favourites stashes nothing and comes back as itself",
               Stash.leaving(shown(("fav", .favourite))).isEmpty
                   && Stash.entering(shown(("fav", .favourite)), stashed: []) == ["fav"])

        // The fingerprint: what says whether the stash still describes the Space on disk.
        let folders = Data(#"{"entries":[]}"#.utf8)
        func mark(_ today: [URL], _ pinned: [URL], _ shapes: [Data?] = [folders, nil]) -> SpaceFingerprint {
            TabStore.fingerprint(tabURLs: today, pinnedTabURLs: pinned, shapes: shapes)
        }
        let asLeft = mark([u("t1"), u("t2")], [u("p1")])
        assert("a Space nothing has touched fingerprints the same, so its stash comes back",
               asLeft == mark([u("t1"), u("t2")], [u("p1")]))
        assert("a page moved into the Space from another window drops the stash",
               asLeft != mark([u("t1"), u("t2"), u("t3")], [u("p1")]))
        assert("so does the same pages left in a different order",
               asLeft != mark([u("t2"), u("t1")], [u("p1")]))
        assert("a folder edited in the Library drops it too, with every url unchanged",
               asLeft != mark([u("t1"), u("t2")], [u("p1")], [Data(#"{"e":1}"#.utf8), nil]))
        assert("the two sections are not run together: pinning a tab is an edit",
               mark([u("a")], []) != mark([], [u("a")]))
        assert("a Space deleted from under the stash fingerprints as an empty one",
               asLeft != mark([], [], [nil, nil]))

        // And where Reveal lands once that switch has happened. A stash that failed its
        // fingerprint was rebuilt from disk, so the tab the media tray named is gone.
        assert("revealing a page a Space was keeping alive lands on that page",
               TabStore.revealed("t1", strip: ["fav", "t1", "t2"], landing: "fav") == "t1")
        assert("one torn down by a rebuild lands on the Space's landing row instead",
               TabStore.revealed("t1", strip: ["fav", "t3"], landing: "t3") == "t3")
        assert("and on nothing at all when the Space came back empty",
               TabStore.revealed("t1", strip: [], landing: String?.none) == nil)

        return out
    }
}
