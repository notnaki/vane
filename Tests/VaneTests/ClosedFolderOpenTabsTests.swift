import XCTest
@testable import vane

/// A closed pinned folder keeps showing the tabs whose pages are loaded.
@MainActor final class ClosedFolderOpenTabsTests: XCTestCase {
    private var store: TabStore!
    private var folder = Folder(name: "Work", collapsed: true)
    private var inner = Folder(name: "Inner")
    private var tabs: [Tab] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Closed folder").id
        let space = Space(name: "Home", profileID: profile)
        XCTAssertTrue(manager.saveSpaces([space], for: profile))
        store = TabStore(profileID: profile, space: space, session: [])
        store.sharingReady = false
        tabs = (0..<4).map { index in
            let tab = Tab(profileID: profile)
            tab.kind = .pinned
            // Vane's own pages sleep and wake without a web view.
            tab.routeVanePage(.settings(VaneSettingsSection.allCases[index]), parked: true)
            return tab
        }
        store.tabs = tabs
        // Work: 0, 1, Inner: 2. Outside: 3.
        store.pins = Pins(entries: [.init(row: .folder(folder)), row(0, folder), row(1, folder),
                                    .init(row: .folder(inner), parent: folder.id), row(2, inner), row(3, nil)])
        addTeardownBlock { @MainActor [store] in
            SharedTabs.release(store!.tabs)
            TabStore.all.removeAll { $0 === store }
            _ = manager.delete(profile)
        }
    }
    private func row(_ index: Int, _ parent: Folder?) -> Pins.Entry {
        .init(row: .tab(tabs[index].id.uuidString), parent: parent?.id)
    }
    private func shown() -> [Int] { store.section(.pinned).ids.compactMap { id in tabs.firstIndex { $0.id == id } } }

    func testLoadedTabsStayUnderAClosedFolderUntilUnloaded() {
        let cache = Feel02SidebarRowsCache()
        func drawn() -> [String] { cache.resolve(in: store, shape: store.pins).rows.map(\.id) }
        XCTAssertEqual(shown(), [3], "sleeping tabs fold away")
        var heard = 0
        let watch = store.sidebarObservation.objectWillChange.sink { heard += 1 }
        defer { watch.cancel() }

        tabs[1].resume()
        XCTAssertGreaterThan(heard, 0, "the sidebar hears a page load behind a closed folder")
        XCTAssertEqual(shown(), [1, 3])
        XCTAssertEqual(drawn(), [folder.id.uuidString, tabs[1].id.uuidString, tabs[3].id.uuidString])
        tabs[2].resume()
        XCTAssertEqual(shown(), [1, 2, 3])
        XCTAssertEqual(store.pins.visible(unlocked: [], open: store.openPins).map(\.depth), [0, 1, 1, 0],
                       "a nested tab sits one step in: the folder between is not drawn")

        store.close(tabs[1].id)
        XCTAssertTrue(tabs[1].suspended)
        XCTAssertEqual(tabs[1].kind, .pinned)
        XCTAssertEqual(shown(), [2, 3])
        store.toggleFolder(folder.id)
        XCTAssertEqual(shown(), [0, 1, 2, 3])
    }

    func testOnlyRowsUnderAFolderThatStaysClosedGlideByThemselves() {
        func rows() -> [SidebarRows.Row] { SidebarRows(tabs: tabs, splits: [], shape: store.pins, open: store.openPins).rows }
        let asleep = rows()
        tabs[1].resume()
        let awake = rows()
        XCTAssertTrue(SidebarRows.movedUnderClosedFolders(from: asleep, to: awake))
        XCTAssertTrue(SidebarRows.movedUnderClosedFolders(from: awake, to: asleep))
        XCTAssertFalse(SidebarRows.movedUnderClosedFolders(from: awake, to: awake))
        store.pins.toggle(folder: folder.id)
        XCTAssertFalse(SidebarRows.movedUnderClosedFolders(from: awake, to: rows()), "an unfold brings its own motion")
        store.pins.toggle(folder: folder.id)
        store.pins.remove(tab: tabs[3].id.uuidString)
        XCTAssertFalse(SidebarRows.movedUnderClosedFolders(from: awake, to: rows()))
    }

    func testLockedFoldersShowNothing() {
        tabs[0].resume(); tabs[2].resume()
        store.pins.edit(folder: inner.id) { $0.requiresAuthentication = true }
        XCTAssertEqual(store.pins.visible(unlocked: [], open: store.openPins).compactMap(\.entry.tab),
                       [tabs[0].id.uuidString, tabs[3].id.uuidString])
        store.pins.edit(folder: folder.id) { $0.requiresAuthentication = true }
        XCTAssertEqual(store.pins.visible(unlocked: [], open: store.openPins).compactMap(\.entry.tab), [tabs[3].id.uuidString])
    }

    func testUnloadingTheTickedCurrentTabLeavesNoHiddenSelection() {
        store.current = tabs[1].id
        store.toggleSelection(tabs[1].id)
        XCTAssertEqual(store.selection.ids, [tabs[1].id])
        store.close(tabs[1].id)
        XCTAssertEqual(shown(), [3])
        XCTAssertTrue(store.selection.isEmpty, "⌘W would act on a row nobody can see")
    }

    func testATodayFolderDroppedBesideAShownRowOpensTheFolder() {
        tabs[0].resume()
        let trip = Folder(name: "Trip")
        let tab = store.newBlankTab(focus: false)
        store.syncShapes()
        store.todayShape = Pins(entries: [.init(row: .folder(trip)), .init(row: .tab(tab.id.uuidString), parent: trip.id)])
        store.move(folder: trip.id, next: tabs[0].id.uuidString, after: true)
        XCTAssertEqual(store.pins.folder(holding: trip.id.uuidString)?.id, folder.id)
        XCTAssertEqual(store.pins.folder(folder.id)?.collapsed, false)
    }

    func testOneLoadedPaneShowsItsSplit() throws {
        tabs[1].resume()
        let split = try XCTUnwrap(Split(tabs: [tabs[0].id, tabs[1].id]))
        XCTAssertTrue(TabStore.openPins(tabs, current: nil, splits: [split]).contains(tabs[0].id.uuidString))
    }

    func testADropBesideAShownRowOpensTheFolderButReorderingDoesNot() {
        tabs[0].resume(); tabs[1].resume()
        store.placeInShape(tabs[1].id, onto: tabs[0].id, after: false)
        XCTAssertEqual(store.pins.folder(folder.id)?.collapsed, true)
        store.placeInShape(tabs[3].id, onto: tabs[0].id, after: true)
        XCTAssertEqual(store.pins.folder(holding: tabs[3].id.uuidString)?.id, folder.id)
        XCTAssertEqual(store.pins.folder(folder.id)?.collapsed, false)
    }
}
