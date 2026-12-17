import AppKit
import Combine
import XCTest
@testable import vane

/// Space switches synchronize every peer window. A peer whose rows do not change must not
/// be republished: each publish re-renders its whole sidebar synchronously.
@MainActor final class SharedTabsPublicationTests: XCTestCase {
    private var profile = UUID()
    private var spaces: [Space] = []

    private func makeStores() -> (TabStore, TabStore) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        spaces = [Space(name: "First", profileID: profile), Space(name: "Second", profileID: profile)]
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: profile))
        let first = TabStore(profileID: profile, space: spaces[0], session: [])
        let second = TabStore(profileID: profile, space: spaces[1], session: [])
        addTeardownBlock { @MainActor [profile, spaces] in
            for store in [first, second] {
                let tabs = store.everyTab
                store.dropStashes()
                TabStore.all.removeAll { $0 === store }
                SharedTabs.release(tabs)
            }
            for space in spaces { TabStore.forgetShape(space: space.id, profileID: profile) }
            Store.forget(profile)
            try? FileManager.default.removeItem(at: ProfileManager.spacesURL(for: profile, in: Store.directory))
        }
        return (first, second)
    }

    private func tab(in store: TabStore, _ path: String) -> vane.Tab {
        let tab = store.newBlankTab(focus: false, as: .today)
        tab.park(url: URL(string: "https://example.test/\(path)")!, Parked(title: path))
        return tab
    }

    func testPeerInAnotherSpaceIsNotRepublishedWhenItsRowsAreUnchanged() {
        let (first, second) = makeStores()
        _ = tab(in: first, "first")
        let kept = tab(in: second, "second")
        SharedTabs.flush()
        let rows = second.tabs
        var sidebarSends = 0, storeSends = 0
        let sidebar = second.sidebarObservation.objectWillChange.sink { sidebarSends += 1 }
        let model = second.objectWillChange.sink { storeSends += 1 }
        defer { sidebar.cancel(); model.cancel() }

        SharedTabs.synchronize(from: first)

        XCTAssertTrue(second.tabs.elementsEqual(rows, by: ===))
        XCTAssertTrue(second.tabs.contains { $0 === kept })
        XCTAssertFalse(second.tabs.contains { $0.currentURL?.path == "/first" })
        XCTAssertEqual(sidebarSends, 0)
        XCTAssertEqual(storeSends, 0)
    }

    /// Every tab change syncs. With nothing locked, the folder-lock pass must not republish
    /// the store: each send redraws the window's chrome and lays the window out again.
    func testSyncWithNothingLockedDoesNotRepublishTheSource() {
        let (first, _) = makeStores()
        _ = tab(in: first, "kept")
        SharedTabs.flush()
        var sends = 0
        let model = first.objectWillChange.sink { sends += 1 }
        defer { model.cancel() }

        SharedTabs.synchronize(from: first)

        XCTAssertEqual(sends, 0)
    }

    func testPeerInTheSameSpaceStillReceivesChangedRows() {
        let (first, second) = makeStores()
        second.switchTo(space: spaces[0])
        SharedTabs.flush()
        var sidebarSends = 0
        let sidebar = second.sidebarObservation.objectWillChange.sink { sidebarSends += 1 }
        defer { sidebar.cancel() }

        let added = tab(in: first, "added")
        SharedTabs.flush()

        XCTAssertTrue(second.tabs.contains { $0 === added })
        XCTAssertTrue(second.tabs.elementsEqual(first.tabs, by: ===))
        XCTAssertEqual(second.todayShape, first.todayShape)
        XCTAssertGreaterThan(sidebarSends, 0)
    }

    func testReturningToATabWithoutMediaDoesNotPublish() {
        let (first, _) = makeStores()
        let page = tab(in: first, "quiet")
        var sends = 0
        let media = MediaState.shared.objectWillChange.sink { sends += 1 }
        defer { media.cancel() }

        MediaState.shared.returned(to: page)

        XCTAssertEqual(sends, 0)
    }
}
