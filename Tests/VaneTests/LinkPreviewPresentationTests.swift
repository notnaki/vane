import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class LinkPreviewPresentationTests: XCTestCase {
    func testAHoverSendsNoStrictCookies() throws {
        func cookie(_ name: String, sameSite: HTTPCookieStringPolicy?) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: "bank.test", .path: "/"]
            if let sameSite { properties[.sameSitePolicy] = sameSite.rawValue }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        let sent = Previews.speculative([try cookie("session", sameSite: .sameSiteStrict),
                                         try cookie("prefs", sameSite: .sameSiteLax), try cookie("plain", sameSite: nil)],
                                        for: URL(string: "https://bank.test/")!)
        XCTAssertEqual(sent.map(\.name), ["prefs", "plain"])
    }

    func testAHoverSendsOnlyTheDestinationSitesCookies() throws {
        func cookie(_ name: String, _ domain: String, sameSite: HTTPCookieStringPolicy? = nil) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: "/"]
            if let sameSite { properties[.sameSitePolicy] = sameSite.rawValue }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        let jar = [try cookie("site", ".news.example.com"), try cookie("apex", "example.com"),
                   try cookie("www", "www.example.com", sameSite: .sameSiteLax),
                   try cookie("strict", "example.com", sameSite: .sameSiteStrict),
                   try cookie("bank", ".bank.test"), try cookie("other", "evil-example.com"),
                   try cookie("lookalike", "example.com.evil.test"), try cookie("suffix", "co.uk")]
        XCTAssertEqual(Previews.speculative(jar, for: URL(string: "https://www.example.com/story")!).map(\.name),
                       ["apex", "www"], "Not a sibling subdomain's")
        XCTAssertEqual(Previews.speculative(jar, for: URL(string: "http://bank.test/")!).map(\.name), ["bank"])
        XCTAssertEqual(Previews.speculative([try cookie("uk", ".bbc.co.uk"), try cookie("other", "shop.co.uk")],
                                            for: URL(string: "https://www.bbc.co.uk/news")!).map(\.name), ["uk"])
        XCTAssertEqual(Previews.speculative([try cookie("shared", ".github.io"), try cookie("victim", "victim.github.io")],
                                            for: URL(string: "https://evil.github.io/")!).map(\.name), ["shared"],
                       "Another github.io site's cookies stay home")
    }

    func testAPreviewFollowsOnlyGetLoads() {
        let profile = UUID()
        func policy(_ raw: String, method: String? = "GET", type: WKNavigationType = .other) -> WKNavigationActionPolicy {
            Previews.navigationPolicy(URL(string: raw), profileID: profile, preferences: WKWebpagePreferences(),
                                      method: method, type: type)
        }
        XCTAssertEqual(policy("https://example.com/story"), .allow, "The previewed load itself")
        XCTAssertEqual(policy("https://www.example.com/story?amp=1"), .allow, "A redirect")
        XCTAssertEqual(policy("https://example.com/next", type: .linkActivated), .allow)
        XCTAssertEqual(policy("https://news.example/article"), .allow,
                       "Another site loads, signed out: the store holds only the destination's cookies")
        XCTAssertEqual(policy("https://example.com/post", method: "POST"), .cancel, "A POST is never sent from a hover")
        XCTAssertEqual(policy("https://example.com/form", type: .formSubmitted), .cancel)
        XCTAssertEqual(policy("https://example.com/form", type: .formResubmitted), .cancel)
        XCTAssertEqual(policy("about:blank", method: "POST"), .allow, "Internal unloads stay allowed")
    }

    func testChangedAISettingsRejectCachedSummaryOnRehover() {
        TestEnvironment.prepare()
        let previews = Previews(), tab = vane.Tab(isPrivate: true)
        let enabled = Previews.enabled, mode = BatterySaver.shared.mode
        let revision = UserDefaults.vane.integer(forKey: "aiSettingsRevision")
        Previews.enabled = true; BatterySaver.shared.setMode(.off)
        defer {
            previews.cancel(); tab.tearDown()
            Previews.enabled = enabled; BatterySaver.shared.setMode(mode)
            UserDefaults.vane.set(revision, forKey: "aiSettingsRevision")
        }
        let url = URL(string: "https://example.com/article")!
        previews.request(url, from: tab)
        var cached = Previews.Preview(url: url, title: "Cached article", image: NSImage())
        cached.summary = "Summary from the previous AI settings."
        previews.publish(cached, for: previews.begin())
        previews.cancel()
        previews.request(url, from: tab)
        XCTAssertEqual(previews.preview(for: tab)?.summary, cached.summary,
                       "Unchanged settings should retain the completed preview")
        previews.cancel()
        UserDefaults.vane.set(revision + 1, forKey: "aiSettingsRevision")
        previews.request(url, from: tab)
        XCTAssertEqual(previews.preview(for: tab)?.summary, "",
                       "Disabling or rerouting AI must not revive a previous summary")
        XCTAssertNil(previews.preview(for: tab)?.image, "Settings changes must revalidate the cached preview")
    }

    func testAHalfWrittenSummaryIsNotRememberedForTheNextHover() {
        TestEnvironment.prepare()
        let previews = Previews(), tab = vane.Tab(isPrivate: true)
        let enabled = Previews.enabled, mode = BatterySaver.shared.mode
        Previews.enabled = true; BatterySaver.shared.setMode(.off)
        defer {
            previews.cancel(); tab.tearDown()
            Previews.enabled = enabled; BatterySaver.shared.setMode(mode)
        }
        let url = URL(string: "https://example.com/article")!
        previews.request(url, from: tab)
        var half = Previews.Preview(url: url, title: "Article", image: NSImage())
        half.summary = "The program landed"
        half.summarizing = true
        previews.publish(half, for: previews.begin())
        previews.cancel()
        previews.request(url, from: tab)
        XCTAssertEqual(previews.preview(for: tab)?.summary, "")
        XCTAssertNil(previews.preview(for: tab)?.image, "The page loads again, so its summary can finish")
    }

    func testNavigationDismissesOnlyTheRequestingTabsPreview() throws {
        TestEnvironment.prepare()
        let previews = Previews.shared
        let source = vane.Tab(isPrivate: true), other = vane.Tab(isPrivate: true)
        let enabled = Previews.enabled, mode = BatterySaver.shared.mode
        Previews.enabled = true; BatterySaver.shared.setMode(.off)
        defer {
            previews.cancel(); source.tearDown(); other.tearDown()
            Previews.enabled = enabled; BatterySaver.shared.setMode(mode)
        }
        let otherWeb = other.web
        let otherNavigation = try XCTUnwrap(otherWeb.loadHTMLString("<title>Other tab</title>", baseURL: nil))
        previews.request(URL(string: "https://example.com/article")!, from: source)
        other.webView(otherWeb, didStartProvisionalNavigation: otherNavigation)
        XCTAssertNotNil(previews.preview(for: source), "Another tab's navigation must preserve the hovered card")

        let sourceWeb = source.web
        let sourceNavigation = try XCTUnwrap(sourceWeb.loadHTMLString("<title>New source page</title>", baseURL: nil))
        source.webView(sourceWeb, didStartProvisionalNavigation: sourceNavigation)
        XCTAssertNil(previews.preview(for: source), "Leaving the source document must dismiss its card")
    }

    func testRejectedCachedSessionKeepsTheHoveredLinkPositionOnRetry() async throws {
        TestEnvironment.prepare()
        let profile = ProfileManager.shared.create(name: "Link preview geometry fixture")
        let previews = Previews(sessionObserverFactory: { _, _ in nil })
        let tab = vane.Tab(profileID: profile.id)
        let enabled = Previews.enabled, mode = BatterySaver.shared.mode
        Previews.enabled = true; BatterySaver.shared.setMode(.off)
        defer {
            previews.cancel(); tab.tearDown()
            Previews.enabled = enabled; BatterySaver.shared.setMode(mode)
            Store.forget(profile.id); _ = ProfileManager.shared.delete(profile.id)
        }
        let url = URL(string: "http://127.0.0.1:9/preview")!
        let cached = Previews.Preview(url: url, title: "Unverified cached session", image: NSImage())
        previews.publish(cached, for: previews.begin())
        let rect = CGRect(x: 240, y: 180, width: 120, height: 24)
        // The cached pixels have no verified session snapshot. The real cookie-store
        // read must reject them and restart the request, preserving the link anchor.
        previews.request(url, from: tab, rect: rect)
        try await compatibilityWait { previews.current?.title == "127.0.0.1" }
        XCTAssertNil(previews.current?.image, "The rejected cached pixels must not be presented")
        XCTAssertEqual(previews.linkRect, rect, "Session revalidation must not move the card to the pane origin")
    }

    func testPreviewBelongsOnlyToItsRequestingTabEvenForTheSameURL() {
        TestEnvironment.prepare()
        let previews = Previews(), first = vane.Tab(isPrivate: true), second = vane.Tab(isPrivate: true)
        let enabled = Previews.enabled, mode = BatterySaver.shared.mode
        Previews.enabled = true; BatterySaver.shared.setMode(.off)
        defer {
            previews.cancel(); first.tearDown(); second.tearDown()
            Previews.enabled = enabled; BatterySaver.shared.setMode(mode)
        }
        let url = URL(string: "https://example.com/article")!
        previews.request(url, from: first)
        var preview = Previews.Preview(url: url)
        preview.summary = "The first page's summary."
        previews.publish(preview, for: previews.begin())
        XCTAssertEqual(previews.preview(for: first)?.summary, "The first page's summary.")
        XCTAssertNil(previews.preview(for: second))
        let rect = CGRect(x: 60, y: 80, width: 100, height: 24)
        previews.request(url, from: second, rect: rect)
        XCTAssertNil(previews.preview(for: first))
        XCTAssertEqual(previews.preview(for: second)?.summary, "")
        XCTAssertEqual(previews.linkRect, rect)
        previews.cancel(from: first)
        XCTAssertNotNil(previews.preview(for: second), "A late mouseout from another tab must not dismiss this preview")
        previews.cancel(from: second.id)
        XCTAssertNil(previews.preview(for: second))
    }

    func testLinkCoordinatesRespectPageZoomAndRejectInvalidGeometry() {
        var body: [String: Any] = ["x": 10.0, "y": 20.0, "w": 100.0, "h": 24.0]
        XCTAssertEqual(Previews.rect(from: body, pageZoom: 1.5), .init(x: 15, y: 30, width: 150, height: 36))
        XCTAssertNil(Previews.rect(from: body, pageZoom: 0))
        body["x"] = Double.nan
        XCTAssertNil(Previews.rect(from: body, pageZoom: 1))
        body["x"] = 10.0; body["w"] = -1.0
        XCTAssertNil(Previews.rect(from: body, pageZoom: 1))
    }

}
