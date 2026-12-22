import vane
import VaneCore
import SwiftUI

// MARK: - check

extension Pins {
    /// The model, proved offline: creating, moving in and out, reordering, deleting,
    /// the nesting cap, collapse and the codable round-trip.
    package nonisolated static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }
        do {
            var claude = Folder(id: UUID(), name: "\u{2705} Claude for x"); claude.extensionOwner = "e"
            var working = Folder(id: UUID(), name: "\u{231B}\u{FE0F} Claude"); working.extensionOwner = "e"
            let mine = Folder(id: UUID(), name: "\u{2705} Done")
            assert("an extension's status leaves its folder's name for its icon",
                   claude.extensionStatus == .done && claude.shownName == "Claude for x"
                       && working.extensionStatus == .working && working.shownName == "Claude")
            assert("a folder the user named with a status emoji keeps it",
                   mine.extensionStatus == nil && mine.shownName == mine.name)
            var renamed = claude; renamed.name = claude.named("Notes")
            assert("renaming an extension's folder keeps its status",
                   renamed.extensionStatus == .done && renamed.shownName == "Notes"
                       && mine.named("Mine") == "Mine")
        }
        /// A section of loose tabs, named "a", "b"… so the assertions read as lists.
        func flat(_ ids: String...) -> Pins {
            Pins(entries: ids.map { Entry(row: .tab($0), parent: nil) })
        }
        func shown(_ p: Pins) -> [String] { p.visible.map(\.id) }

        // Making one.
        var p = flat("a", "b", "c")
        assert("a bare section is the pinned tabs in order", p.tabs == ["a", "b", "c"])
        let work = p.newFolder(named: "Work", next: "b")
        assert("a new folder lands where the row it was made from was",
               p.entries.count == 4 && p.entries[1].folder?.name == "Work")
        assert("…and it starts empty", work.map { p.tabs(in: $0.id) } == [])

        // Moving in and out.
        guard let work else { return out + [("a folder was made", false)] }
        p.move("b", into: work.id)
        assert("a tab dropped on a folder goes in it", p.tabs(in: work.id) == ["b"])
        assert("…without leaving its section", p.tabs == ["a", "b", "c"])
        p.move("c", into: work.id)
        assert("a second tab lands after the first", p.tabs(in: work.id) == ["b", "c"])
        assert("the folder's tabs are drawn under it, in order",
               shown(p) == ["a", work.id.uuidString, "b", "c"])
        p.move("b", next: "a", after: false)
        assert("a tab dragged out of a folder leaves it", p.tabs(in: work.id) == ["c"])
        assert("…and lands where it was dropped", p.tabs == ["b", "a", "c"])

        // Collapsing.
        p.toggle(folder: work.id)
        assert("a folded folder hides its tabs", shown(p) == ["b", "a", work.id.uuidString])
        assert("…but does not lose them", p.tabs(in: work.id) == ["c"])
        p.toggle(folder: work.id)
        assert("unfolding brings them back", shown(p).count == 4)

        // Deleting lifts the children out.
        var d = flat("a", "b")
        let box = d.newFolder(named: "Box", next: "b")!
        d.move("b", into: box.id)
        d.remove(folder: box.id)
        assert("deleting a folder keeps its tabs", d.tabs == ["a", "b"])
        assert("…in the place the folder was", shown(d) == ["a", "b"])
        assert("…and the folder itself is gone", d.folder(box.id) == nil)

        // Nesting, and its ceiling.
        var n = flat("a")
        let l0 = n.newFolder(named: "L0")!
        n.move("a", into: l0.id)
        let l1 = n.newFolder(named: "L1")!
        n.move(l1.id.uuidString, into: l0.id)
        assert("a folder can be dropped into a folder", n.depth(of: n.index(of: l1.id)!) == 1)
        let l2 = n.newFolder(named: "L2")!
        n.move(l2.id.uuidString, into: l1.id)
        assert("…two deep as well", n.depth(of: n.index(of: l2.id)!) == 2)
        let l3 = n.newFolder(named: "L3")!
        n.move(l3.id.uuidString, into: l2.id)
        assert("…and no deeper: a fourth level is refused, not clamped",
               n.depth(of: n.index(of: l3.id)!) == 0)
        assert("a tab still fits at the deepest level",
               { var c = n; c.move("a", into: l2.id); return c.depth(of: c.index(of: "a")!) == 3 }())
        n.move(l0.id.uuidString, into: l1.id)
        assert("a folder cannot be dropped inside itself",
               n.depth(of: n.index(of: l0.id)!) == 0)
        n.move(l0.id.uuidString, into: l2.id)
        assert("…nor inside one of its own children",
               n.depth(of: n.index(of: l0.id)!) == 0)
        n.move(l0.id.uuidString, next: l0.id.uuidString, after: true)
        assert("…nor next to itself", n.index(of: l0.id) == 0)
        var deep = flat("t")
        let outer = deep.newFolder(named: "Outer")!, inner = deep.newFolder(named: "Inner")!
        deep.move("t", into: inner.id)
        deep.move(inner.id.uuidString, into: outer.id)
        assert("a folder carrying tabs is measured in folders, not in rows",
               deep.depth(of: deep.index(of: inner.id)!) == 1
                   && deep.depth(of: deep.index(of: "t")!) == 2)

        // A folder moves with everything in it.
        var m = flat("a")
        let g = m.newFolder(named: "G")!
        m.move("a", into: g.id)
        m.move(g.id.uuidString, next: "a", after: true)
        assert("a folder dragged beside its own child does nothing",
               shown(m) == [g.id.uuidString, "a"])
        m.entries.append(Entry(row: .tab("z"), parent: nil))
        m.move(g.id.uuidString, next: "z", after: true)
        assert("a folder dragged past a tab takes its tabs with it",
               shown(m) == ["z", g.id.uuidString, "a"])
        m.move(g.id.uuidString, next: "z", after: false)
        assert("…and back again", shown(m) == [g.id.uuidString, "a", "z"])

        // Syncing against the strip.
        var s = flat("a", "b")
        let f = s.newFolder(named: "F", next: "b")!
        s.move("b", into: f.id)
        s.sync(tabs: ["a", "b", "c"])
        assert("a newly pinned tab joins at the end, at the top level",
               s.tabs == ["a", "b", "c"] && s.entries.last?.parent == nil)
        s.sync(tabs: ["a", "c"])
        assert("an unpinned tab leaves the folder it was in", s.tabs(in: f.id) == [])
        assert("…and the folder stays", s.folder(f.id) != nil)
        s.sync(tabs: ["a", "c"])
        assert("syncing twice changes nothing", s.tabs == ["a", "c"])

        // Renaming rows: the same shape, other identities.
        let names = s.mapped { $0 == "a" ? "https://a.example" : nil }
        assert("a mapped section keeps its folders", names.folder(f.id) != nil)
        assert("…renames the tabs it can", names.tabs == ["https://a.example"])
        assert("…and the original is untouched", s.tabs == ["a", "c"])
        assert("mapping back is the identity",
               names.mapped { $0 == "https://a.example" ? "a" : nil }.tabs == ["a"])

        // Editing a folder.
        var e = Pins()
        let icon = e.newFolder(named: "Icons")!
        e.edit(folder: icon.id) { $0.name = "Renamed"; $0.icon = "🎧" }
        assert("a folder can be renamed", e.folder(icon.id)?.name == "Renamed")
        assert("…and given an emoji", e.folder(icon.id)?.iconIsEmoji == true)
        assert("an SF Symbol name is not an emoji", Folder(id: UUID(), name: "x").iconIsEmoji == false)
        assert("editing a folder that has gone does nothing",
               { var c = e; c.edit(folder: UUID()) { $0.name = "no" }; return c == e }())

        // Which folder a row is in — what a pinned tab's accessibility value says.
        var h = flat("a", "b")
        let box2 = h.newFolder(named: "Box", next: "b")!
        h.move("b", into: box2.id)
        assert("a tab in a folder knows which one", h.folder(holding: "b")?.name == "Box")
        assert("a tab at the top of the section is in none", h.folder(holding: "a") == nil)
        assert("a row nobody has heard of is in none", h.folder(holding: "zz") == nil)

        // The cap, asked before anything is moved.
        assert("there is always room for a folder at the top", h.canNestFolder(next: nil))
        assert("…and beside a tab at the top", h.canNestFolder(next: "a"))
        var cap = Pins()
        var last = cap.newFolder(named: "L0")!
        for i in 1...Pins.maxDepth {
            let next = cap.newFolder(named: "L\(i)")!
            cap.move(next.id.uuidString, into: last.id)
            last = next
        }
        cap.entries.append(Entry(row: .tab("t"), parent: nil))
        cap.move("t", into: last.id)
        assert("a tab still fits inside the deepest folder", cap.tabs(in: last.id) == ["t"])
        assert("but a folder beside that tab would be one level too deep",
               !cap.canNestFolder(next: "t"))
        assert("…and asking for one makes nothing",
               { var c = cap; return c.newFolder(next: "t") == nil }())
        assert("a sibling of the deepest folder is still allowed",
               cap.canNestFolder(next: last.id.uuidString))

        // Restoring: the shape's order, then whatever it has not heard of.
        func url(_ s: String) -> URL { URL(string: "https://e.example/\(s)")! }
        var r = Pins()
        r.entries = [Entry(row: .tab("https://e.example/b"), parent: nil),
                     Entry(row: .tab("https://e.example/a"), parent: nil)]
        assert("with no saved shape the urls come back as they are",
               TabStore.pinOrder(shape: nil, urls: [url("a"), url("b")]) == [url("a"), url("b")])
        assert("the saved shape decides the order",
               TabStore.pinOrder(shape: r, urls: [url("a"), url("b")]) == [url("b"), url("a")])
        assert("a url the shape has never heard of comes after the ones it has",
               TabStore.pinOrder(shape: r, urls: [url("a"), url("c"), url("b")])
                   == [url("b"), url("a"), url("c")])
        assert("a shape naming a url the window has not got skips it",
               TabStore.pinOrder(shape: r, urls: [url("a")]) == [url("a")])
        var dup = Pins()
        dup.entries = [Entry(row: .tab("https://e.example/a"), parent: nil),
                       Entry(row: .tab("https://e.example/b"), parent: nil),
                       Entry(row: .tab("https://e.example/a"), parent: nil)]
        assert("two pinned tabs on the same page both come back",
               TabStore.pinOrder(shape: dup, urls: [url("a"), url("a"), url("b")])
                   == [url("a"), url("b"), url("a")])
        assert("…and a shape asking for more of them than there are invents none",
               TabStore.pinOrder(shape: dup, urls: [url("a"), url("b")])
                   == [url("a"), url("b")])
        assert("…while a window holding more of them than the shape names keeps the rest",
               TabStore.pinOrder(shape: dup, urls: [url("a"), url("a"), url("a"), url("b")])
                   == [url("a"), url("b"), url("a"), url("a")])
        assert("an empty window restores nothing", TabStore.pinOrder(shape: dup, urls: []).isEmpty)

        // --- Today's folders: the same shape, in the section that auto-archives ---
        //
        // Every rule Today has that Pinned does not, driven through the same value the
        // sidebar draws — no window, no `Tab`, no defaults suite.
        func today() -> (Pins, UUID) {
            var t = Pins(entries: ["a", "b", "c"].map { Entry(row: .tab($0), parent: nil) })
            let box = t.newFolder(named: "Reading", next: "a")!
            t.move("a", into: box.id)
            t.move("b", into: box.id)
            return (t, box.id)
        }
        var (day, reading) = today()
        assert("a Today folder holds its tabs like any other",
               day.tabs(in: reading) == ["a", "b"] && day.tabs == ["a", "b", "c"])

        // A tab archived by any path — the sweep, ⌘W, ×, Archive Tab — just leaves its row.
        day.sync(tabs: ["a", "c"])
        day.removeEmptyFolders()
        assert("a tab archived out of a Today folder simply leaves it",
               day.tabs(in: reading) == ["a"] && day.folder(reading) != nil)
        day.sync(tabs: ["c"])
        day.removeEmptyFolders()
        assert("…and the last one out takes the folder with it",
               day.folder(reading) == nil && day.tabs == ["c"] && day.entries.count == 1)

        // Clear: every Today tab archived in one burst, folders and all.
        (day, reading) = today()
        day.sync(tabs: [])
        day.removeEmptyFolders()
        assert("Clear leaves no tabs and no folders behind in Today", day.entries.isEmpty)
        (day, reading) = today()
        var nested = day
        let deeper = nested.newFolder(named: "Inner")!
        nested.move(deeper.id.uuidString, into: reading)
        nested.sync(tabs: [])
        nested.removeEmptyFolders()
        assert("…however deep the folders went", nested.entries.isEmpty)

        // A new tab, an un-pinned one and one moved in from another Space: all outside every
        // folder. `sync` takes a row it has not seen at the top level; `put` is what
        // `TabStore.move(_:to:)` uses to land one at the head of the section instead.
        day.sync(tabs: ["a", "b", "c", "new"])
        assert("a new Today tab lands outside every folder, at the end of the section",
               day.folder(holding: "new") == nil && day.tabs.last == "new")
        day.sync(tabs: ["a", "b", "c", "new", "back"])
        day.put("back", at: Spot(parent: nil, index: 0))
        assert("an un-pinned tab lands at the top of Today, in no folder",
               day.tabs.first == "back" && day.folder(holding: "back") == nil)

        // Re-laying: the strip's order, said to the shape. Both directions are needed —
        // a tidy lays the folders out and the strip follows, its undo hands a whole order
        // back and the shape follows that.
        (day, reading) = today()
        day.relay(["c", "b", "a"])
        assert("re-laying puts the rows in the order it was given",
               day.tabs == ["c", "b", "a"])
        assert("…each still in the folder it was in", day.tabs(in: reading) == ["b", "a"])
        assert("…and the folder arrives with the first of its tabs",
               shown(day) == ["c", reading.uuidString, "b", "a"])
        (day, reading) = today()
        let laid = day
        day.relay(["a", "b", "c"])
        assert("re-laying an already-laid section changes nothing", day == laid)
        (day, reading) = today()
        day.relay(["c"])
        assert("a folder the new order names nothing for is dropped",
               day.folder(reading) == nil && day.tabs == ["c"])
        (day, reading) = today()
        day.relay(["c", "b", "a", "unheard-of"])
        assert("a row the shape has never heard of is not invented", day.tabs.count == 3)
        (day, reading) = today()
        day.relay(["c", "c", "a", "b"])
        assert("an order naming the same tab twice draws it once",
               day.tabs == ["c", "a", "b"] && day.entries.count == 4)

        // "Archive All Tabs in Folder" un-pins its rows to the *head* of the Today strip,
        // while `sync` takes a row it has not seen at the end of the shape. The relay is what
        // puts the section back in the order the strip has it.
        (day, reading) = today()
        day.sync(tabs: ["a", "b", "c", "unpinned"])
        day.relay(["unpinned", "a", "b", "c"])
        assert("a row un-pinned to the head of Today is drawn at the head",
               shown(day) == ["unpinned", reading.uuidString, "a", "b", "c"])

        // Beside the opener: what a ⌘-click, an adopted popup and Peek's ⌘O ask of the shape
        // once the strip has already put the tab there. See `TabStore.placeBeside`.
        (day, reading) = today()
        day.sync(tabs: ["a", "b", "c", "new"])
        day.insert("new", after: "a")
        assert("a tab opened beside one in a folder joins that folder",
               day.folder(holding: "new")?.id == reading && day.tabs(in: reading) == ["a", "new", "b"])
        (day, reading) = today()
        day.sync(tabs: ["a", "b", "c", "new"])
        day.insert("new", after: "c")
        assert("…and beside a loose one it stays loose",
               day.folder(holding: "new") == nil && day.tabs == ["a", "b", "c", "new"])
        (day, reading) = today()
        day.sync(tabs: ["a", "b", "c", "new"])
        day.insert("new", after: nil)
        assert("a tab opened from a pinned row lands at the head, outside every folder",
               shown(day) == ["new", reading.uuidString, "a", "b", "c"])
        var first = Pins()
        first.sync(tabs: ["only"])
        first.insert("only", after: nil)
        assert("the first tab of an empty section has nothing to be beside",
               first.tabs == ["only"])

        // What a tidy may touch. A tab the user filed by hand is already tidy.
        (day, reading) = today()
        assert("the tabs in a Today folder are filed, and the loose ones are not",
               day.filed == ["a", "b"])

        // --- The Today shape coming back off disk ---
        // Named by the url each tab was *opened with*: a restored tab is normally parked and
        // answers `currentURL` at once, but with suspension off it is still loading when this
        // runs, and keying on `currentURL` there dropped every folder on every launch.
        var onDisk = Pins(entries: ["https://e.example/a", "https://e.example/b"]
                              .map { Entry(row: .tab($0), parent: nil) })
        let read = onDisk.newFolder(named: "Reading", next: "https://e.example/a")!
        onDisk.move("https://e.example/a", into: read.id)
        let live = TabStore.adopted(onDisk, opened: [("https://e.example/a", "id-a"),
                                                     ("https://e.example/c", "id-c")])
        assert("a Today folder comes back around the tab restored for its url",
               live.tabs(in: read.id) == ["id-a"])
        assert("…a url the Space no longer has is dropped rather than invented",
               live.tabs == ["id-a", "id-c"])
        assert("…and a tab the shape never named is taken in, loose",
               live.folder(holding: "id-c") == nil)
        assert("a Space that has never had Today folders comes back as loose tabs",
               TabStore.adopted(nil, opened: [("https://e.example/a", "id-a")])
                   == Pins(entries: [Entry(row: .tab("id-a"), parent: nil)]))

        // An undone tidy: the folders it made go, every tab stays, and the order comes back.
        var undone = Pins(entries: ["a", "b", "c", "d"].map { Entry(row: .tab($0), parent: nil) })
        let g1 = undone.newFolder(named: "Work")!, g2 = undone.newFolder(named: "Rest")!
        undone.move("a", into: g1.id)
        undone.move("c", into: g1.id)
        undone.move("b", into: g2.id)
        undone.move("d", into: g2.id)
        undone.relay(["a", "c", "b", "d"])
        assert("a tidy lays its groups out as runs, in group order",
               shown(undone) == [g1.id.uuidString, "a", "c", g2.id.uuidString, "b", "d"])
        for made in [g1.id, g2.id] { undone.remove(folder: made) }
        undone.relay(["a", "b", "c", "d"])
        assert("undoing it puts the order back exactly", undone.tabs == ["a", "b", "c", "d"])
        assert("…and leaves no folder behind", undone.entries.allSatisfy { $0.folder == nil })

        // A Space with nothing under the Today key, and a Space with junk under it: both are
        // "no folders", and neither is allowed to be a failure to bring the Space up.
        var none = Pins?.none ?? Pins()
        none.sync(tabs: ["a", "b"])
        assert("a Space saved before Today had folders loads as loose tabs",
               none.tabs == ["a", "b"] && none.entries.allSatisfy { $0.folder == nil })
        assert("…and junk where a shape should be decodes to nothing rather than throwing",
               (try? JSONDecoder().decode(Pins.self, from: Data("{".utf8))) == nil)

        // --- A whole folder dragged across the divider ---
        // Everything `TabStore.move(folder:from:to:at:)` does before it re-kinds the tabs and
        // saves: two sections, one folder taken out of one and put into the other.
        func sections() -> (from: Pins, to: Pins, folder: UUID) {
            var from = Pins(entries: ["a", "b", "c"].map { Entry(row: .tab($0), parent: nil) })
            let box = from.newFolder(named: "Reading", next: "a")!
            from.move("a", into: box.id)
            from.move("b", into: box.id)
            return (from, flat("p"), box.id)
        }
        let (dayside, pinside, boxed) = sections()
        let sectionEnd = Pins.Spot(parent: nil, index: .max)
        guard let up = TabStore.moved(folder: boxed, from: dayside, to: pinside, at: sectionEnd)
        else { return out + [("a folder crosses the divider", false)] }
        assert("a folder dragged up to Pinned arrives with its rows",
               up.to.tabs(in: boxed) == ["a", "b"] && up.to.tabs == ["p", "a", "b"])
        assert("…at the end of the section, where a pinned tab lands",
               shown(up.to) == ["p", boxed.uuidString, "a", "b"])
        assert("…and Today keeps only what was not in it",
               up.from.folder(boxed) == nil && up.from.tabs == ["c"])
        // Which tabs change kind, said by the only thing that knows which they are: the store
        // re-kinds what the folder was holding, and nothing else in either section.
        assert("…so the tabs that change section are the ones the folder held",
               Set(dayside.tabs(in: boxed)) == Set(up.to.tabs).subtracting(pinside.tabs))
        var folded = dayside
        folded.edit(folder: boxed) { $0.collapsed = true; $0.icon = "🎧" }
        assert("…and the record arrives with its name, its glyph and its fold",
               TabStore.moved(folder: boxed, from: folded, to: pinside, at: sectionEnd)?
                   .to.folder(boxed) == folded.folder(boxed))
        // The other direction, which is also what the toast's Undo runs.
        assert("dragging it back down puts both sections back exactly",
               TabStore.moved(folder: boxed, from: up.to, to: up.from,
                              at: Pins.Spot(parent: nil, index: 0)).map {
                   $0.from == pinside && $0.to == dayside
               } == true)

        // Into a pinned folder rather than beside its rows, and the cap counted over the
        // whole subtree — a folder two levels tall needs two levels of room.
        var (tall, receiving, outermost) = sections()
        let within = tall.newFolder(named: "Inner")!
        tall.move(within.id.uuidString, into: outermost)
        var top = receiving.newFolder(named: "Top")!
        receiving.edit(folder: top.id) { $0.collapsed = true }
        assert("a folder two levels tall fits inside a top-level pinned folder",
               TabStore.moved(folder: outermost, from: tall, to: receiving,
                              at: Pins.Spot(parent: top.id, index: .max))
                   .map { $0.to.depth(of: $0.to.index(of: within.id)!) } == 2)
        // Unfolding a folded folder to show what arrived is the store's to do, and it waits
        // on this answer — rows in it, or nothing at all. See `TabStore.move(folder:into:)`.
        assert("…and the rows land inside it, folded though it is",
               TabStore.moved(folder: outermost, from: tall, to: receiving,
                              at: Pins.Spot(parent: top.id, index: .max))?
                   .to.tabs(in: top.id) == ["a", "b"])
        for _ in 1...Pins.maxDepth {
            let next = receiving.newFolder(named: "Down")!
            receiving.move(next.id.uuidString, into: top.id)
            top = next
        }
        assert("…but not inside one already at the cap, and then neither section moves",
               TabStore.moved(folder: outermost, from: tall, to: receiving,
                              at: Pins.Spot(parent: top.id, index: .max)) == nil)
        assert("…nor into a folder that has gone since the drag began",
               TabStore.moved(folder: outermost, from: tall, to: receiving,
                              at: Pins.Spot(parent: UUID(), index: 0)) == nil)

        // An Undo taken after the folder the drag emptied has been swept up: the row comes
        // back to the section rather than to a folder that is not there any more.
        let orphaned = Pins.Spot(parent: UUID(), index: 0)
        assert("an Undo whose old folder has gone lands at the end of the section",
               dayside.landing(for: orphaned) == sectionEnd)
        assert("…so the folder does come back, rather than the Undo quietly doing nothing",
               TabStore.moved(folder: boxed, from: up.to, to: up.from,
                              at: up.from.landing(for: orphaned))?.to.tabs == ["c", "a", "b"])
        assert("…while a spot whose folder is still there is the spot it was",
               dayside.landing(for: Pins.Spot(parent: boxed, index: 1))
                   == Pins.Spot(parent: boxed, index: 1))

        // A live folder stays pinned: its source keeps filling it, and Today would archive
        // the rows out from under the refresh that put them there.
        var filled = pinside
        let keptFull = filled.newFolder(named: "Review Requested")!
        filled.edit(folder: keptFull.id) { $0.live = .github(GitHubQuery(filter: .mentioned)) }
        assert("a live folder does not cross the divider",
               TabStore.moved(folder: keptFull.id, from: filled, to: dayside,
                              at: sectionEnd) == nil)
        // Asked of the whole subtree: what is dragged is the folder *and* everything under it.
        var carrying = pinside
        let plain = carrying.newFolder(named: "Work")!
        let mentions = carrying.newFolder(named: "Mentions")!
        carrying.move(mentions.id.uuidString, into: plain.id)
        carrying.edit(folder: mentions.id) { $0.live = .github(GitHubQuery(filter: .mentioned)) }
        assert("a plain folder carrying a live one does not cross either",
               TabStore.moved(folder: plain.id, from: carrying, to: dayside,
                              at: sectionEnd) == nil)
        carrying.edit(folder: mentions.id) { $0.live = nil }
        assert("…and the same two folders cross once nothing under them is live",
               TabStore.moved(folder: plain.id, from: carrying, to: dayside,
                              at: sectionEnd)?.to.folder(mentions.id) != nil)
        assert("a folder neither section has heard of crosses nothing",
               TabStore.moved(folder: UUID(), from: dayside, to: pinside, at: sectionEnd) == nil)

        // Codable, which is how the section survives a relaunch.
        if let data = try? JSONEncoder().encode(p),
           let back = try? JSONDecoder().decode(Pins.self, from: data) {
            assert("a section survives a codable round-trip", back == p)
            assert("…including what is folded and what is not",
                   back.folder(work.id)?.collapsed == p.folder(work.id)?.collapsed)
        } else {
            assert("a section survives a codable round-trip", false)
        }
        assert("an empty section round-trips too",
               (try? JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(Pins()))) == Pins())

        // Nonsense in, nothing out.
        var junk = flat("a")
        junk.move("nope", into: UUID())
        junk.move("a", next: "nope", after: true)
        junk.remove(folder: UUID())
        junk.remove(tab: "nope")
        assert("moves naming rows that are not there do nothing", junk == flat("a"))
        assert("an empty section has nothing to draw", Pins().visible.isEmpty)

        // --- When a window with an empty section may clear the shape on disk ---
        var emptied = Pins()
        _ = emptied.newFolder(named: "Work")
        var owned = flat("a", "b")
        _ = owned.newFolder(named: "Work", next: "b")
        assert("a fresh profile has no shape to clear, and clearing nothing is harmless",
               TabStore.clearsShape(saved: nil))
        assert("folders left behind with no tabs in them are cleared",
               TabStore.clearsShape(saved: emptied))
        assert("…which is the whole of what an undone tidy leaves on a window with no pins",
               emptied.tabs.isEmpty && !emptied.entries.isEmpty)
        assert("a shape another window's rows are still in is left alone",
               !TabStore.clearsShape(saved: owned))
        assert("even a shape of loose tabs with no folders at all",
               !TabStore.clearsShape(saved: flat("a")))
        assert("an empty shape is cleared rather than kept", TabStore.clearsShape(saved: Pins()))

        // --- One row put back where it was, and nothing else touched ---
        // What the "Unpinned" toast's Undo does. The old undo put a snapshot of the whole
        // section back, so a folder made — or a row dragged — while the toast was up was
        // quietly reverted and written to disk with it.
        var sec = flat("a", "b", "c")
        let nest = sec.newFolder(named: "Nest", next: "b")!
        sec.move("b", into: nest.id)
        sec.move("c", into: nest.id)
        let bSpot = sec.spot(of: "b")!
        assert("a row's place is its folder and how far down it",
               bSpot == Pins.Spot(parent: nest.id, index: 0))

        // (1) The folder is still there: back into it, at the index it had.
        var back1 = sec
        back1.remove(tab: "b")
        back1.entries.append(Entry(row: .tab("b"), parent: nil))   // what `sync` does
        assert("…and it goes back into that folder, in front of the row it preceded",
               { var c = back1; c.put("b", at: bSpot)
                 return c.children(of: nest.id) == ["b", "c"] && c == sec }())

        // (2) The folder has gone: the end of the section, not a folder resurrected.
        var back2 = back1
        back2.remove(folder: nest.id)
        back2.put("b", at: bSpot)
        assert("a row whose folder has gone lands at the end of the section",
               back2.tabs == ["a", "c", "b"] && back2.folder(nest.id) == nil
                   && back2.folder(holding: "b") == nil)

        // (3) Everything the user did while the toast was up survives the undo.
        var back3 = back1
        let made = back3.newFolder(named: "Made")!
        back3.move("a", into: made.id)
        back3.put("b", at: bSpot)
        assert("a folder made while the toast was up survives the undo",
               back3.folder(made.id)?.name == "Made" && back3.children(of: made.id) == ["a"]
                   && back3.children(of: nest.id) == ["b", "c"])

        // The tail of a folder, and a folder emptied while the toast was up.
        let cSpot = sec.spot(of: "c")!
        var tail = sec
        tail.remove(tab: "c")
        tail.entries.append(Entry(row: .tab("c"), parent: nil))
        tail.put("c", at: cSpot)
        assert("a row that was last in its folder goes back last", tail == sec)
        var lone = flat("a")
        let empty = lone.newFolder(named: "Empty")!
        lone.entries.append(Entry(row: .tab("b"), parent: nil))
        lone.put("b", at: Pins.Spot(parent: empty.id, index: 0))
        assert("a row going back into a folder that is now empty is its only child",
               lone.children(of: empty.id) == ["b"])
        assert("a place is only ever asked for a row that is there", sec.spot(of: "nope") == nil)

        return out
    }
}
