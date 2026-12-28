import AppKit
import Combine
import QuartzCore
import SwiftUI
import XCTest
@testable import vane
@testable import VaneSpaceTools

private typealias Tab = vane.Tab   // not SwiftUI.Tab

@MainActor final class SidebarHousekeepingTests: XCTestCase {
    private func fixture(count: Int = 12, isPrivate: Bool = false, spaceID: UUID? = nil) -> (TabStore, [Tab]) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = UUID()
        let space = spaceID.map { Space(id: $0, name: "Housekeeping", profileID: profile) }
        let store = TabStore(isPrivate: isPrivate, profileID: profile, space: space, session: [])
        store.sharingReady = false
        let tabs = (0..<count).map { index -> Tab in
            let tab = Tab(isPrivate: isPrivate, profileID: store.profileID)
            tab.park(url: URL(string: "https://example.test/page/\(index)")!,
                     Parked(title: "Housekeeping page \(index)"))
            return tab
        }
        store.tabs = tabs
        store.syncShapes()
        store.current = nil
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            tabs.forEach { $0.tearDown() }
            SharedTabs.release(tabs)
            Archive.shared(for: store.profileID).clear()
            Store.forget(store.profileID)
            while ClosedTabs.pop() != nil {}
        }
        return (store, tabs)
    }

    func testClearKeepsPinsFavouritesAndLockedTodayTabs() {
        let (store, tabs) = fixture(count: 8)
        tabs[0].kind = .favourite
        tabs[1].kind = .pinned
        store.syncShapes()
        var folder = Folder(name: "Protected Today")
        folder.requiresAuthentication = true
        store.todayShape = Pins(entries: [.init(row: .folder(folder)),
            .init(row: .tab(tabs[2].id.uuidString), parent: folder.id)]
            + tabs.dropFirst(3).map { .init(row: .tab($0.id.uuidString)) })
        store.archiveToday(tabs.map(\.id) + [tabs[3].id, UUID()])
        XCTAssertEqual(store.tabs.map(\.id), Array(tabs.prefix(3)).map(\.id))
        XCTAssertNotNil(store.todayShape.folder(folder.id))
        XCTAssertEqual(Archive.shared(for: store.profileID).entries.count, 5)
        XCTAssertTrue(tabs.prefix(3).allSatisfy { !$0.tornDown })
        XCTAssertTrue(tabs.dropFirst(3).allSatisfy(\.tornDown))
    }

    func testArchiveTabsBelowFollowsTheDrawnRows() throws {
        let (store, tabs) = fixture(count: 4)
        // [0|3] draws one row, at the top; 1 and 2 are under it.
        store.addPane(tabs[3].id, beside: tabs[0].id)
        XCTAssertEqual(store.todayBelow(tabs[1].id).map(\.id), [tabs[2].id], "a pane drawn above is not below")
        XCTAssertEqual(store.todayBelow(tabs[0].id).map(\.id), [tabs[1].id, tabs[2].id])
        XCTAssertEqual(store.todayBelow(tabs[3].id).map(\.id), [tabs[1].id, tabs[2].id])
    }

    func testAPaneTakenOutOfASplitCountsAsJustSeen() {
        let (store, tabs) = fixture(count: 2)
        store.current = tabs[0].id
        store.addPane(tabs[1].id, beside: tabs[0].id)
        tabs[0].lastActive = .distantPast   // on screen beside the pane in use for hours
        store.dropPane(tabs[0].id)
        XCTAssertGreaterThan(tabs[0].lastActive, .distantPast)
    }

    func testASplitIsSavedWithThePageItsPinComesBackOn() throws {
        let (store, tabs) = fixture(count: 2)
        let pages = try tabs.map { try XCTUnwrap($0.currentURL).absoluteString }
        store.move(tabs[0].id, to: .pinned)
        tabs[0].park(url: URL(string: "about:blank")!, Parked())
        store.splits = [try XCTUnwrap(Split(tabs: tabs.map(\.id)))]
        XCTAssertEqual(store.savedSplits.first?.urls, pages)
    }

    func testATabFromAnotherWindowIsNotAPane() {
        let (store, tabs) = fixture(count: 2)
        store.current = tabs[0].id
        store.addPane(UUID(), beside: tabs[0].id)
        XCTAssertTrue(store.splits.isEmpty)
        XCTAssertEqual(store.current, tabs[0].id)
    }

    func testATabWithNothingOnScreenToJoinIsShown() {
        let (store, tabs) = fixture(count: 2)
        store.addPane(tabs[1].id)
        XCTAssertEqual(store.current, tabs[1].id)
        XCTAssertTrue(store.splits.isEmpty)
    }

    func testNextTabFromAnEmptyPageAndNoPrivateFavourites() {
        let (store, tabs) = fixture(count: 3)
        store.cycle(1)
        XCTAssertEqual(store.current, tabs[0].id)
        store.current = nil
        store.cycle(-1)
        XCTAssertEqual(store.current, tabs[2].id)
        let (hidden, pages) = fixture(count: 1, isPrivate: true)
        hidden.move(pages[0].id, to: .favourite)
        XCTAssertEqual(pages[0].kind, .today, "a private window saves nothing, Favourites least of all")
    }

    func testAFolderTooDeepToMoveLeavesTheTargetFolded() throws {
        let (store, _) = fixture(count: 0)
        var chain: [Folder] = (0...Pins.maxDepth).map { Folder(name: "\($0)") }
        chain[Pins.maxDepth].collapsed = true
        let lone = Folder(name: "Lone")
        store.pins = Pins(entries: chain.enumerated().map { index, folder in
            .init(row: .folder(folder), parent: index == 0 ? nil : chain[index - 1].id)
        } + [.init(row: .folder(lone))])
        store.move(folder: lone.id, into: chain[Pins.maxDepth].id)
        XCTAssertNil(store.pins.folder(holding: lone.id.uuidString))
        XCTAssertEqual(store.pins.folder(chain[Pins.maxDepth].id)?.collapsed, true)
        store.move(folder: lone.id, into: chain[0].id)
        XCTAssertEqual(store.pins.folder(holding: lone.id.uuidString)?.id, chain[0].id)
    }

    func testAnEmptyPinnedFolderIsNotLostToToday() throws {
        let (store, tabs) = fixture(count: 2)
        let folder = try XCTUnwrap(store.newFolder())
        XCTAssertFalse(store.canDrag(folder: folder.id, into: \.todayShape))
        store.move(folder: folder.id, to: \.todayShape)
        XCTAssertNotNil(store.pins.folder(folder.id), "Today keeps no empty folder, so it stays where it is")
        store.move(tabs[0].id, into: folder.id)
        store.move(folder: folder.id, to: \.todayShape)
        XCTAssertEqual(store.todayShape.tabs(in: folder.id), [tabs[0].id.uuidString])
        XCTAssertNil(store.pins.folder(folder.id))
    }

    func testAWindowClosedUnderAnOpenSearchBarFreesItsStore() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        weak var released: TabStore?
        try await {
            let store = TabStore(profileID: UUID(), session: [])
            released = store
            for index in 0..<4 {
                store.newBlankTab(focus: index == 0).park(url: URL(string: "https://example.test/\(index)")!, Parked(title: "Page \(index)"))
            }
            store.palette = .newTab
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                                  backing: .buffered, defer: true)   // never ordered in
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PaletteView(mode: .newTab) {}
                .environmentObject(store).environmentObject(ProfileManager.shared))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(500))   // the rows arrive
            let pages = store.everyTab
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(pages, excluding: store)
            window.contentView = nil
            Store.forget(store.profileID)
        }()
        for _ in 0..<500 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(released)
    }

    func testReopenClosedTabStaysInItsProfile() {
        TestEnvironment.prepare()
        while ClosedTabs.pop() != nil {}
        defer { while ClosedTabs.pop() != nil {} }
        let work = UUID(), personal = UUID()
        func close(_ path: String, in profile: UUID) {
            let tab = Tab(url: nil, isPrivate: false, profileID: profile)
            tab.restore(url: URL(string: "https://closed.test/" + path)!, home: nil, parked: Parked())
            ClosedTabs.push(tab)
            tab.tearDown()
        }
        close("work", in: work); close("personal", in: personal)
        XCTAssertEqual(ClosedTabs.pop(profileID: work)?.url.lastPathComponent, "work",
                       "a page closed in Work does not come back in Personal")
        XCTAssertNil(ClosedTabs.pop(profileID: work))
        let before = Date.now
        ClosedTabs.forget(profileID: personal, since: before.addingTimeInterval(1))
        close("later", in: personal)
        ClosedTabs.forget(profileID: personal, since: before)
        XCTAssertEqual(ClosedTabs.stack.map(\.url.lastPathComponent), ["personal"], "clearing the last hour forgets what closed in it")
        ClosedTabs.forget(profileID: personal)
        XCTAssertNil(ClosedTabs.pop(), "clearing all history forgets the profile's closed pages")
    }

    func testClearPrivateTabsLeavesNoArchiveOrReopenEntry() {
        let (store, tabs) = fixture(isPrivate: true)
        store.archiveToday(tabs.map(\.id))
        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertTrue(Archive.shared(for: store.profileID).entries.isEmpty)
        XCTAssertNil(ClosedTabs.pop())
    }

    func testAutoArchiveBatchesVisibleAndStashedPagesWithoutLosingOwnershipOrProtection() {
        let (store, tabs) = fixture(count: 9, spaceID: UUID())
        let oldAfter = Prefs.archiveAfter
        Prefs.archiveAfter = 3600
        defer { Prefs.archiveAfter = oldAfter }
        let now = Date.now
        tabs.forEach { $0.lastActive = now.addingTimeInterval(-7200) }
        tabs[3].kind = .pinned
        tabs[4].lastQuiet = now
        tabs[8].kind = .pinned
        store.tabs = Array(tabs.prefix(5))
        store.syncShapes()
        store.current = tabs[2].id
        let hidden = UUID()
        var protected = Folder(name: "Locked hidden pages")
        protected.requiresAuthentication = true
        store.stashes[hidden] = Stash(tabs: Array(tabs.suffix(4)), pins: Pins(),
            todayShape: Pins(entries: [
                .init(row: .tab(tabs[5].id.uuidString)),
                .init(row: .tab(tabs[6].id.uuidString)),
                .init(row: .folder(protected)),
                .init(row: .tab(tabs[7].id.uuidString), parent: protected.id)
            ]), splits: [Split(tabs: [tabs[5].id, tabs[6].id, tabs[7].id])!],
            current: tabs[5].id, fingerprint: nil)
        let archive = Archive.shared(for: store.profileID)
        var archives = 0, outlines: [[UUID]] = []
        let subscriptions = [
            archive.$entries.dropFirst().sink { _ in archives += 1 },
            store.sidebarObservation.objectWillChange.sink { outlines.append(store.tabs.map(\.id)) }
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        Archive.sweep(now: now)

        XCTAssertEqual(archives, 1, "One sweep must encode and publish this profile's removals together")
        XCTAssertEqual(outlines, [Array(tabs[2...4]).map(\.id)])
        XCTAssertEqual(archive.entries.map(\.url), [6, 5, 1, 0].map { "https://example.test/page/\($0)" })
        XCTAssertEqual(archive.entries.map(\.space), [hidden, hidden, store.currentSpaceID, store.currentSpaceID])
        XCTAssertEqual(store.current, tabs[2].id)
        XCTAssertEqual(store.stashes[hidden]?.tabs.map(\.id), [tabs[7].id, tabs[8].id])
        XCTAssertNil(store.stashes[hidden]?.current)
        XCTAssertTrue(store.stashes[hidden]?.splits.isEmpty == true)
        XCTAssertNotNil(store.stashes[hidden]?.todayShape.folder(protected.id))
        XCTAssertTrue([0, 1, 5, 6].allSatisfy { tabs[$0].tornDown })
        XCTAssertTrue([2, 3, 4, 7, 8].allSatisfy { !tabs[$0].tornDown })
        var reopened: [String] = []
        while let entry = ClosedTabs.pop() { reopened.append(entry.url.absoluteString) }
        XCTAssertEqual(reopened, ["https://example.test/page/1", "https://example.test/page/0"],
                       "Hidden Space retirement must retain its existing no-Reopen behavior")
    }

    func testAutoArchiveLeavesEveryPaneOnScreenInAnyWindow() {
        let (store, tabs) = fixture(count: 5, spaceID: UUID())
        let oldAfter = Prefs.archiveAfter
        Prefs.archiveAfter = 3600
        defer { Prefs.archiveAfter = oldAfter }
        store.splits = [Split(tabs: [tabs[0].id, tabs[1].id])!]
        store.current = tabs[0].id
        let peer = TabStore(profileID: store.profileID,
            space: Space(id: store.currentSpaceID!, name: "Peer", profileID: store.profileID), session: [])
        peer.sharingReady = false
        peer.tabs = tabs
        peer.syncShapes()
        peer.current = tabs[2].id
        addTeardownBlock { @MainActor in peer.dropStashes(); TabStore.all.removeAll { $0 === peer } }
        let now = Date.now
        tabs.forEach { $0.lastActive = now.addingTimeInterval(-7200) }

        Archive.sweep(now: now)

        XCTAssertEqual(store.tabs.map(\.id), Array(tabs.prefix(3)).map(\.id),
                       "the unfocused pane and the other window's page are being read")
    }

    func testTickingASplitRowActsOnEveryPane() {
        let (store, tabs) = fixture(count: 5, spaceID: UUID())
        store.splits = [Split(tabs: [tabs[1].id, tabs[2].id])!]
        store.current = tabs[4].id
        store.clickPane(tabs[2].id, command: true, shift: false)
        XCTAssertEqual(store.selection.ids, [tabs[1].id, tabs[4].id], "a command-click on either pane ticks the row")
        store.moveSelection(to: .pinned)
        XCTAssertEqual(Set(store.tabs.filter { $0.kind == .pinned }.map(\.id)), [tabs[1].id, tabs[2].id, tabs[4].id])

        store.clickPane(tabs[2].id, command: false, shift: false)
        XCTAssertTrue(store.selection.isEmpty, "a plain click ends the selection, as on any row")
        XCTAssertEqual(store.current, tabs[2].id)

        store.clickPane(tabs[1].id, command: false, shift: true)
        XCTAssertFalse(store.selection.isEmpty)
        store.selection.clear()
        store.current = tabs[0].id
        store.clickPane(tabs[2].id, command: true, shift: false)
        XCTAssertEqual(store.selectedPages.map(\.id), [tabs[1].id, tabs[2].id])
    }

    func testRowsInAFoldedTodayFolderAreNeverSelected() throws {
        let (store, tabs) = fixture(count: 4)
        let folder = try XCTUnwrap(store.newFolder(from: tabs[1].id, in: \.todayShape))
        store.move(tabs[2].id, into: folder.id, in: \.todayShape)
        store.current = tabs[0].id
        store.selectAllTabs()
        XCTAssertEqual(store.selectedTabs.map(\.id), tabs.map(\.id))
        store.toggleFolder(folder.id, in: \.todayShape)
        XCTAssertEqual(store.selection.ids, [tabs[0].id, tabs[3].id], "folding takes its rows out")
        store.selection.clear()
        store.extendSelection(to: tabs[3].id)
        XCTAssertEqual(store.selectedPages.map(\.id), [tabs[0].id, tabs[3].id], "a range over it skips what it hides")
    }

    func testAutoArchiveBatchesSharedPagesBeforeChoosingPeerSplitSurvivor() {
        let (store, tabs) = fixture(count: 4, spaceID: UUID())
        let now = Date.now
        tabs[3].kind = .pinned
        store.syncShapes()
        let peer = TabStore(profileID: store.profileID,
            space: Space(id: store.currentSpaceID!, name: "Peer", profileID: store.profileID), session: [])
        peer.sharingReady = false
        peer.tabs = tabs
        peer.syncShapes()
        peer.splits = [Split(tabs: [tabs[0].id, tabs[1].id, tabs[3].id])!]
        peer.current = tabs[0].id
        tabs[0].park(url: URL(string: "https://example.test/page/0")!, Parked(title: "Shared page"))
        tabs[0].lastActive = now.addingTimeInterval(-7200)
        addTeardownBlock { @MainActor in
            peer.dropStashes()
            TabStore.all.removeAll { $0 === peer }
        }
        var selected: [UUID?] = [], outlines: [[UUID]] = [], archives = 0
        let subscriptions = [
            peer.$current.dropFirst().sink { selected.append($0) },
            peer.sidebarObservation.objectWillChange.sink { outlines.append(peer.tabs.map(\.id)) },
            Archive.shared(for: store.profileID).$entries.dropFirst().sink { _ in archives += 1 }
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        store.archiveToday(tabs.map(\.id))

        XCTAssertEqual(archives, 1, "Shared identities must be persisted only once")
        XCTAssertEqual(outlines, [[tabs[3].id]])
        XCTAssertEqual(selected, [tabs[3].id], "A peer must select its surviving split pane without visiting doomed neighbours")
        XCTAssertEqual(peer.tabs.map(\.id), [tabs[3].id])
        XCTAssertTrue(peer.splits.isEmpty)
    }

    func testAClosedLittleVanePageIsWhatTheLibraryFilterFinds() {
        TestEnvironment.prepare()
        let profile = UUID()
        let archive = Archive.shared(for: profile)
        let store = LittleArc.floatingStore(nil, profileID: profile)
        let tab = store.active ?? store.newBlankTab()
        defer {
            tab.tearDown()
            TabStore.all.removeAll { $0 === store }
            archive.clear()
            Store.forget(profile)
        }
        tab.park(url: URL(string: "https://little.test/page")!, Parked(title: "Little"))
        store.addToArchive(tab, space: nil)
        XCTAssertEqual(archive.entries.map(\.url), ["https://little.test/page"])
        XCTAssertEqual(archive.entries.map(\.isLittleArc), [true])
    }

    func testDeletedSpaceArchivesRestorableTodayAndPinnedURLsInOnePublication() {
        TestEnvironment.prepare()
        let profile = UUID()
        let first = URL(string: "https://first.test/page")!
        let last = URL(string: "https://last.test/page")!
        let archive = Archive.shared(for: profile)
        defer { archive.clear(); Store.forget(profile) }
        let space = Space(name: "Deleted", profileID: profile,
            tabURLs: [first, URL(string: "about:blank")!, last], pinnedTabURLs: [first])
        var updates = 0
        let subscription = archive.$entries.dropFirst().sink { _ in updates += 1 }
        defer { subscription.cancel() }

        Spaces.archiveContents(of: space)

        XCTAssertEqual(updates, 1, "Deleting a Space must persist its archive as one batch")
        XCTAssertEqual(archive.entries.map(\.url), [first.absoluteString, last.absoluteString])
        XCTAssertEqual(archive.entries.map(\.title), ["first.test", "last.test"])
        XCTAssertTrue(archive.entries.allSatisfy { $0.space == nil && !$0.isLittleArc },
                      "Deleted Spaces must not leave a restore destination")
    }

    func testATabClosedInOneWindowDoesNotEmptyAnotherBesideALockedFolder() {
        let (store, tabs) = fixture(count: 3, spaceID: UUID())
        let space = Space(id: store.currentSpaceID!, name: "Peer", profileID: store.profileID)
        let peer = TabStore(profileID: store.profileID, space: space, session: [])
        peer.sharingReady = false
        peer.tabs = tabs
        addTeardownBlock { @MainActor in
            peer.dropStashes()
            TabStore.all.removeAll { $0 === peer }
        }
        let locked = Folder(name: "Private", requiresAuthentication: true)
        let shape = Pins(entries: [.init(row: .tab(tabs[0].id.uuidString)), .init(row: .folder(locked)),
            .init(row: .tab(tabs[1].id.uuidString), parent: locked.id), .init(row: .tab(tabs[2].id.uuidString))])
        store.todayShape = shape
        peer.todayShape = shape
        peer.current = tabs[0].id
        store.close(tabs[0].id)
        XCTAssertEqual(peer.current, tabs[2].id)
    }

    func testClearRemovesSharedReferencesWithoutWakingDoomedNeighbours() {
        let (store, tabs) = fixture(count: 8, spaceID: UUID())
        let space = Space(id: store.currentSpaceID!, name: "Shared housekeeping", profileID: store.profileID)
        let peer = TabStore(profileID: store.profileID, space: space, session: [])
        peer.sharingReady = false
        XCTAssertTrue(store.sharesTabs && peer.sharesTabs, "The fixture must exercise real shared-Space removal")
        peer.tabs = tabs
        peer.syncShapes()
        let stashedSpace = UUID()
        peer.stashes[stashedSpace] = Stash(tabs: tabs, pins: Pins(), todayShape: peer.todayShape,
                                          splits: [], current: tabs[0].id, fingerprint: nil)
        addTeardownBlock { @MainActor in
            peer.dropStashes()
            TabStore.all.removeAll { $0 === peer }
        }
        store.current = tabs[0].id
        peer.current = tabs[0].id
        var resumed: [UUID] = [], peerOutlines: [[UUID]] = []
        var subscriptions = tabs.dropFirst().map { tab in
            tab.$suspended.dropFirst().sink { if !$0 { resumed.append(tab.id) } }
        }
        subscriptions.append(peer.sidebarObservation.objectWillChange.sink { peerOutlines.append(peer.tabs.map(\.id)) })
        defer { subscriptions.forEach { $0.cancel() } }
        store.archiveToday(tabs.map(\.id))
        XCTAssertTrue(resumed.isEmpty, "Clear must never resume another tab it is about to retire")
        XCTAssertTrue(peer.tabs.isEmpty)
        XCTAssertTrue(peer.stashes[stashedSpace]?.tabs.isEmpty == true)
        XCTAssertEqual(peerOutlines, [[]])
        XCTAssertNil(store.current)
        XCTAssertNil(peer.current)
    }

    func testBulkArchivePreservesReopenOrderAndLastDuplicateURL() {
        let (store, tabs) = fixture(count: 4)
        let urls = tabs.map { $0.currentURL! }
        tabs[3].park(url: urls[0], Parked(title: "Last duplicate"))
        store.archiveToday(tabs.map(\.id))
        let entries = Archive.shared(for: store.profileID).entries
        XCTAssertEqual(entries.map(\.url), [urls[0], urls[2], urls[1]].map(\.absoluteString))
        XCTAssertEqual(entries.first?.title, "Last duplicate")
        var reopened: [URL] = []
        while let entry = ClosedTabs.pop() { reopened.append(entry.url) }
        XCTAssertEqual(reopened, [urls[0], urls[2], urls[1], urls[0]])
    }

    func testBulkArchiveSelectsOnlyTheFinalSurvivingNeighbour() {
        let (store, tabs) = fixture(count: 4)
        store.current = tabs[0].id
        var selections: [UUID?] = []
        var doomedResumes = 0
        let subscriptions = [
            store.$current.dropFirst().sink { selections.append($0) },
            tabs[1].$suspended.dropFirst().sink { if !$0 { doomedResumes += 1 } }
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        store.archiveToday([tabs[0].id, tabs[1].id])
        XCTAssertEqual(store.current, tabs[2].id)
        XCTAssertEqual(selections, [tabs[2].id])
        XCTAssertEqual(doomedResumes, 0)
    }

    func testBulkArchivePreservesCallerOrderInsteadOfTemporaryStripOrder() {
        let (store, tabs) = fixture(count: 4)
        let requested = [tabs[3], tabs[1], tabs[2], tabs[0]]
        let expected = requested.reversed().map { $0.currentURL!.absoluteString }
        store.archiveToday(requested.map(\.id))
        XCTAssertEqual(Archive.shared(for: store.profileID).entries.map(\.url), expected)
        var reopened: [String] = []
        while let entry = ClosedTabs.pop() { reopened.append(entry.url.absoluteString) }
        XCTAssertEqual(reopened, expected)
    }

    func testBulkArchiveKeepsTheSurvivingPinnedSplitPane() {
        let (store, tabs) = fixture(count: 4)
        tabs[3].kind = .pinned
        store.syncShapes()
        store.splits = [Split(tabs: [tabs[0].id, tabs[1].id, tabs[3].id])!]
        store.current = tabs[0].id
        store.archiveToday(tabs.prefix(3).map(\.id))
        XCTAssertEqual(store.tabs.map(\.id), [tabs[3].id])
        XCTAssertEqual(store.current, tabs[3].id)
        XCTAssertTrue(store.splits.isEmpty)
        XCTAssertFalse(tabs[3].tornDown)
    }

    func testArchiveSelectionKeepsPinnedCloseRulesAndBatchesToday() {
        for kind in [TabKind.today, .pinned] {
            let (store, tabs) = fixture(count: 4)
            tabs.forEach { $0.kind = kind }
            store.syncShapes()
            store.selection.selectAll(in: .init(kind: kind, ids: tabs.map(\.id)))
            var changes = 0
            let subscription = store.sidebarObservation.objectWillChange.sink { changes += 1 }
            store.archiveSelection()
            subscription.cancel()
            XCTAssertTrue(store.selection.isEmpty)
            XCTAssertEqual(changes, 1)
            if kind == .today { XCTAssertTrue(store.tabs.isEmpty) }
            else {
                XCTAssertEqual(store.tabs.count, tabs.count, "Closing parked pins unpins them instead of deleting their pages")
                XCTAssertTrue(Archive.shared(for: store.profileID).entries.isEmpty)
            }
        }
    }

    func testTidyAndUndoPublishOnlyFinishedShapeAndSidebar() {
        let (store, tabs) = fixture(count: 60)
        let original = store.todayShape
        let originalOrder = tabs.map(\.id)
        // Reordering as well as filing must share the same completed publication.
        let groups = (0..<6).map { group in
            TidyTabs.Group(name: "Group \(group)", tabIDs: stride(from: group, to: tabs.count, by: 6).map { tabs[$0].id })
        }
        var outlines: [Pins] = [], shapes: [Pins] = []
        let subscriptions = [
            store.sidebarObservation.objectWillChange.sink { outlines.append(store.todayShape) },
            store.$todayShape.dropFirst().sink { shapes.append($0) }
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        let started = CACurrentMediaTime()
        XCTAssertEqual(TidyTabs.apply(groups, to: store), 6)
        print("SIDEBAR_TIDY tabs=\(tabs.count) input_ms=\((CACurrentMediaTime() - started) * 1000) sidebar_updates=\(outlines.count) shape_updates=\(shapes.count)")
        XCTAssertEqual(outlines, [store.todayShape])
        XCTAssertEqual(shapes, [store.todayShape])
        XCTAssertEqual(store.todayShape.filed.count, tabs.count)
        XCTAssertEqual(store.tabs.map(\.id), groups.flatMap(\.tabIDs))
        outlines = []; shapes = []
        TidyTabs.undo(store)
        XCTAssertEqual(outlines, [original])
        XCTAssertEqual(shapes, [original])
        XCTAssertEqual(store.todayShape, original)
        XCTAssertEqual(store.tabs.map(\.id), originalOrder)
    }
}
