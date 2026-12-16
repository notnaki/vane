import AppKit
import Combine
import WebKit
import XCTest
@testable import vane

@MainActor final class TabClosePublicationTests: XCTestCase {
    private func fixture() -> (TabStore, [Tab]) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let store = TabStore(isPrivate: true, session: [])
        store.sharingReady = false
        let tabs = (0..<3).map { index -> Tab in
            let tab = Tab(isPrivate: true, profileID: store.profileID)
            tab.park(url: URL(string: "about:blank#close-publication-\(index)")!,
                     Parked(title: "Close fixture \(index)"))
            return tab
        }
        store.tabs = tabs
        store.syncShapes()
        store.current = nil
        addTeardownBlock { @MainActor in
            store.dropStashes()
            tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
        }
        return (store, tabs)
    }

    /// A script message handler left registered retains its controller inside WebKit, and
    /// with it every script the tab ran: one per closed or suspended tab, for good.
    func testTearDownReleasesTheContentController() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        var tab: Tab? = Tab(isPrivate: true, profileID: Profile.incognito.id)
        weak var web: WKWebView?
        weak var controller: WKUserContentController?
        autoreleasepool {
            web = tab?.web
            controller = web?.configuration.userContentController
            tab?.tearDown()
            tab = nil
            // The shared process pool holds its last page's controller until the next page
            // is made; only a controller held past that is leaked.
            let next = Tab(isPrivate: true, profileID: Profile.incognito.id)
            _ = next.web
            next.tearDown()
        }
        XCTAssertNil(tab)
        try await compatibilityWait { web == nil }
        try await compatibilityWait { controller == nil }
    }

    func testRetiredParkedTabCannotResumeFromALateCallback() {
        let (_, tabs) = fixture()
        let tab = tabs[1]
        XCTAssertTrue(tab.suspended)
        tab.tearDown()
        tab.resume()
        XCTAssertTrue(tab.suspended, "A retired tab must ignore a late resume callback")
        XCTAssertNil(tab.existingWeb, "Late presentation callbacks must not recreate a retired page")
    }

    func testCloseRemovesSelectedIDAndKeepsSynchronousWillChange() {
        let (store, tabs) = fixture()
        store.selection.selectAll(in: .init(kind: .today, ids: tabs.map(\.id)))
        let before = store.selection
        var changes: [(published: Selection, previous: Selection)] = []
        let observation = store.$selection.dropFirst().sink { changes.append(($0, store.selection)) }
        defer { observation.cancel() }

        store.close(tabs[0].id)

        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.previous, before,
                       "Selection publication must remain synchronous and precede its assignment")
        XCTAssertEqual(changes.first?.published, store.selection)
        XCTAssertEqual(store.selection.ids, Set([tabs[1].id, tabs[2].id]))
        XCTAssertEqual(store.selection.anchor, tabs[1].id)
    }
}
