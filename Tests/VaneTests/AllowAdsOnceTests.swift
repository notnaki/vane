import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneBlocker
@testable import VaneSpaceTools

/// Site Controls' "Allow Once": ads in one tab, until it leaves the site.
@MainActor final class AllowAdsOnceTests: XCTestCase {
    func testAdsAreAllowedInThisTabUntilItLeavesTheSite() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        for path in ["/one", "/two"] { server.pages[path] = "<title>\(path)</title><p class='ad'>Ad</p>" }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rules = try await Blocker.compileRuleLists(Blocker.convert("##.ad").json,
                                                       store: try XCTUnwrap(WKContentRuleListStore(url: directory)))
        let previous = Blocker.refreshState
        var state = BlockerRefreshState<[WKContentRuleList]>()
        state.finish(.success(rules), generation: state.begin())
        Blocker.refreshState = state
        defer { Blocker.refreshState = previous }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let tab = Tab(popup: configuration, isPrivate: false, profileID: UUID())
        func adShows() async throws -> Bool? {
            try await tab.web.evaluateJavaScript("getComputedStyle(document.querySelector('.ad')).display !== 'none'") as? Bool
        }
        func visit(_ path: String, host: String = "127.0.0.1") async throws {
            let url = try server.url(path, host: host)
            tab.web.load(URLRequest(url: url))
            try await compatibilityWait { tab.web.url == url && !tab.loading && !tab.web.isLoading }
        }
        func requests(_ path: String) -> Int { server.requests.filter { $0.hasPrefix("GET \(path) ") }.count }
        func row() -> SiteControlModel.Setting? { SiteControlModel(tab).settings.first { $0.id == .blocker } }

        try await visit("/one")
        var shows = try await adShows()
        XCTAssertEqual(shows, false)
        XCTAssertEqual(row()?.value, "On")

        SiteControl.allowAdsOnce(on: tab)
        try await compatibilityWait { requests("/one") == 2 && !tab.loading && !tab.web.isLoading }
        shows = try await adShows()
        XCTAssertEqual(shows, true)
        XCTAssertEqual(row()?.value, "Allowed Once")
        XCTAssertTrue(Blocker.siteExceptions(for: tab.profileID).isEmpty, "nothing is saved")

        // New rules arriving do not end it, and neither does the site's next page.
        Blocker.reattachAll()
        try await visit("/two")
        shows = try await adShows()
        XCTAssertEqual(shows, true)

        // Another host does: its first page is blocked, and so is the site when loaded again.
        try await visit("/two", host: "localhost")
        shows = try await adShows()
        XCTAssertEqual(shows, false)
        try await visit("/one")
        shows = try await adShows()
        XCTAssertEqual(shows, false)
        XCTAssertEqual(row()?.value, "On")

        // Clicking the row again blocks at once.
        SiteControl.allowAdsOnce(on: tab)
        try await compatibilityWait { requests("/one") == 4 && !tab.loading && !tab.web.isLoading }
        SiteControl.act(.blocker, on: tab)
        try await compatibilityWait { requests("/one") == 5 && !tab.loading && !tab.web.isLoading }
        shows = try await adShows()
        XCTAssertEqual(shows, false)
        XCTAssertTrue(Blocker.siteExceptions(for: tab.profileID).isEmpty)

        // Nor does it outlast a Vane page in the same tab.
        tab.adsAllowedOnceHost = "127.0.0.1"
        tab.routeVanePage(.settings(.privacy))
        XCTAssertNil(tab.adsAllowedOnceHost)

        let profile = tab.profileID
        tab.tearDown()
        try await NativeFixtureProfileCleanup.release([profile])
    }

    /// × on a pinned tab keeps the tab, so it has to end this itself.
    func testClosingAPinnedTabEndsIt() {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let store = TabStore(profileID: UUID(), session: [])
        store.sharingReady = false
        let tab = Tab(profileID: store.profileID)
        tab.kind = .pinned
        tab.routeVanePage(.settings(.privacy))   // a page without a web view
        store.tabs = [tab]
        defer { TabStore.all.removeAll { $0 === store } }
        tab.adsAllowedOnceHost = "news.example"
        store.close(tab.id)
        XCTAssertNil(tab.adsAllowedOnceHost)
    }
}
