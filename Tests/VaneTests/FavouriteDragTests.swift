import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import vane

@MainActor final class FavouriteDragTests: XCTestCase {
    func testTilePayloadExportsPageLinkAndKeepsInternalIdentity() async throws {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let tab = store.tabs[0]
        let url = URL(string: "https://example.com/favourite")!
        tab.park(url: url, Parked(title: "Favourite", state: nil))
        store.move(tab.id, to: .favourite)
        let provider = dragPayload(tab, in: store)
        await Task.yield()
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(UTType.url.identifier))
        XCTAssertTrue(provider.hasItemConformingToTypeIdentifier(Dragging.tabType.identifier))
        let text = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: NSString.self) { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
        XCTAssertEqual(text, url.absoluteString)
        XCTAssertEqual(Dragging.shared.tab, tab.id)
        let exported = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { value, _ in
                continuation.resume(returning: value)
            }
        }
        XCTAssertEqual(exported, url)
        Dragging.shared.cancel()
    }

    func testDroppedLinkLandsBesideTileAndKeepsCurrentPage() throws {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let first = store.tabs[0], last = store.tabs[1]
        store.move(first.id, to: .favourite)
        store.move(last.id, to: .favourite)
        let current = store.current
        let url = URL(string: "https://example.com/dropped")!
        let tab = try XCTUnwrap(TabActions.favouriteDropped(url, in: store,
                                                           beside: last.id, after: false))
        XCTAssertEqual(store.tabs.filter { $0.kind == .favourite }.map(\.id),
                       [first.id, tab.id, last.id])
        XCTAssertEqual(tab.homeURL, url)
        XCTAssertEqual(tab.currentURL, url)
        XCTAssertTrue(tab.suspended)
        XCTAssertEqual(store.current, current)
    }

    func testGridGapDropAddsFavouriteAndTileCanMoveBackToLists() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let first = store.tabs[0], incoming = store.tabs[1]
        store.move(first.id, to: .favourite)
        store.dropAtSectionRoot([incoming.id], into: .favourite)
        XCTAssertEqual(store.tabs.filter { $0.kind == .favourite }.map(\.id), [first.id, incoming.id])
        store.dropAtSectionRoot([incoming.id], into: .pinned)
        XCTAssertEqual(incoming.kind, .pinned)
        store.dropAtSectionRoot([first.id], into: .today)
        XCTAssertEqual(first.kind, .today)
        XCTAssertFalse(store.tabs.contains { $0.kind == .favourite })
    }

    func testFirstFavouriteMovesExistingTabWithoutDuplicatingIt() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let tab = store.tabs[1]
        let ids = Set(store.tabs.map(\.id))
        store.dropInFavourites([tab.id], at: 0)
        XCTAssertEqual(store.tabs.filter { $0.kind == .favourite }.map(\.id), [tab.id])
        XCTAssertEqual(Set(store.tabs.map(\.id)), ids)
        XCTAssertEqual(store.tabs.count, ids.count)
        XCTAssertNil(store.feedback.arrivingTab, "Favourite drops must not flash a blue outline")
        let other = store.tabs.first { $0.id != tab.id }!
        store.move(other.id, to: .pinned)
        XCTAssertEqual(store.feedback.arrivingTab, other.id,
                       "A drag must not permanently disable other arrival feedback")
    }

    func testFavouriteLandingMovesRegularSplitTogetherButFavouriteTileIndependently() throws {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let lead = store.tabs[0], other = store.tabs[1], existing = store.tabs[2]
        store.splits = [try XCTUnwrap(Split(tabs: [other.id, lead.id]))]
        store.move(existing.id, to: .favourite)
        store.dropInFavourites([lead.id], at: 0)
        XCTAssertEqual(store.tabs.filter { $0.kind == .favourite }.map(\.id),
                       [lead.id, other.id, existing.id])
        XCTAssertEqual(store.splits[0].tabs, [other.id, lead.id])
        XCTAssertEqual(sidebarMoveTabs([lead.id], in: store), [lead.id])
        store.dropAtSectionRoot([lead.id], into: .today)
        XCTAssertEqual(other.kind, .favourite)
        XCTAssertEqual(lead.kind, .today)
    }

    func testPreviewSlotCommitsSameOrderWithoutMutatingDuringHover() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let first = store.tabs[0], incoming = store.tabs[1], last = store.tabs[2]
        store.move(first.id, to: .favourite)
        store.move(last.id, to: .favourite)
        store.dropInFavourites([incoming.id], at: 1)
        XCTAssertNil(store.feedback.arrivingTab,
                     "A prior pin highlight must not reappear when the drop remounts its row")
        XCTAssertEqual(store.tabs.map(\.id), [first.id, incoming.id, last.id])
        store.dropInFavourites([first.id], at: 2)
        XCTAssertEqual(store.tabs.map(\.id), [incoming.id, last.id, first.id])
    }

    func testDraggedTileTakesNeighbourSlotOnEntry() {
        let ids = (0..<4).map { _ in UUID() }
        let columns = 4, frame = CGRect(x: 0, y: 0, width: 4 * 50 + 3 * Look.inset, height: Look.tileHeight)
        let pitch = 50 + Look.inset, y = Look.tileHeight / 2
        func index(_ moving: UUID, overSlot slot: Int, fraction: CGFloat) -> Int? {
            FavouriteLanding.reorderIndex(at: CGPoint(x: CGFloat(slot) * pitch + 50 * fraction, y: y), frame: frame,
                                          displayed: ids, moving: [moving], columns: columns)
        }
        // Tile 0 just inside its right neighbour already lands in that neighbour's place.
        XCTAssertEqual(index(ids[0], overSlot: 1, fraction: 0.1), 1)
        XCTAssertEqual(index(ids[0], overSlot: 0, fraction: 0.9), 0)
        XCTAssertEqual(index(ids[0], overSlot: 3, fraction: 0.1), 3)
        // And the same going back.
        XCTAssertEqual(index(ids[3], overSlot: 2, fraction: 0.9), 2)
        XCTAssertEqual(index(ids[3], overSlot: 0, fraction: 0.5), 0)
        // A row from the lists is not in the grid yet and keeps the nearest-gap rule.
        XCTAssertNil(FavouriteLanding.reorderIndex(at: CGPoint(x: 10, y: y), frame: frame,
                                                   displayed: ids, moving: [UUID()], columns: columns))
    }

    func testIncomingLinkRejectsExecutableAndProfileLocalAddresses() {
        TestEnvironment.prepare()
        let store = makeStore()
        defer { clean(store) }
        let original = store.tabs.map(\.id)
        for url in [URL(string: "javascript:alert(1)")!, URL(fileURLWithPath: "/tmp/test.pdf"),
                    EaselAddress.url(UUID())] {
            XCTAssertNil(TabActions.favouriteDropped(url, in: store))
        }
        XCTAssertEqual(store.tabs.map(\.id), original)
    }

    private func makeStore(isPrivate: Bool = false) -> TabStore {
        _ = NSApplication.shared
        let store = TabStore(isPrivate: isPrivate, profileID: UUID())
        store.tabs = (0..<3).map { _ in Tab(isPrivate: isPrivate, profileID: store.profileID) }
        store.syncShapes()
        return store
    }

    private func clean(_ store: TabStore) {
        Dragging.shared.cancel()
        store.tabs.forEach { $0.tearDown() }
        TabStore.all.removeAll { $0 === store }
        Store.forget(store.profileID)
    }
}
