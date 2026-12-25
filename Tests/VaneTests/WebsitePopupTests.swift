import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class WebsitePopupTests: XCTestCase {
    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
    }

    func testAPageTheSiteMadeIsNamedByTheSite() {
        func shown(_ raw: String) -> String { WebsitePopupWindow.shownAddress(URL(string: raw)) }
        XCTAssertEqual(shown("blob:https://site.test/1b2c"), "blob:https://site.test")
        XCTAssertEqual(shown("data:text/html,hi"), "data:")
        XCTAssertEqual(shown("https://site.test:8443/a?b"), "https://site.test:8443")
        XCTAssertEqual(shown("about:blank"), "about:blank")
    }

    func testDeletingProfileClosesOnlyItsWebsitePopups() async throws {
        // Never inherit a pending or prohibited policy from an earlier fixture.
        let callerPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(callerPolicy) }
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = ProfileManager(directory: directory, sandboxed: true)
        let victim = manager.create(name: "Delete")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let tab = Tab(popup: config, isPrivate: false, profileID: victim.id)
        let popup = WebsitePopupWindow.open(tab, origin: nil, opener: nil, focus: false)
        let otherConfig = WKWebViewConfiguration()
        otherConfig.websiteDataStore = .nonPersistent()
        let other = Tab(popup: otherConfig, isPrivate: false, profileID: manager.active.id)
        let kept = WebsitePopupWindow.open(other, origin: nil, opener: nil, focus: false)
        let deleted = await manager.deleteAsync(victim.id)
        XCTAssertTrue(deleted)
        XCTAssertNil(tab.existingWeb)
        XCTAssertFalse(popup.window?.isVisible ?? false)
        XCTAssertNotNil(other.existingWeb)
        popup.window?.close(); kept.window?.close()
        try? FileManager.default.removeItem(at: directory)
        try await loop.close()
    }

}

@MainActor final class WebsitePopupWebKitTests: XCTestCase {
    var server: NavigationHTTPFixture!
    var store: TabStore!
    var opener: Tab!
    var host: NSWindow!
    var child: Tab?
    var childWindow: NSWindow?
    var supplied: WKWebViewConfiguration?
    var placement: Popup.Placement?

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
    }

    override func tearDown() async throws {
        childWindow?.close()
        child?.tearDown()
        host?.close()
        store?.tabs.forEach { $0.tearDown() }
        if let store { TabStore.all.removeAll { $0 === store } }
        server.stop()
        child = nil; childWindow = nil; opener = nil; store = nil; host = nil; server = nil
    }

    func prepare(isPrivate: Bool, html: String) async throws {
        store = TabStore(isPrivate: isPrivate, urls: [], profileID: UUID(), session: [])
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.applicationNameForUserAgent = "PopupFixture"
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        opener = Tab(popup: config, isPrivate: isPrivate, profileID: store.profileID)
        store.adoptBeside(opener, opener: nil, focus: true)
        host = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 800, height: 600),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = opener.web
        store.window = host
        host.makeKeyAndOrderFront(nil)
        let route = try XCTUnwrap(opener.onPopup)
        opener.onPopup = { [unowned self] configuration, placement, features in
            self.supplied = configuration
            self.placement = placement
            let web = route(configuration, placement, features)
            self.child = web?.uiDelegate as? Tab
            self.childWindow = web?.window
            return web
        }
        server.pages["/opener"] = """
        <title>Originating page</title><style>body{margin:0}button,a{display:block;width:200px;height:50px}</style>
        <script>window.received='';addEventListener('message',e=>{if(e.origin===location.origin) received=e.data});</script>
        \(html)
        """
        opener.go(try server.url("/opener"))
        try await compatibilityWait { self.opener.title == "Originating page" && !self.opener.loading }
    }

    func clickFirstControl() async throws {
        // Each click is new input: a page gets one pop-up per click (Popup.firstForInput).
        AutoDownloads.lastInput += 1
        opener.userInputAt = .now    // stands in for a click
        _ = try await opener.web.evaluateJavaScript("document.querySelector('button,a').click(); void 0")
        try await compatibilityWait { self.child != nil }
    }

    func testPrivatePopupCrossOriginRedirectSharesCookiesAndManualCancelCanRetry() async throws {
        server.redirects["/authorize"] = try server.url("/provider", host: "localhost")
        server.pages["/provider"] = "<title>Provider challenge</title>Challenge"
        server.redirects["/approve"] = try server.url("/callback")
        server.pages["/callback"] = """
        <title>Callback</title><script>
        document.cookie='session=synthetic; path=/; SameSite=Lax';
        opener.postMessage(document.cookie.includes('openerCookie=yes') ? 'complete' : 'missing-cookie',location.origin);
        window.close();
        </script>
        """
        try await prepare(isPrivate: true, html: """
        <button onclick="window.child=window.open('/authorize','auth','width=451,height=600')">Sign in</button>
        """)
        _ = try await opener.web.evaluateJavaScript("document.cookie='openerCookie=yes; path=/'")
        try await clickFirstControl()
        let first = try XCTUnwrap(child)
        let firstWindow = try XCTUnwrap(childWindow)
        try await compatibilityWait { first.title == "Provider challenge" }
        XCTAssertEqual(placement, .window)
        XCTAssertTrue(first.isPrivate)
        XCTAssertEqual(first.profileID, Profile.incognito.id)
        XCTAssertTrue(first.web.configuration.websiteDataStore === opener.web.configuration.websiteDataStore)
        XCTAssertFalse(first.web.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(try XCTUnwrap(firstWindow.contentView).frame.width, 451, accuracy: 1)
        // A private pop-up keeps its address out of the title (Window menu, Dock, Mission Control).
        XCTAssertEqual(firstWindow.title, "Website Popup — Incognito")
        firstWindow.performClose(nil)
        XCTAssertNil(first.existingWeb)
        XCTAssertEqual(store.tabs.map(\.id), [opener.id])
        try await compatibilityWait { try await self.opener.web.evaluateJavaScript("window.child.closed") as? Bool == true }
        child = nil
        try await clickFirstControl()
        let second = try XCTUnwrap(child)
        let window = try XCTUnwrap(childWindow)
        try await compatibilityWait { second.title == "Provider challenge" }
        _ = try await second.web.evaluateJavaScript("location.href='/approve'; void 0")
        try await compatibilityWait { !window.isVisible && second.existingWeb == nil }
        try await compatibilityWait { try await self.opener.web.evaluateJavaScript("received === 'complete' && document.cookie.includes('session=synthetic')") as? Bool == true }
        XCTAssertEqual(opener.web.url, try server.url("/opener"))
        let other = Tab(isPrivate: true)
        defer { other.tearDown() }
        XCTAssertFalse(other.web.configuration.websiteDataStore === opener.web.configuration.websiteDataStore)
        XCTAssertFalse(opener.history.recent().contains { $0.url == (try? server.url("/provider", host: "localhost").absoluteString) })
    }

    /// Clicks are counted in the window they were made in.
    func testATabOpenedFromAPopupBelongsToThePopup() async throws {
        server.pages["/window"] = "<title>Window</title>"
        try await prepare(isPrivate: false, html: "<button onclick=\"window.open('/window','w','width=451,height=600')\">Open</button>")
        try await clickFirstControl()
        let popup = try XCTUnwrap(child)
        XCTAssertEqual(placement, .window)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = popup.onPopup?(config, .tab(focus: false), WKWindowFeatures())
        let tab = try XCTUnwrap(web?.uiDelegate as? Tab)
        XCTAssertTrue(store.tabs.contains { $0 === tab })
        XCTAssertTrue(tab.extensionParent === popup)
    }

}
