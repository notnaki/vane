import XCTest
@testable import vane

@MainActor final class TabBranchesTests: XCTestCase {
    func testOpeningFoldingSelectingAndArchiving() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        let key = TabBranches.preference
        let previous = UserDefaults.vane.object(forKey: key)
        defer {
            UserDefaults.vane.set(previous, forKey: key)
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        UserDefaults.vane.set(false, forKey: key)
        let root = store.newBlankTab(focus: false)
        let unrelated = store.newTabBeside(root.id, focus: false)
        XCTAssertTrue(store.branchIDs(root.id).isEmpty)
        UserDefaults.vane.set(true, forKey: key)
        let first = store.newTabBeside(root.id, focus: false)
        let second = store.newTabBeside(root.id, focus: false)
        let nested = store.newTabBeside(second.id, focus: false)
        let ids = [root.id, second.id, nested.id, first.id]
        XCTAssertEqual(store.branchIDs(root.id), ids)
        store.toggleBranch(second.id)
        store.toggleBranch(root.id)
        XCTAssertEqual(store.section(.today).ids, [root.id, unrelated.id])
        first.park(url: URL(string: "https://example.org/a?utm_source=x")!, .init(title: "A"))
        XCTAssertEqual(store.branchLinks(ids, markdown: false), "https://example.org/a")
        XCTAssertEqual(store.branchLinks(ids, markdown: true), "- [A](<https://example.org/a>)")
        XCTAssertTrue(store.selection.isEmpty)
        XCTAssertEqual(store.section(.today).ids, [root.id, unrelated.id])
        let cache = Feel02SidebarRowsCache()
        XCTAssertEqual(cache.resolve(in: store, shape: store.todayShape, tabTrees: true)
            .rows.compactMap { $0.tab?.id }, [root.id, unrelated.id])
        UserDefaults.vane.set(false, forKey: key)
        let flat = cache.resolve(in: store, shape: store.todayShape).rows
        XCTAssertEqual(flat.compactMap { $0.tab?.id }, ids + [unrelated.id])
        XCTAssertTrue(flat.allSatisfy { $0.visible.depth == 0 && $0.visible.entry.folded == nil })
        let foldedShape = store.todayShape
        XCTAssertTrue(store.branchIDs(root.id).isEmpty)
        XCTAssertNil(store.branchLinks(ids, markdown: false))
        store.toggleBranch(root.id)
        store.current = nested.id
        XCTAssertEqual(store.todayShape, foldedShape, "Selecting a child while off must not unfold its saved tree")
        let outside = store.newTabBeside(root.id, focus: false)
        XCTAssertEqual(store.tabs.map(\.id), ids + [outside.id, unrelated.id])
        XCTAssertEqual(store.section(.today).ids, ids + [outside.id, unrelated.id])
        UserDefaults.vane.set(true, forKey: key)
        XCTAssertEqual(store.branchIDs(root.id), ids)
        XCTAssertEqual(store.section(.today).ids, [root.id, outside.id, unrelated.id])
        store.current = unrelated.id
        store.current = nested.id
        XCTAssertEqual(store.section(.today).ids, ids + [outside.id, unrelated.id])
        store.toggleBranch(root.id)
        store.selectBranch(ids)
        XCTAssertEqual(store.selectedTabs.map(\.id), ids)
        store.current = unrelated.id
        store.archiveToday(ids)
        XCTAssertEqual(store.tabs.map(\.id), [outside.id, unrelated.id])
    }

    func testCollapsedCountTracksOnlyHiddenDescendants() throws {
        var shape = Pins()
        shape.sync(tabs: ["root", "child", "nested", "outside"])
        shape.attachLink("child", to: "root")
        shape.attachLink("nested", to: "child")
        func projected() -> [Pins.Entry] {
            TabBranches(shape.entries).project(shape.visible).map(\.entry)
        }
        XCTAssertEqual(projected().map(\.hiddenTabCount), [0, 0, 0, 0])
        shape.entries[1].folded = true
        XCTAssertEqual(projected().map(\.hiddenTabCount), [0, 1, 0])
        shape.entries[0].folded = true
        let collapsed = projected()
        XCTAssertEqual(collapsed.map(\.hiddenTabCount), [2, 0])
        let data = try JSONEncoder().encode(collapsed[0])
        XCTAssertEqual(try JSONDecoder().decode(Pins.Entry.self, from: data), shape.entries[0])
        shape.remove(tab: "nested")
        XCTAssertEqual(projected().map(\.hiddenTabCount), [1, 0])
        XCTAssertNotEqual(projected()[0], collapsed[0])
        shape.entries[0].folded = false
        XCTAssertEqual(projected().map(\.hiddenTabCount), [0, 0, 0])
    }

    func testDuplicateURLRoundTripAndRemoval() throws {
        var shape = Pins()
        shape.sync(tabs: ["a", "b", "c"])
        shape.attachLink("b", to: "a")
        shape.attachLink("c", to: "b")
        shape.entries[0].folded = true
        let saved = shape.mapped { _ in "https://example.org" }
        let decoded = try JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(saved))
        var restored = TabStore.adopted(decoded, opened: ["1", "2", "3"].map { ("https://example.org", $0) })
        let tree = TabBranches(restored.entries)
        XCTAssertEqual(tree.ranges[0], 0..<3)
        XCTAssertEqual(tree.project(restored.visible).map(\.id), ["1"])
        restored.remove(tab: "1")
        XCTAssertEqual(TabBranches(restored.entries).project(restored.visible).map(\.depth), [0, 1])
    }

    func testMiddleRemovalPromotesChildrenWithoutLosingSiblings() {
        var shape = Pins()
        shape.sync(tabs: ["a", "b", "c", "d"])
        shape.attachLink("b", to: "a")
        shape.attachLink("c", to: "b")
        shape.entries[3].openedFrom = shape.entries[0].branch
        var bulk = shape
        shape.sync(tabs: ["a", "c", "d"])
        XCTAssertEqual(TabBranches(shape.entries).ranges[0], 0..<3)
        bulk.removeTabs { ["b", "c"].contains($0) }
        XCTAssertEqual(TabBranches(bulk.entries).ranges[0], 0..<2)
    }

    func testPinningFolderDoesNotHideMembers() throws {
        var shape = Pins()
        let folder = shape.newFolder()!
        shape.sync(tabs: ["a", "b"])
        for id in ["a", "b"] { shape.move(id, into: folder.id) }
        shape.attachLink("b", to: "a")
        shape.entries[1].folded = true
        let result = try XCTUnwrap(TabStore.moved(folder: folder.id, from: shape, to: Pins(), at: .init(index: 0)))
        XCTAssertEqual(result.to.tabs, ["a", "b"])
        XCTAssertTrue(result.to.entries.allSatisfy { $0.folded == nil && $0.branch == nil && $0.openedFrom == nil })
    }

    func testSplitAndFolderBoundaries() {
        var shape = Pins()
        shape.sync(tabs: ["a", "b", "c"])
        shape.attachLink("b", to: "a")
        shape.attachLink("c", to: "b")
        XCTAssertTrue(TabBranches(shape.entries, excluding: ["b"]).ranges.isEmpty)
        let folder = shape.newFolder()!
        shape.move("b", into: folder.id)
        XCTAssertTrue(TabBranches(shape.entries).ranges.isEmpty)
    }

    func testOnlyWebURLsWithoutCredentialsCanReopen() {
        for input in ["file:///tmp/test", "vane://settings", "https://user:pass@example.org", "about:blank"] {
            XCTAssertNil(ReopenMenu.transferable(URL(string: input)))
        }
        let url = URL(string: "https://example.org/path?q=1#notes")!
        XCTAssertEqual(ReopenMenu.transferable(url), url)
    }
}
