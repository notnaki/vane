import XCTest
@testable import vane
@testable import VaneMenu
@testable import VaneSpaceTools
@testable import VaneLibrary

@MainActor final class SpaceLayoutRestoreTests: XCTestCase {
    private func store() -> TabStore {
        TestEnvironment.prepare()
        let profile = ProfileManager.shared.create(name: "Templates test \(UUID())")
        let space = Space(name: "Source", profileID: profile.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile.id))
        let store = TabStore(profileID: profile.id, space: space, session: [])
        addTeardownBlock { @MainActor in
            let owned = store.everyTab
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(owned)
            _ = ProfileManager.shared.delete(profile.id)
        }
        return store
    }

    private func coldCopy(in store: TabStore, locked: Bool = false) throws -> Space {
        let ids = (0..<3).map { _ in UUID() }
        let urls = ["https://example.test/same", "https://example.test/same", "https://example.test/free"].map { URL(string: $0)! }
        var folder = Folder(name: "Saved folder"); folder.requiresAuthentication = locked ? true : nil
        let layout = SpaceLayout(tabs: ids.indices.map { .init(id: ids[$0], url: urls[$0], kind: .today,
                                                              title: "Page", customName: ["Alpha", "Beta", "Free"][$0]) },
            pins: Pins(), today: Pins(entries: [.init(row: .folder(folder))] + ids.map { .init(row: .tab($0.uuidString), parent: folder.id) }),
            splits: [.init(urls: Array(urls.prefix(2)).map(\.absoluteString), vertical: true, active: 1,
                           ids: Array(ids.prefix(2)).map(\.uuidString), weights: [0.25, 0.75])], selected: ids[1])
        let library = WorkspaceTemplates(manager: .shared)
        let saved = try library.save(name: "Saved", space: try XCTUnwrap(store.currentSpace), layout: layout,
                                     unlocked: locked ? [folder.id] : [])
        return try library.create(saved.id, profile: store.profileID, name: "Cold copy",
                                  unlocked: Set(saved.layout.protectedFolders.map(\.id)))
    }

    /// Auto Archive counts the time Vane was closed: the clock comes back with the tab.
    func testIdleClockSurvivesARelaunchAndUnpinningStartsItAgain() throws {
        let quit = store()
        let now = Date.now, day: TimeInterval = 86_400
        func entry(_ name: String, _ kind: TabKind, used: Date?) -> Session.Entry {
            .init(id: UUID().uuidString, url: "https://example.test/\(name)", title: name, kind: kind,
                  home: kind == .today ? nil : "https://example.test/\(name)", lastUsed: used)
        }
        let old = now.addingTimeInterval(-2 * day)
        let saved = [entry("pin", .pinned, used: old), entry("old", .today, used: old),
                     entry("recent", .today, used: now.addingTimeInterval(-60)), entry("unknown", .today, used: nil),
                     entry("selected", .today, used: old)]
        let back = TabStore(profileID: quit.profileID, space: quit.currentSpace, session: saved,
                            selected: saved.last?.id.flatMap(UUID.init(uuidString:)))
        defer { back.window = nil; TabStore.all.removeAll { $0 === back }; SharedTabs.release(back.everyTab) }
        func names() -> [String] { back.tabs.map { $0.currentURL?.lastPathComponent ?? "" } }
        XCTAssertEqual(names(), ["pin", "old", "recent", "unknown", "selected"])
        // Written down again as it came back, not as "now".
        let row = try XCTUnwrap(back.tabs.first { $0.currentURL?.lastPathComponent == "old" })
        XCTAssertEqual(row.lastUsed.timeIntervalSince(old), 0, accuracy: 1)
        XCTAssertEqual(row.snapshot.lastUsed?.timeIntervalSince(old) ?? .infinity, 0, accuracy: 1)

        back.archiveIdleToday(now: now, after: day)
        XCTAssertEqual(names(), ["pin", "recent", "unknown", "selected"])
        let pin = try XCTUnwrap(back.tabs.first)
        pin.kind = .today
        back.archiveIdleToday(now: now, after: day)
        XCTAssertTrue(back.tabs.contains { $0 === pin }, "an unpinned row is not archived for its time as a pin")

        // A Space not opened since had no tabs for the sweep to find: they go as it opens.
        var cold = ProfileManager.shared.createSpace(name: "Cold", in: quit.profileID)
        cold.tabURLs = ["left", "read"].map { URL(string: "https://example.test/\($0)")! }
        XCTAssertTrue(ProfileManager.shared.updateSpace(cold))
        XCTAssertTrue(Suspension.SpaceState.save([
            "https://example.test/left": Parked(title: "Left", lastUsed: now.addingTimeInterval(-60 * day)),
            "https://example.test/read": Parked(title: "Read", lastUsed: now)
        ], space: cold.id, profileID: quit.profileID, in: Store.directory))
        Spaces.rememberTab("https://example.test/read", in: cold.id)
        back.switchTo(space: cold)
        XCTAssertEqual(names(), ["read"])
    }

    /// A Today tab on the page a pinned row stands for is a tab of its own.
    func testATodayTabOnAPinnedPageComesBackWithItsSpace() throws {
        TestEnvironment.prepare()
        let profile = ProfileManager.shared.create(name: "Templates test \(UUID())")
        let both = URL(string: "https://example.test/both")!, other = URL(string: "https://example.test/other")!
        let space = Space(name: "Source", profileID: profile.id, tabURLs: [both, other], pinnedTabURLs: [both])
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile.id))
        let store = TabStore(profileID: profile.id, space: space)
        defer {
            let owned = store.everyTab
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(owned)
            _ = ProfileManager.shared.delete(profile.id)
        }
        XCTAssertEqual(store.tabs.filter { $0.kind == .pinned }.map(\.currentURL), [both])
        XCTAssertEqual(store.tabs.filter { $0.kind == .today }.map(\.currentURL), [both, other])
    }

    /// Only the Space on screen has its splits in the session file; the others keep their own.
    func testASplitComesBackWithItsSpaceFromDisk() throws {
        let store = store()
        let tabs = (0..<3).map { index in
            let tab = store.newBlankTab(focus: false)
            tab.park(url: URL(string: "https://example.test/\(index)")!, Parked(title: "Page"))
            return tab
        }
        store.splits = [try XCTUnwrap(Split(tabs: [tabs[0].id, tabs[2].id], vertical: true))]
        store.current = tabs[0].id
        let home = try XCTUnwrap(store.currentSpace)
        let other = ProfileManager.shared.createSpace(name: "Other", in: store.profileID)
        store.switchTo(space: other)
        store.dropStashes()             // as after a relaunch
        XCTAssertEqual(store.splits, [])
        let saved = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == home.id })
        let sliding = SpacePreviewList(space: saved, liveTabs: nil)
        XCTAssertEqual(sliding.savedPanes.values.map(\.count), [2])
        store.switchTo(space: saved)
        XCTAssertEqual(sliding.rows.today.count, 2, "one row for the split while it slides in, as when it has landed")
        let split = try XCTUnwrap(store.splits.first)
        XCTAssertTrue(split.vertical)
        XCTAssertEqual(split.tabs.compactMap { id in
            store.tabs.first { $0.id == id }?.currentURL?.lastPathComponent
        }, ["0", "2"])
    }

    /// What is on screen is in use until it is left, however long ago it was selected.
    func testIdleClockStartsWhenATabIsLeftNotWhenItWasSelected() throws {
        let store = store()
        let old = Date.now.addingTimeInterval(-86_400)
        let tabs = (0..<4).map { index in
            let tab = store.newBlankTab(focus: false)
            tab.park(url: URL(string: "https://example.test/\(index)")!, Parked(title: "Page"))
            return tab
        }
        store.splits = [try XCTUnwrap(Split(tabs: [tabs[0].id, tabs[1].id]))]
        store.current = tabs[0].id
        func age() -> [Bool] { tabs.map { $0.lastUsed.timeIntervalSince(old) > 80_000 } }

        tabs.forEach { $0.lastActive = old }
        XCTAssertTrue(store.saveCurrentSpace())
        XCTAssertEqual(age(), [true, true, false, false], "written down as in use: both panes, nothing else")
        XCTAssertTrue(tabs.allSatisfy { $0.lastActive == old }, "a save is not a visit: ⌃⇥ keeps its order")
        tabs.forEach { $0.lastQuiet = .distantPast }
        store.current = tabs[2].id
        XCTAssertEqual(age(), [true, true, true, false], "both panes of the split just left")

        // Sent to another Space: its clock starts there, not at its last visit here.
        let other = ProfileManager.shared.createSpace(name: "Other", in: store.profileID)
        Spaces.move(tabs[3].id, to: other.id, as: .today, from: store)
        let sent = Suspension.SpaceState.load(space: other.id, profileID: store.profileID, in: Store.directory)
        XCTAssertGreaterThan(sent["https://example.test/3"]?.lastUsed ?? old, old.addingTimeInterval(80_000))

        // One address twice: the later clock, whichever row comes last.
        var parked: [String: Parked] = [:]
        parked.file(("page", Parked(title: "Upper", lastUsed: .now)))
        parked.file(("page", Parked(title: "Lower", lastUsed: old)))
        XCTAssertEqual(parked["page"]?.title, "Lower")
        XCTAssertGreaterThan(parked["page"]?.lastUsed ?? old, old)
    }

    /// Heard until ten at night in a Space left at nine in the morning: the hours it played are
    /// not idle ones after a relaunch either.
    func testATabStillPlayingInASpaceLeftBehindKeepsItsClockOnDisk() throws {
        let store = store()
        let left = try XCTUnwrap(store.currentSpaceID)
        let tab = store.newBlankTab(focus: false)
        tab.park(url: URL(string: "https://example.test/radio")!, Parked(title: "Radio"))
        let old = Date.now.addingTimeInterval(-21_600)     // six hours: twelve would archive it here
        tab.lastActive = old
        store.switchTo(space: ProfileManager.shared.createSpace(name: "Other", in: store.profileID))
        func saved() -> Date? {
            Suspension.SpaceState.load(space: left, profileID: store.profileID, in: Store.directory)["https://example.test/radio"]?.lastUsed
        }
        store.stashes[left]?.saved = old.addingTimeInterval(60)
        store.saveStashesInUse()
        XCTAssertEqual(try XCTUnwrap(saved()).timeIntervalSince(old), 0, accuracy: 1, "nothing has been used since")
        tab.lastQuiet = .now            // the music stopped just now
        store.saveStashesInUse()
        XCTAssertGreaterThan(try XCTUnwrap(saved()), old.addingTimeInterval(20_000))
        XCTAssertTrue(store.stashes[left]?.tabs.contains { $0 === tab } == true)
    }

    /// Move to Space takes the page itself where the Space is alive, and the pages there stay:
    /// a form half written on either side is still there.
    func testATabMovedToASpaceStillOpenTakesItsPageAndLeavesTheOthersAlone() throws {
        let store = store()
        let first = try XCTUnwrap(store.currentSpace)
        let second = ProfileManager.shared.createSpace(name: "Second", in: store.profileID)
        func page(_ name: String, in owner: TabStore) -> Tab {
            let tab = owner.newBlankTab(focus: false)
            tab.park(url: URL(string: "https://example.test/\(name)")!, Parked(title: name))
            return tab
        }
        store.switchTo(space: second)
        let there = page("there", in: store)
        store.switchTo(space: first)
        let moved = page("moved", in: store), pinned = page("pinned", in: store), stays = page("stays", in: store)
        store.current = moved.id
        XCTAssertEqual(store.reloading([moved.id, pinned.id], movedTo: second.id, as: .today), [], "nothing to ask them")
        XCTAssertEqual(store.reloading([moved.id], movedTo: ProfileManager.shared.createSpace(name: "Third", in: store.profileID).id, as: .today),
                       [moved.id], "never opened: it loads there")

        Spaces.move(moved.id, to: second.id, as: .today, from: store)
        Spaces.move(pinned.id, to: second.id, as: .pinned, from: store)
        XCTAssertEqual(store.tabs.map(\.id), [stays.id])
        XCTAssertEqual(store.current, stays.id)
        let saved = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == second.id })
        XCTAssertEqual(saved.tabURLs.map(\.lastPathComponent), ["there", "moved"])
        XCTAssertEqual(saved.pinnedTabURLs?.map(\.lastPathComponent), ["pinned"])
        store.switchTo(space: second)
        XCTAssertTrue(store.tabs.elementsEqual([pinned, there, moved], by: ===), "the same pages, none loaded again")
        XCTAssertEqual(pinned.kind, .pinned)

        // On another window's screen it arrives there, and both windows have the one page.
        let other = TabStore(profileID: store.profileID, space: first, session: [])
        addTeardownBlock { @MainActor in
            other.dropStashes()
            TabStore.all.removeAll { $0 === other }
        }
        XCTAssertTrue(other.tabs.contains { $0 === stays })
        Spaces.move(there.id, to: first.id, as: .today, from: store)
        XCTAssertTrue(other.tabs.last === there)
        XCTAssertFalse(store.tabs.contains { $0 === there })
        store.switchTo(space: first)
        XCTAssertTrue(store.tabs.elementsEqual([stays, there], by: ===))
    }

    /// A Space edited from elsewhere while a window keeps it, by the Library or another Mac,
    /// comes back as edited, around the pages still open in it.
    func testAHiddenSpaceEditedElsewhereKeepsThePagesItStillHas() throws {
        let store = store()
        let first = try XCTUnwrap(store.currentSpace)
        let second = ProfileManager.shared.createSpace(name: "Second", in: store.profileID)
        let tabs = ["pin", "gone", "left", "right"].map { name -> Tab in
            let tab = store.newBlankTab(focus: false)
            tab.park(url: URL(string: "https://example.test/\(name)")!, Parked(title: name))
            if name == "pin" { store.move(tab.id, to: .pinned) }
            return tab
        }
        store.splits = [try XCTUnwrap(Split(tabs: [tabs[2].id, tabs[3].id]))]
        store.switchTo(space: second)
        var edited = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == first.id })
        edited.tabURLs = ["left", "new", "right"].map { URL(string: "https://example.test/\($0)")! }
        XCTAssertTrue(ProfileManager.shared.updateSpace(edited))
        store.switchTo(space: edited)
        XCTAssertEqual(store.tabs.map { $0.currentURL?.lastPathComponent }, ["pin", "left", "new", "right"])
        XCTAssertTrue(store.tabs[0] === tabs[0] && store.tabs[1] === tabs[2] && store.tabs[3] === tabs[3])
        XCTAssertEqual(store.splits.map(\.tabs), [[tabs[2].id, tabs[3].id]])
        XCTAssertFalse(TabStore.all.flatMap(\.everyTab).contains { $0 === tabs[1] })
    }

    /// The video being watched is asked to pop out, as it is when only the tab changes: every
    /// pane of a split, and nothing that was not on screen.
    func testLeavingASpaceAsksTheVideoOnScreenToPopOut() throws {
        let store = store()
        let other = ProfileManager.shared.createSpace(name: "Other", in: store.profileID)
        let tabs = (0..<3).map { _ in store.newBlankTab(focus: false) }
        tabs.forEach { _ = $0.web }
        store.splits = [try XCTUnwrap(Split(tabs: [tabs[0].id, tabs[1].id]))]
        store.current = tabs[0].id
        MediaState.shared.asking = []
        store.switchTo(space: other)
        XCTAssertEqual(MediaState.shared.asking, PictureInPicture.autoEnabled ? [tabs[0].id, tabs[1].id] : [])
    }

    func testMovingTabsIntoAndOutOfColdTemplateSpaceKeepsDetailedLayout() throws {
        let source = store(), copy = try coldCopy(in: source)
        let incoming = source.newBlankTab(focus: false)
        incoming.park(url: URL(string: "https://example.test/incoming")!, Parked(title: "Incoming"))
        Spaces.move(incoming.id, to: copy.id, as: .today, from: source)
        var saved = try XCTUnwrap(source.spaces.first { $0.id == copy.id })
        XCTAssertTrue(try XCTUnwrap(saved.layout).matches(saved))
        XCTAssertEqual(saved.layout?.tabs.prefix(3).map(\.customName), ["Alpha", "Beta", "Free"])
        XCTAssertEqual(saved.layout?.splits, copy.layout?.splits)
        let destination = ProfileManager.shared.createSpace(name: "Destination", in: source.profileID)
        Library.move(URL(string: "https://example.test/free")!, from: copy.id, to: destination.id,
                          pinned: false, profile: source.profileID)
        saved = try XCTUnwrap(source.spaces.first { $0.id == copy.id })
        XCTAssertTrue(try XCTUnwrap(saved.layout).matches(saved))
        XCTAssertEqual(saved.layout?.tabs.compactMap(\.customName), ["Alpha", "Beta"])
        source.switchTo(space: saved)
        XCTAssertEqual(source.splits.first?.weights, [0.25, 0.75])
        XCTAssertEqual(source.todayShape.entries.compactMap { $0.folder?.name }, ["Saved folder"])
    }

    func testOrganizerOfColdTemplateSpaceKeepsNamesSplitsFoldersAndUndo() throws {
        let source = store(), copy = try coldCopy(in: source)
        let model = TabOrganization(store: source)
        let rows = model.rows.filter { $0.spaceID == copy.id }
        XCTAssertEqual(rows.map(\.title), ["Alpha", "Beta", "Free"])
        XCTAssertEqual(rows.map(\.canChange), [false, false, true])
        model.selection = [try XCTUnwrap(rows.last).id]
        XCTAssertTrue(model.archiveSelected())
        let after = try XCTUnwrap(source.spaces.first { $0.id == copy.id })
        XCTAssertTrue(try XCTUnwrap(after.layout).matches(after))
        XCTAssertEqual(after.layout?.tabs.map(\.customName), ["Alpha", "Beta"])
        XCTAssertEqual(after.layout?.splits, copy.layout?.splits)
        XCTAssertTrue(model.undo())
        let restored = try XCTUnwrap(source.spaces.first { $0.id == copy.id })
        XCTAssertEqual(restored.layout?.tabs, copy.layout?.tabs)
        XCTAssertEqual(restored.layout?.today, copy.layout?.today)
        XCTAssertEqual(restored.layout?.splits, copy.layout?.splits)
    }

    func testColdTemplateLockedShapeIsAvailableToExistingLibraryReaders() throws {
        let source = store(), copy = try coldCopy(in: source, locked: true)
        let page = try XCTUnwrap(copy.layout?.tabs.last)
        let shape = try XCTUnwrap(TabStore.savedShape(.today, space: copy.id, profileID: source.profileID))
        XCTAssertFalse(shape.lockedFolders(for: page.savedURL.absoluteString, unlocked: []).isEmpty)
        XCTAssertFalse(TabOrganization(store: source).rows.contains { $0.spaceID == copy.id })
    }

    func testPublicDuplicateCannotMoveLockedCopyThroughURLAddressedLibrary() throws {
        let source = store()
        var copy = try coldCopy(in: source, locked: true)
        var layout = try XCTUnwrap(copy.layout)
        let first = layout.today.entries.remove(at: 1)
        layout.today.entries.insert(.init(row: first.row), at: 0)
        copy.layout = layout
        XCTAssertTrue(ProfileManager.shared.updateSpace(copy))
        let duplicate = layout.tabs[0].savedURL
        let shape = try XCTUnwrap(TabStore.savedShape(.today, space: copy.id, profileID: source.profileID))
        XCTAssertFalse(shape.lockedFolders(for: duplicate.absoluteString, unlocked: []).isEmpty)
        let target = ProfileManager.shared.createSpace(name: "Target", in: source.profileID)
        Library.move(duplicate, from: copy.id, to: target.id, pinned: false, profile: source.profileID)
        XCTAssertEqual(source.spaces.first { $0.id == copy.id }?.layout, layout)
        XCTAssertEqual(source.spaces.first { $0.id == target.id }?.tabURLs, [])
        XCTAssertEqual(TabOrganization(store: source).rows.filter { $0.spaceID == copy.id }.map(\.title), ["Alpha"])
    }

    func testRecreatedSpaceLoadsDuplicatePagesWithIndependentNamesAndNoPageState() throws {
        let source = store()
        let tabs = (0..<2).map { _ in source.newBlankTab(focus: false) }
        for tab in tabs { tab.park(url: URL(string: "https://example.test/same")!, Parked(title: "Raw")) }
        tabs[0].workspaceName = "One"; tabs[1].workspaceName = "Two"
        let folder = Folder(name: "Writing")
        source.todayShape = Pins(entries: [.init(row: .folder(folder))] + tabs.map {
            .init(row: .tab($0.id.uuidString), parent: folder.id)
        })
        source.splits = [try XCTUnwrap(Split(tabs: tabs.map(\.id), vertical: true)).resized(divider: 0, from: [0.5, 0.5], by: -0.2)]
        let snapshot = try source.workspaceLayout().forTemplate(unlocked: [])
        let library = WorkspaceTemplates(manager: .shared)
        let saved = try library.save(name: "Writing", space: try XCTUnwrap(source.currentSpace), layout: snapshot, unlocked: [])
        let created = try library.create(saved.id, profile: source.profileID, name: "Copy", unlocked: [])
        let target = TabStore(profileID: source.profileID, space: created)
        defer {
            let owned = target.everyTab; target.dropStashes()
            TabStore.all.removeAll { $0 === target }; SharedTabs.release(owned)
        }
        XCTAssertEqual(target.tabs.map { TidyTitles.title(for: $0) }, ["One", "Two"])
        XCTAssertEqual(target.tabs.count, 2)
        XCTAssertEqual(target.todayShape.entries.compactMap { $0.folder?.name }, ["Writing"])
        XCTAssertEqual(target.splits.first?.vertical, true)
        XCTAssertEqual(target.splits.first?.weights, [0.3, 0.7])
        XCTAssertNil(target.tabs[1].existingWeb, "Only the selected page should load")
        XCTAssertFalse(target.tabs[0].canGoBack, "A copy has no inherited navigation history")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("interactionState"))
        TidyTitles.rename(target.tabs[0], to: "Edited")
        XCTAssertEqual(TidyTitles.title(for: tabs[0]), "One")
        XCTAssertTrue(target.saveCurrentSpace())
        let persisted = try XCTUnwrap(ProfileManager.shared.spaces(for: source.profileID).first { $0.id == created.id }?.layout)
        XCTAssertEqual(persisted.tabs.first?.customName, "Edited")
    }

    func testSessionAndColdSpaceSwitchKeepRowNamesNestedFoldersAndDividerWeights() throws {
        let source = store()
        let pages = (0..<2).map { _ in source.newBlankTab(focus: false) }
        for page in pages { page.park(url: URL(string: "https://example.test/repeated")!, Parked(title: "Page")) }
        pages[0].workspaceName = "Alpha"; pages[1].workspaceName = "Beta"
        let folder = Folder(name: "Nested")
        source.todayShape = Pins(entries: [.init(row: .folder(folder))] + pages.map { .init(row: .tab($0.id.uuidString), parent: folder.id) })
        source.splits = [try XCTUnwrap(Split(tabs: pages.map(\.id))).withWeights([0.25, 0.75])]
        let library = WorkspaceTemplates(manager: .shared)
        let template = try library.save(name: "Session", space: try XCTUnwrap(source.currentSpace), layout: source.workspaceLayout(), unlocked: [])
        let copy = try library.create(template.id, profile: source.profileID, name: "Copy", unlocked: [])
        let target = TabStore(profileID: source.profileID, space: copy)
        defer { let owned = target.everyTab; target.dropStashes(); TabStore.all.removeAll { $0 === target }; SharedTabs.release(owned) }
        let other = ProfileManager.shared.createSpace(name: "Other", in: source.profileID)
        target.switchTo(space: other)
        target.drop(stash: copy.id)
        target.switchTo(space: copy)
        XCTAssertEqual(target.tabs.map { TidyTitles.title(for: $0) }, ["Alpha", "Beta"])
        XCTAssertEqual(target.splits.first?.weights, [0.25, 0.75])
        XCTAssertEqual(target.todayShape.entries.compactMap { $0.folder?.name }, ["Nested"])
        XCTAssertTrue(Session.save())
        let bytes = try Data(contentsOf: ProfileManager.sessionURL(for: source.profileID, in: Store.directory))
        let index = try XCTUnwrap(Session.decodeSpaces(bytes).firstIndex { $0 == copy.id })
        let entries = Session.decode(bytes)[index]
        XCTAssertEqual(entries.map(\.customName), ["Alpha", "Beta"])
        let saved = try XCTUnwrap(ProfileManager.shared.spaces(for: source.profileID).first { $0.id == copy.id })
        let old = target.tabs
        TabStore.all.removeAll { $0 === target }; SharedTabs.release(old)
        let restored = TabStore(profileID: source.profileID, space: saved, session: entries)
        defer { let owned = restored.tabs; TabStore.all.removeAll { $0 === restored }; SharedTabs.release(owned) }
        restored.applySplits(Session.decodeSplits(bytes)[index])
        XCTAssertEqual(restored.tabs.map { TidyTitles.title(for: $0) }, ["Alpha", "Beta"])
        XCTAssertEqual(restored.todayShape.entries.compactMap { $0.folder?.name }, ["Nested"])
        XCTAssertEqual(restored.splits.first?.weights, [0.25, 0.75])
    }

    func testLockedTemplateCreationRetainsProtectionWithFreshFolderIdentity() throws {
        let source = store()
        let tab = source.newBlankTab(focus: false)
        tab.park(url: URL(string: "https://example.test/protected")!, Parked(title: "Protected"))
        var folder = Folder(name: "Private"); folder.requiresAuthentication = true
        source.todayShape = Pins(entries: [.init(row: .folder(folder)), .init(row: .tab(tab.id.uuidString), parent: folder.id)])
        let library = WorkspaceTemplates(manager: .shared)
        XCTAssertThrowsError(try library.save(name: "Locked", space: try XCTUnwrap(source.currentSpace), layout: source.workspaceLayout(), unlocked: []))
        let saved = try library.save(name: "Locked", space: try XCTUnwrap(source.currentSpace), layout: source.workspaceLayout(), unlocked: [folder.id])
        XCTAssertThrowsError(try library.create(saved.id, profile: source.profileID, name: "Copy", unlocked: []))
        let created = try library.create(saved.id, profile: source.profileID, name: "Copy", unlocked: [folder.id])
        let target = TabStore(profileID: source.profileID, space: created)
        defer { let owned = target.tabs; TabStore.all.removeAll { $0 === target }; SharedTabs.release(owned) }
        XCTAssertNotEqual(target.todayShape.entries.first?.folder?.id, folder.id)
        XCTAssertTrue(target.isTabLocked(try XCTUnwrap(target.tabs.first?.id)))
        XCTAssertNil(target.tabs.first?.existingWeb)
    }
}
