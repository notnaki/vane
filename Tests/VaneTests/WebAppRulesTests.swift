import Foundation
import XCTest
@testable import VaneCore

final class WebAppRulesTests: XCTestCase {
    private func u(_ s: String) -> URL { URL(string: s)! }

    func testScopeNeverLeaksToLookalikeHostsOrOtherPorts() {
        let scope = u("https://youtube.com/")
        XCTAssertTrue(WebAppRules.inScope(u("https://youtube.com/watch?v=1"), scope: scope))
        XCTAssertTrue(WebAppRules.inScope(u("https://YouTube.com"), scope: scope))
        XCTAssertFalse(WebAppRules.inScope(u("https://youtube.com.evil.com/"), scope: scope))
        XCTAssertFalse(WebAppRules.inScope(u("https://m.youtube.com/"), scope: scope))
        XCTAssertFalse(WebAppRules.inScope(u("http://youtube.com/"), scope: scope))
        XCTAssertFalse(WebAppRules.inScope(u("https://youtube.com:8443/"), scope: scope))
        XCTAssertTrue(WebAppRules.inScope(u("https://youtube.com:443/x"), scope: scope))
        let app = u("https://example.com/app/")
        XCTAssertTrue(WebAppRules.inScope(u("https://example.com/app/inbox"), scope: app))
        XCTAssertFalse(WebAppRules.inScope(u("https://example.com/other"), scope: app))
        XCTAssertFalse(WebAppRules.inScope(u("https://example.com/apple"), scope: app))
        XCTAssertFalse(WebAppRules.inScope(u("https://example.com/app-store"), scope: app))
        XCTAssertFalse(WebAppRules.inScope(u("https://example.com/app/../admin"), scope: app))
        XCTAssertTrue(WebAppRules.inScope(u("https://example.com/app"), scope: u("https://example.com/app")))
        XCTAssertTrue(WebAppRules.inScope(u("https://example.com/app/x"), scope: u("https://example.com/app")))
        XCTAssertFalse(WebAppRules.inScope(u("https://example.com/apple"), scope: u("https://example.com/app")))
    }

    func testAnAttachmentDownloadsEvenWhenWebKitCanShowIt() throws {
        func response(_ disposition: String?) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: u("https://example.com/report.pdf"), statusCode: 200, httpVersion: nil,
                                          headerFields: disposition.map { ["content-disposition": $0] }))
        }
        XCTAssertTrue(WebAppRules.downloads(try response("Attachment; filename=report.pdf"), canShow: true))
        XCTAssertFalse(WebAppRules.downloads(try response("inline"), canShow: true))
        XCTAssertFalse(WebAppRules.downloads(try response(nil), canShow: true))
        XCTAssertTrue(WebAppRules.downloads(try response(nil), canShow: false))
    }

    func testScopeFromManifestStaysOnTheStartOrigin() {
        let start = u("https://mail.example.com/app/inbox")
        XCTAssertEqual(WebAppRules.scope(start: start, manifestScope: "/app/"), u("https://mail.example.com/app/"))
        XCTAssertEqual(WebAppRules.scope(start: start, manifestScope: "https://evil.com/"), u("https://mail.example.com/"))
        XCTAssertEqual(WebAppRules.scope(start: start, manifestScope: nil), u("https://mail.example.com/"))
        // Relative scopes resolve against the manifest, not the start url.
        XCTAssertEqual(WebAppRules.scope(start: u("https://x.com/app/home/"), manifestScope: "./",
                                         manifestURL: u("https://x.com/app/manifest.json")), u("https://x.com/app/"))
        // A scope that does not contain the start url falls back to the origin.
        XCTAssertEqual(WebAppRules.scope(start: start, manifestScope: "/elsewhere/"), u("https://mail.example.com/"))
    }

    func testBundleIDIsStablePerSiteAndProfile() {
        let a = WebAppRules.bundleID(scope: u("https://youtube.com/"), profile: "p1")
        XCTAssertEqual(a, WebAppRules.bundleID(scope: u("https://youtube.com/"), profile: "p1"))
        XCTAssertNotEqual(a, WebAppRules.bundleID(scope: u("https://youtube.com/"), profile: "p2"))
        XCTAssertTrue(a.hasPrefix(WebAppRules.bundlePrefix))
        XCTAssertEqual(a.count, WebAppRules.bundlePrefix.count + 12)
    }

    func testFileNamesAreSafe() {
        XCTAssertEqual(WebAppRules.fileName("a/b:c"), "abc")
        XCTAssertEqual(WebAppRules.fileName(""), "Web App")
        XCTAssertEqual(WebAppRules.fileName("  ..x "), "x")
        XCTAssertEqual(WebAppRules.fileName("../.."), "Web App")
        XCTAssertEqual(WebAppRules.fileName(String(repeating: "y", count: 100)).count, 60)
    }

    func testCookieDomainsIncludeTheSignInSite() {
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "www.youtube.com"), ["youtube.com", "google.com"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "news.bbc.co.uk"), ["bbc.co.uk"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "linear.app"), ["linear.app"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "192.168.0.5"), ["192.168.0.5"])
        let domains = WebAppRules.cookieDomains(scopeHost: "youtube.com")
        XCTAssertTrue(WebAppRules.cookieMatches(".accounts.google.com", domains: domains))
        XCTAssertTrue(WebAppRules.cookieMatches("youtube.com", domains: domains))
        XCTAssertFalse(WebAppRules.cookieMatches("notyoutube.com", domains: domains))
        XCTAssertFalse(WebAppRules.cookieMatches("github.com", domains: domains))
        for (link, scope, stays) in [("https://accounts.google.com/ServiceLogin", "https://www.youtube.com/", true),
                                     ("https://docs.google.com/", "https://mail.google.com/", false),
                                     ("https://login.example.com/", "https://app.example.com/", true),
                                     ("https://accounts.google.com/", "https://linear.app/", false),
                                     ("https://accounts.google.com.evil.com/", "https://www.youtube.com/", false)] {
            XCTAssertEqual(WebAppRules.signsIn(u(link), scope: u(scope)), stays, link)
        }
    }

    func testRouteTakesTheLongestScope() {
        let apps = [(scope: u("https://example.com/"), id: "root"), (scope: u("https://example.com/app/"), id: "app")]
        XCTAssertEqual(WebAppRules.route(u("https://example.com/app/x"), apps: apps), "app")
        XCTAssertEqual(WebAppRules.route(u("https://example.com/blog"), apps: apps), "root")
        XCTAssertNil(WebAppRules.route(u("https://other.com/"), apps: apps))
        // The same site from two profiles, nested under a root app: a tab's link only goes to
        // an app made from the tab's own profile, whatever order the folder lists them in.
        let app = u("https://ex.com/app/"), root = u("https://ex.com/")
        let personal = WebAppRules.bundleID(scope: app, profile: "personal")
        let work = WebAppRules.bundleID(scope: app, profile: "work")
        let rootID = WebAppRules.bundleID(scope: root, profile: "personal")
        for apps in [[(scope: root, id: rootID), (scope: app, id: work), (scope: app, id: personal)],
                     [(scope: app, id: personal), (scope: app, id: work), (scope: root, id: rootID)]] {
            XCTAssertEqual(WebAppRules.route(u("https://ex.com/app/x"), apps: apps, profile: "personal"), personal)
            XCTAssertEqual(WebAppRules.route(u("https://ex.com/app/x"), apps: apps, profile: "work"), work)
            XCTAssertNil(WebAppRules.route(u("https://ex.com/blog"), apps: apps, profile: "work"),
                         "the only app for this page is signed in as somebody else")
            XCTAssertEqual(WebAppRules.route(u("https://ex.com/blog"), apps: apps, profile: "personal"), rootID)
            XCTAssertEqual(WebAppRules.route(u("https://ex.com/blog"), apps: apps), rootID, "a link from another app")
        }
    }

    func testCookiesRoundTripThroughTheHandOffFormat() throws {
        // Within the 400-day cap Foundation puts on cookie lifetimes.
        let expires = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 30 * 86_400).rounded())
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "SID", .value: "abc", .domain: ".google.com",
                                                           .path: "/", .secure: "TRUE", .expires: expires]))
        let back = WebAppRules.decodeCookies(try XCTUnwrap(WebAppRules.encodeCookies([cookie])))
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back.first?.name, "SID")
        XCTAssertEqual(back.first?.value, "abc")
        XCTAssertEqual(back.first?.domain, ".google.com")
        XCTAssertEqual(back.first?.isSecure, true)
        XCTAssertEqual(back.first?.expiresDate, expires)
    }
}
