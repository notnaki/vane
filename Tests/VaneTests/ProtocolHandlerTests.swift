import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneDevices
@testable import VaneSpaceTools

/// `navigator.registerProtocolHandler` as a real page sees it. The question is answered by the
/// fixture; nothing here shows a window or starts the Mail app.
@MainActor final class ProtocolHandlerTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var store: TabStore!
    private var asked: [ProtocolHandlers.Handler] = []
    private let mail = URL(string: "mailto:ann@example.com?subject=a%20b")!
    /// `mail`, encoded once more for its place in a query.
    private let composed = "/compose?to=mailto%3Aann%40example.com%3Fsubject%3Da%2520b"

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        store = TabStore(profileID: UUID(), session: [])
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        server.pages["/link"] = "<a id='mail' href='\(mail.absoluteString)'>Write</a>"
        answer(.alertSecondButtonReturn)
    }

    override func tearDown() async throws {
        store.tabs.forEach { $0.tearDown() }
        TabStore.all.removeAll { $0 === store }
        ProtocolHandlers.answerForTesting = nil
        ProtocolHandlers.forgetAll(profileID: store.profileID)
        server.stop()
        store = nil; server = nil
    }

    private func answer(_ response: NSApplication.ModalResponse) {
        asked = []
        ProtocolHandlers.answerForTesting = { [weak self] in self?.asked.append($0); return response }
    }

    private func load(_ path: String, host: String = "127.0.0.1") async throws -> Tab {
        let url = try server.url(path, host: host)
        store.newTab(url)
        let tab = try XCTUnwrap(store.active)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        return tab
    }

    /// The call as a page's button makes it, or with no click behind it. Vane has read it when
    /// this returns: a page's messages arrive in order.
    private func register(_ tab: Tab, clicked: Bool = true, op: String = "register", url: String = "/compose?to=%s") async throws {
        tab.userInputAt = clicked ? .now : nil
        _ = try await tab.web.evaluateJavaScript("navigator.\(op)ProtocolHandler('mailto', '\(url)'); 0")
    }

    private func opens() -> URL? { DevicesHooks.linkAddress(mail, store.profileID) }

    func testThePageGetsTheStandardsErrors() async throws {
        let tab = try await load("/page")
        let results = try await tab.web.callAsyncJavaScript("""
            const result = (...args) => { try { return String(navigator.registerProtocolHandler(...args)); } catch (error) { return error.name; } };
            return [result('mailto', '/compose?to=%s'), result('MAILTO', location.origin + '/%s'), result('web+tea', '%s'),
                    result('mailto:', '/%s'), result('zoommtg', '/%s'), result('https', '/%s'), result('web+', '/%s'), result('web+t1', '/%s'),
                    result('mailto', '/compose'), result('mailto', 'http://%s.example/'),
                    result('mailto', 'https://elsewhere.example/%s'), result('mailto', 'data:text/html,%s'), result('mailto'),
                    navigator.registerProtocolHandler.length, navigator.unregisterProtocolHandler.length].join();
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        XCTAssertEqual(results, "undefined,undefined,undefined,"
            + "SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,"
            + "SyntaxError,SyntaxError,SecurityError,SecurityError,TypeError,2,2")
    }

    func testAnAllowedSiteOpensMailLinksUntilItIsTakenBack() async throws {
        let tab = try await load("/link")
        try await register(tab, clicked: false)
        XCTAssertTrue(asked.isEmpty, "No click, no question")
        XCTAssertNil(opens())
        XCTAssertEqual(ProtocolHandlers.rows(on: tab), [.init(scheme: "mailto", name: "Email Links", allowed: nil)], "It waits in Site Controls")

        try await register(tab)
        try await compatibilityWait { self.opens() != nil }
        XCTAssertEqual(asked.map(\.scheme), ["mailto"], "One question a click")
        XCTAssertEqual(DevicesHooks.listed(store.profileID).map(\.text), ["Email links: Allowed"])
        XCTAssertNil(DevicesHooks.linkAddress(mail, UUID()), "Another profile was asked nothing")

        // It opens beside the page, once for a click.
        tab.userInputAt = .now
        _ = try await tab.web.evaluateJavaScript("document.getElementById('mail').click(); 0")
        try await compatibilityWait { self.store.active !== tab && self.store.active?.web.url == self.opens() }
        XCTAssertEqual(opens(), try server.url(composed))
        XCTAssertNil(store.externalApp)
        XCTAssertEqual(tab.web.url, try server.url("/link"), "The page with the link stays")
        store.current = tab.id
        let count = store.tabs.count
        let press = try XCTUnwrap(tab.userInputAt)
        for (stamp, why) in [(press.advanced(by: .milliseconds(100)), "A press and its click are one"), (nil, "The page spent it")] as [(ContinuousClock.Instant?, String)] {
            tab.userInputAt = stamp
            ExternalApps.offersForTesting = []
            _ = try await tab.web.evaluateJavaScript("document.getElementById('mail').click(); 0")
            try await compatibilityWait { !ExternalApps.offersForTesting.isEmpty }
            XCTAssertEqual(store.tabs.count, count, why)
        }
        // The next click, answered by the page's script a moment later.
        tab.userInputAt = max(.now, press.advanced(by: .seconds(2)))
        _ = try await tab.web.evaluateJavaScript("const later = n => n ? setTimeout(later, 20, n - 1) : document.getElementById('mail').click(); later(5); 0")
        try await compatibilityWait { self.store.tabs.count == count + 1 }

        // Typed in the bar, it loads in the tab it was typed in.
        let typed = try await load("/typed")
        typed.go(mail)
        try await compatibilityWait { typed.web.url == self.opens() }

        // The site moves its own page and is not asked about again; it can let go too.
        try await register(tab, clicked: false, url: "/new?to=%s")
        XCTAssertEqual(opens()?.path, "/new")
        try await register(tab, clicked: false, url: "/newer?to=%s")
        XCTAssertEqual(opens()?.path, "/new", "Once a page")
        try await register(tab, op: "unregister", url: "/new?to=%s")
        XCTAssertNil(opens())
        try await register(tab)
        try await compatibilityWait { self.opens() != nil }

        SiteControl.act(.links("mailto"), on: tab)
        XCTAssertNil(opens(), "Back to the Mac's app")
        XCTAssertEqual(SiteControlModel(tab).rows.first { $0.id == .links("mailto") }?.control, .toggle(false), "and it can be turned on again")
        SiteControl.act(.links("mailto"), on: tab)
        XCTAssertNotNil(opens())
    }

    func testTheLastSiteAllowedHasTheLinks() async throws {
        let first = try await load("/link")
        try await register(first)
        try await compatibilityWait { self.opens()?.host == "127.0.0.1" }
        let second = try await load("/link", host: "localhost")
        try await register(second)
        try await compatibilityWait { self.opens()?.host == "localhost" }
        SiteControl.act(.links("mailto"), on: second)
        XCTAssertNil(opens(), "Taking it back does not bring the first site back")
    }

    func testDontAllowIsRememberedAndAPrivateTabIsNotAsked() async throws {
        answer(.alertThirdButtonReturn)
        let tab = try await load("/link")
        try await register(tab)
        try await compatibilityWait { !DevicesHooks.listed(self.store.profileID).isEmpty }
        try await register(tab)
        XCTAssertEqual(asked.count, 1, "Answered for good")
        XCTAssertNil(opens())
        XCTAssertEqual(DevicesHooks.listed(store.profileID).map(\.text), ["Email links: Blocked"])

        answer(.alertSecondButtonReturn)
        let secret = Tab(isPrivate: true, profileID: store.profileID)
        defer { secret.tearDown() }
        let url = try server.url("/private")
        secret.navigate(to: url)
        try await compatibilityWait { secret.web.url == url && !secret.web.isLoading }
        secret.userInputAt = .now
        let result = try await secret.web.evaluateJavaScript("String(navigator.registerProtocolHandler('mailto', '/private?%s'))") as? String
        XCTAssertEqual(result, "undefined")
        SiteControl.act(.links("mailto"), on: tab)
        XCTAssertEqual(opens()?.path, "/compose")
        XCTAssertNil(ExternalApps.siteHandler(for: mail, tab: secret), "A private tab uses no site")
        XCTAssertTrue(asked.isEmpty)
    }

    func testTheLinkCannotLeaveItsPlaceInTheSitesPage() throws {
        let scope = try XCTUnwrap(SitePermissions.Scope(url: URL(string: "https://mail.example"), profileID: UUID()))
        func address(_ template: String, _ link: String) -> String? {
            ProtocolHandlers.address(template, for: link, scope: scope)?.absoluteString
        }
        XCTAssertEqual(address("https://mail.example/?a=%s&b=%s", "mailto:x&y=#z/'%"), "https://mail.example/?a=mailto%3Ax%26y%3D%23z%2F'%25&b=%25s")
        XCTAssertNil(address("https://elsewhere.example/%s", "mailto:x"))
        XCTAssertNil(address("http://mail.example/%s", "mailto:x"))
        XCTAssertNil(address("https://mail.example/", "mailto:x"))
        XCTAssertTrue(["mailto", "tel", "web+tea"].allSatisfy { ProtocolHandlers.allows($0) })
        XCTAssertFalse(["https", "file", "vane", "javascript", "web+", "web+t1", "web+TEA", "MAILTO", ""].contains { ProtocolHandlers.allows($0) })
    }
}
