import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class ClosedTabHistoryTests: XCTestCase {
    private var stores: [TabStore] = []
    private var ownedProfiles = Set<UUID>()
    private var server: CompatibilityServer!
    private var oldHTTPS = false

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        oldHTTPS = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        while ClosedTabs.pop() != nil {}
        server = try CompatibilityServer()
        try await compatibilityWait { self.server.port != nil }
    }

    override func tearDown() async throws {
        while ClosedTabs.pop() != nil {}
        for store in stores {
            let tabs = store.everyTab
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
            ExtensionHost.forget(store.profileID)
        }
        stores = []
        server.stop()
        server = nil
        HTTPSOnly.enabled = oldHTTPS
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    private func store(profile: UUID? = nil, isPrivate: Bool = false) -> TabStore {
        let ownedProfile = profile ?? UUID()
        if profile == nil && !isPrivate { ownedProfiles.insert(ownedProfile) }
        let made = TabStore(isPrivate: isPrivate, profileID: ownedProfile, session: [])
        stores.append(made)
        return made
    }

    private func load(_ path: String, in tab: Tab) async throws {
        tab.navigate(to: try server.url(path))
        try await settled(path, in: tab)
    }

    private func settled(_ path: String, in tab: Tab) async throws {
        let url = try server.url(path)
        try await compatibilityWait {
            !tab.web.isLoading && !tab.loading && tab.web.url == url
                && tab.web.title == "Page \(path)"
        }
    }

    private func reopen(in store: TabStore) throws -> Tab {
        let closed = try XCTUnwrap(ClosedTabs.pop())
        return try XCTUnwrap(closed.reopen(in: store))
    }

    func testClosedStackKeepsOnlyNewest32EntriesInReverseCloseOrder() throws {
        let store = store()
        for n in 0..<35 {
            let tab = store.newBlankTab(focus: false)
            tab.park(url: try server.url("/\(n)"), Parked(title: "Page \(n)"))
            store.close(tab.id)
        }
        var paths: [String] = []
        while let entry = ClosedTabs.pop() { paths.append(entry.url.path) }
        XCTAssertEqual(paths, (3..<35).reversed().map { "/\($0)" })
    }

    func testPrivateScriptAndPinnedClosesLeaveNoReopenEntry() throws {
        for (privateTab, script, kind) in [(true, false, TabKind.today), (false, true, .today), (false, false, .pinned)] {
            let store = store(isPrivate: privateTab)
            let tab = store.newBlankTab(focus: false, as: kind)
            tab.park(url: try server.url("/secret"), Parked(title: "Secret"))
            store.close(tab.id, byScript: script)
            XCTAssertNil(ClosedTabs.pop())
        }
    }

    func testAPageClosingAnOrdinaryTabLeavesItReopenableButAPopupLeavesNoTrace() throws {
        let store = store(isPrivate: false)
        let tab = store.newBlankTab(focus: false, as: .today)
        tab.park(url: try server.url("/kept"), Parked(title: "Kept"))
        store.closedByScript(tab.id)
        XCTAssertNotNil(ClosedTabs.pop(), "window.close() on a tab the user opened")
        let popup = store.newBlankTab(focus: false, as: .today)
        popup.openedByScript = true
        popup.park(url: try server.url("/oauth"), Parked(title: "Sign in"))
        store.closedByScript(popup.id)
        XCTAssertNil(ClosedTabs.pop())
    }

    func testUndoOfAnArchivedTabPutsItBackInItsFolderWithItsHistory() async throws {
        let store = store()
        let tab = store.newBlankTab(focus: false)
        let beside = store.newBlankTab(focus: false), below = store.newBlankTab(focus: false)
        beside.park(url: try server.url("/beside"), Parked(title: "Beside"))
        below.park(url: try server.url("/below"), Parked(title: "Below"))
        let folder = Folder(name: "Reading")
        store.todayShape = Pins(entries: [.init(row: .folder(folder)),
            .init(row: .tab(tab.id.uuidString), parent: folder.id),
            .init(row: .tab(beside.id.uuidString), parent: folder.id),
            .init(row: .tab(below.id.uuidString))])
        store.current = tab.id
        for path in ["/first", "/second"] { try await load(path, in: tab) }
        store.archiveWithToast()
        XCTAssertEqual(store.tabs.map(\.id), [beside.id, below.id])
        Toasts.shared.act(try XCTUnwrap(Toasts.shared.queue.latest))
        let back = try XCTUnwrap(store.active)
        XCTAssertEqual(store.tabs.map(\.id), [back.id, beside.id, below.id])
        XCTAssertEqual(store.todayShape.tabs(in: folder.id), [back.id.uuidString, beside.id.uuidString])
        XCTAssertNil(ClosedTabs.pop(), "⇧⌘T does not open it a second time")
        XCTAssertTrue(Archive.shared(for: store.profileID).entries.isEmpty)
        try await settled("/second", in: back)
        XCTAssertTrue(back.web.canGoBack)
    }

    func testDifferentProfileReopensOnlyURLWithoutImportingHistory() async throws {
        let source = store(), destination = store()
        let tab = source.newBlankTab()
        for path in ["/origin-only", "/current"] { try await load(path, in: tab) }
        source.close(tab.id)
        let reopened = try reopen(in: destination)
        try await settled("/current", in: reopened)
        XCTAssertEqual(reopened.profileID, destination.profileID)
        XCTAssertFalse(reopened.web.canGoBack, "Session state belongs to its original profile")
    }

    func testPrivateDestinationReopensOnlyURLWithoutImportingHistory() async throws {
        let source = store(), destination = store(isPrivate: true)
        let tab = source.newBlankTab()
        for path in ["/regular-only", "/current"] { try await load(path, in: tab) }
        source.close(tab.id)
        let reopened = try reopen(in: destination)
        try await settled("/current", in: reopened)
        XCTAssertTrue(reopened.isPrivate)
        XCTAssertFalse(reopened.web.canGoBack)
    }

}
