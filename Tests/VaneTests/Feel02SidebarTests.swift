import AppKit
import Combine
import SwiftUI
import XCTest
@testable import vane

@MainActor final class Feel02SidebarTests: XCTestCase {
    private func fixture(count: Int = 8) -> TabStore {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true)
        store.sharingReady = false
        store.tabs = (0..<count).map { index in
            let tab = Tab(isPrivate: true, profileID: store.profileID)
            tab.park(url: URL(string: "about:blank#Feel02-\(index)")!,
                     Parked(title: "Fixture \(index)", needsRecovery: true))
            return tab
        }
        store.syncShapes()
        addTeardownBlock { @MainActor in
            store.dropStashes()
            SharedTabs.release(store.tabs)
            TabStore.all.removeAll { $0 === store }
        }
        return store
    }

    /// A Today tab opening re-resolves Pinned (the key names every tab), but Pinned's rows
    /// did not change: the same snapshot keeps every Pinned native owner from rebuilding.
    func testPinnedSnapshotSurvivesATodayTabOpening() {
        let store = fixture(count: 4), cache = Feel02SidebarRowsCache(), today = Feel02SidebarRowsCache()
        store.tabs[0].kind = .pinned
        store.tabs[1].kind = .pinned
        store.syncShapes()
        let pinned = cache.resolve(in: store, shape: store.pins)
        let before = today.resolve(in: store, shape: store.todayShape)
        XCTAssertEqual(pinned.rows.count, 2)
        store.tabs.append(Tab(isPrivate: true, profileID: store.profileID))
        store.syncShapes()
        XCTAssertTrue(cache.resolve(in: store, shape: store.pins) === pinned)
        let after = today.resolve(in: store, shape: store.todayShape)
        XCTAssertFalse(after === before)
        XCTAssertEqual(after.rows.count, before.rows.count + 1)
        store.tabs[1].kind = .today
        store.syncShapes()
        XCTAssertEqual(cache.resolve(in: store, shape: store.pins).rows.count, 1)
    }

    func testFolderCollapseReversalAndLockGrantInvalidateSnapshot() throws {
        let store = fixture(), cache = Feel02SidebarRowsCache()
        var folder = Folder(name: "Private")
        folder.requiresAuthentication = true
        folder.collapsed = false
        let tab = store.tabs[0]
        store.todayShape = Pins(entries: [.init(row: .folder(folder)),
            .init(row: .tab(tab.id.uuidString), parent: folder.id)])
        let locked = cache.resolve(in: store, shape: store.todayShape)
        XCTAssertEqual(locked.rows.map(\.id), [folder.id.uuidString])
        let auth = FolderAuthentication { _, reply in reply(true); return nil }
        store.folderAuthentication = auth
        auth.unlock(folder.id, profile: store.profileID, reason: "Test") { _ in }
        let open = cache.resolve(in: store, shape: store.todayShape)
        XCTAssertFalse(locked === open)
        XCTAssertEqual(open.rows.map(\.id), [folder.id.uuidString, tab.id.uuidString])
        store.todayShape.edit(folder: folder.id) { $0.collapsed = true }
        XCTAssertEqual(cache.resolve(in: store, shape: store.todayShape).rows.count, 1)
        store.todayShape.edit(folder: folder.id) { $0.collapsed = false }
        XCTAssertEqual(cache.resolve(in: store, shape: store.todayShape).rows.count, 2)
        auth.lock(folder.id, profile: store.profileID)
        XCTAssertEqual(cache.resolve(in: store, shape: store.todayShape).rows.count, 1)
    }

    func testStashedLockChangesCannotReuseAccessibleRows() {
        let store = fixture(), cache = Feel02SidebarRowsCache()
        let tab = store.tabs[0]
        // Corrupt/restored duplicate membership follows the existing accessibleTabs
        // rule: if no live shape owns an ID, a stashed protected shape can hide it.
        let standalone = Pins(entries: [.init(row: .tab(tab.id.uuidString))])
        store.todayShape = Pins()
        let open = cache.resolve(in: store, shape: standalone)
        XCTAssertEqual(open.rows.count, 1)
        var folder = Folder(name: "Protected")
        folder.requiresAuthentication = true
        let stashID = UUID()
        store.stashes[stashID] = Stash(tabs: [], pins: Pins(entries: [
            .init(row: .folder(folder)), .init(row: .tab(tab.id.uuidString), parent: folder.id)
        ]), todayShape: Pins(), splits: [], current: nil, fingerprint: nil)
        let closed = cache.resolve(in: store, shape: standalone)
        XCTAssertFalse(open === closed)
        XCTAssertTrue(closed.rows.isEmpty)
        store.stashes.removeValue(forKey: stashID)
        XCTAssertEqual(cache.resolve(in: store, shape: standalone).rows.count, 1)
    }

    func testRetainedOutlineKeepsNestedDisclosureAndExcludesLockedContent() throws {
        let store = fixture(), cache = Feel02SidebarRowsCache()
        var outer = Folder(name: "Outer", collapsed: true)
        let inner = Folder(name: "Inner", collapsed: true)
        var locked = Folder(name: "Locked", collapsed: true)
        locked.requiresAuthentication = true
        let tabs = store.tabs
        store.todayShape = Pins(entries: [
            .init(row: .folder(outer)),
            .init(row: .folder(inner), parent: outer.id),
            .init(row: .tab(tabs[0].id.uuidString), parent: inner.id),
            .init(row: .folder(locked), parent: outer.id),
            .init(row: .tab(tabs[1].id.uuidString), parent: locked.id),
            .init(row: .tab(tabs[2].id.uuidString))
        ])
        let closed = cache.resolve(in: store, shape: store.todayShape)
        XCTAssertEqual(closed.rows.map(\.id), [outer.id.uuidString, tabs[2].id.uuidString])
        let retained = try XCTUnwrap(closed.retainedRows)
        XCTAssertEqual(retained.map(\.id), [outer.id.uuidString, inner.id.uuidString,
            tabs[0].id.uuidString, locked.id.uuidString, tabs[2].id.uuidString])
        XCTAssertEqual(retained.map(\.visible.depth), [0, 1, 2, 1, 0])
        XCTAssertTrue(retained[1].visible.entry.folder?.collapsed == true)
        outer.collapsed = false
        store.todayShape.edit(folder: outer.id) { $0 = outer }
        XCTAssertEqual(cache.resolve(in: store, shape: store.todayShape).rows.map(\.id),
            [outer.id.uuidString, inner.id.uuidString, locked.id.uuidString, tabs[2].id.uuidString])
    }

}
