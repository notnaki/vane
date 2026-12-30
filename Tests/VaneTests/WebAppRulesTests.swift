import Foundation
import JavaScriptCore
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

    /// The script in a bare JSContext, and what the Dock icon would show for each call.
    func testASitesAppBadgeReadsAsInChrome() throws {
        func page(secure: Bool) throws -> JSContext {
            let context = try XCTUnwrap(JSContext())
            context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "exception") }
            context.evaluateScript("""
                var isSecureContext = \(secure), posted = [], errors = [];
                class Navigator {}
                var navigator = new Navigator();
                var webkit = {messageHandlers: {\(WebAppRules.badgeMessage): {postMessage(m) { posted.push(m); }}}};
                """)
            context.evaluateScript(WebAppRules.badgeScript)
            return context
        }
        let context = try page(secure: true)
        for (call, label) in [("setAppBadge(5)", "5"), ("setAppBadge()", "•"), ("setAppBadge(undefined)", "•"),
                              ("setAppBadge(99)", "99"), ("setAppBadge(100)", "99+"), ("setAppBadge('7')", "7"), ("setAppBadge(1.9)", "1"),
                              ("setAppBadge(0)", nil), ("setAppBadge(null)", nil), ("clearAppBadge()", nil)] as [(String, String?)] {
            context.evaluateScript("posted = []; navigator.\(call).catch(e => errors.push(e.name));")
            let sent = try XCTUnwrap(context.objectForKeyedSubscript("posted")?.toArray(), call)
            XCTAssertEqual(sent.count, 1, call)
            XCTAssertEqual(sent.first.flatMap { WebAppRules.badgeLabel($0) }, label, call)
        }
        context.evaluateScript("""
            posted = [];
            for (const bad of [-1, NaN, 'x', Infinity, Symbol()]) navigator.setAppBadge(bad).catch(e => errors.push(e.name));
            navigator.setAppBadge.call({}, 1).catch(e => errors.push(e.name));
            """)
        XCTAssertEqual(context.evaluateScript("posted.length + ' ' + errors")?.toString(),
                       "0 " + Array(repeating: "TypeError", count: 6).joined(separator: ","))
        XCTAssertEqual(context.evaluateScript("Object.keys(Navigator.prototype) + ' ' + navigator.setAppBadge.length")?.toString(),
                       "setAppBadge,clearAppBadge 0")
        XCTAssertEqual(try page(secure: false).evaluateScript("typeof navigator.setAppBadge")?.toString(), "undefined")
        // A page can post what it likes past the script.
        for junk in ["12", -3, Double.nan, ["n": 1]] as [Any] { XCTAssertNil(WebAppRules.badgeLabel(junk)) }
        XCTAssertEqual(WebAppRules.badgeLabel(Double.infinity), "99+")
    }

    func testLinksOnAPageTheSiteMovedToStayInTheApp() {
        let scope = u("https://twitter.com/")
        func stays(_ url: String, on page: String?) -> Bool {
            WebAppRules.staysInApp(u(url), scope: scope, page: page.map { u($0) })
        }
        XCTAssertTrue(stays("https://twitter.com/home", on: "https://twitter.com/"))
        XCTAssertFalse(stays("https://x.com/home", on: "https://twitter.com/"))
        XCTAssertFalse(stays("https://x.com/home", on: nil))
        // The old address now leads to x.com.
        XCTAssertTrue(stays("https://x.com/home", on: "https://x.com/"))
        XCTAssertTrue(stays("https://twitter.com/home", on: "https://x.com/"))
        XCTAssertFalse(stays("https://example.com/", on: "https://x.com/"))
        XCTAssertFalse(stays("http://x.com/home", on: "https://x.com/"))
        XCTAssertFalse(stays("https://example.com/", on: "about:blank"))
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

    func testLegacyBundleIDIsStablePerSiteAndProfile() {
        let a = WebAppRules.legacyBundleID(scope: u("https://youtube.com/"), profile: "p1")
        XCTAssertEqual(a, WebAppRules.legacyBundleID(scope: u("https://youtube.com/"), profile: "p1"))
        XCTAssertNotEqual(a, WebAppRules.legacyBundleID(scope: u("https://youtube.com/"), profile: "p2"))
        XCTAssertTrue(a.hasPrefix(WebAppRules.bundlePrefix))
        XCTAssertEqual(a.count, WebAppRules.bundlePrefix.count + 12)
    }

    func testFileNamesAreSafe() {
        XCTAssertEqual(WebAppRules.fileName("a/b:c"), "abc")
        XCTAssertEqual(WebAppRules.fileName(""), "Web App")
        XCTAssertEqual(WebAppRules.fileName("  ..x "), "x")
        XCTAssertEqual(WebAppRules.fileName("../.."), "Web App")
        for name in [".\u{301}Mail", ". .Mail", ".\u{200B}.Mail", "\u{202E}.Mail"] { XCTAssertEqual(WebAppRules.fileName(name), "Mail") }
        XCTAssertFalse(WebAppRules.fileName("Notes/\u{301}x").unicodeScalars.contains("/"))
        XCTAssertEqual(WebAppRules.fileName(String(repeating: "y", count: 100)).count, 60)
    }

    func testCookieDomainsIncludeTheSignInSite() {
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "www.youtube.com"), ["youtube.com", "google.com"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "news.bbc.co.uk"), ["bbc.co.uk"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "linear.app"), ["linear.app"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "192.168.0.5"), ["192.168.0.5"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "www.foo.github.io"), ["foo.github.io"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "x.vercel.app"), ["x.vercel.app"])
        XCTAssertEqual(WebAppRules.cookieDomains(scopeHost: "x.centralus.2.azurestaticapps.net"), ["x.centralus.2.azurestaticapps.net"])
        let domains = WebAppRules.cookieDomains(scopeHost: "youtube.com")
        XCTAssertTrue(WebAppRules.cookieMatches(".accounts.google.com", domains: domains))
        XCTAssertTrue(WebAppRules.cookieMatches("youtube.com", domains: domains))
        XCTAssertFalse(WebAppRules.cookieMatches("notyoutube.com", domains: domains))
        XCTAssertFalse(WebAppRules.cookieMatches("github.com", domains: domains))
        for (link, scope, stays) in [("https://accounts.google.com/ServiceLogin", "https://www.youtube.com/", true),
                                     ("https://docs.google.com/", "https://mail.google.com/", false),
                                     ("https://login.example.com/", "https://app.example.com/", true),
                                     ("https://accounts.google.com/", "https://linear.app/", false),
                                     ("https://github.com/login/oauth/authorize?client_id=x", "https://linear.app/", false),
                                     ("https://accounts.google.com.evil.com/", "https://www.youtube.com/", false)] {
            XCTAssertEqual(WebAppRules.signsIn(u(link), scope: u(scope)), stays, link)
        }
        for (link, stays) in [("https://github.com/login/oauth/authorize?client_id=x&state=y", true),
                              ("https://idp.example/sso?SAMLRequest=x", true), ("http://idp.example/sso?SAMLRequest=x", false),
                              ("https://cas.example/login?service=https%3A%2F%2Flinear.app%2Fback", true),
                              ("https://github.com/login?ref=client_id", false), ("https://github.blog/", false),
                              ("https://notlinear.app/", false), ("https://idp.example/?ref=notlinear.app", false)] {
            XCTAssertEqual(WebAppRules.signsIn(u(link), scope: u("https://linear.app/"), redirectedFrom: u("https://linear.app/login/github")), stays, link)
        }
        for (from, stays) in [("https://linear.app/login?next=https%3A%2F%2Flinear.app%2Fhome", true),
                              ("https://linear.app/go?to=https%3A%2F%2Fsite.example%2F%3Fclient_id%3D1", false),
                              ("https://linear.app/go?to=site.example", false), ("https://linear.app/go?to=%53ite.example", false),
                              ("https://linear.app/go?to=https://site.example%5C.linear.app/", false), ("https://linear.app/go?to=https%253A%252F%252Fother.example", false)] {
            XCTAssertEqual(WebAppRules.signsIn(u("https://site.example/?client_id=1"), scope: u("https://linear.app/"), redirectedFrom: u(from)), stays, from)
        }
        XCTAssertFalse(WebAppRules.asksToSignIn(u("https://twitter.com/intent/tweet?url=https%3A%2F%2Flinear.app%2Fa")), "sharing the app's page")
        for (link, scope) in [("https://login.linear.app/", "https://linear.app/"), ("https://accounts.google.com/x", "https://www.youtube.com/")] {
            XCTAssertNil(WebAppRules.ownLink(u(link), sentTo: u("https://idp.example/?SAMLRequest=1"), scope: u(scope)), link)
        }
        // The sign-in host's own steps, and one of its links that signs in at another site.
        let start = u("https://accounts.google.com/a")
        XCTAssertEqual(WebAppRules.ownLink(start, sentTo: u("https://accounts.google.com/b"), scope: u("https://mail.google.com/")), start)
        XCTAssertFalse(WebAppRules.signsIn(u("https://accounts.google.com/o/saml2/initsso?idpid=1&spid=2"), scope: u("https://mail.google.com/")))
        // The app's own host has the sign-in's in it, and its link the way back.
        let gist = u("https://gist.github.com/"), signIn = u("https://github.com/login/oauth/authorize?client_id=1")
        XCTAssertNil(WebAppRules.ownLink(u("https://gist.github.com/auth?to=https://www.github.com/x"), sentTo: signIn, scope: gist))
        // Through another host of the site, and through a stranger's.
        for (hop, signsIn) in [("https://www.linear.app/sso", true), ("https://evil.example/r", false), ("https://linear.app.evil.example/r", false)] {
            let link = WebAppRules.ownLink(u("https://linear.app/go"), sentTo: u(hop), scope: u("https://linear.app/"))!
            XCTAssertEqual(WebAppRules.ownLink(link, sentTo: u("https://idp.example/?client_id=1"), scope: u("https://linear.app/")) == nil, signsIn, hop)
        }
    }

    func testNewBundleIDIsRandom128BitHex() {
        let prefix = WebAppRules.bundlePrefix
        let a = WebAppRules.newBundleID(), b = WebAppRules.newBundleID()
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix(prefix))
        XCTAssertEqual(a.count, prefix.count + 32)
        XCTAssertTrue(a.dropFirst(prefix.count).allSatisfy { "0123456789abcdef".contains($0) })
    }

    func testRouteTakesTheLongestScope() {
        let apps: [(scope: URL, id: String, profile: String?)] =
            [(u("https://example.com/"), "root", nil), (u("https://example.com/app/"), "app", nil)]
        XCTAssertEqual(WebAppRules.route(u("https://example.com/app/x"), apps: apps), "app")
        XCTAssertEqual(WebAppRules.route(u("https://example.com/blog"), apps: apps), "root")
        XCTAssertNil(WebAppRules.route(u("https://other.com/"), apps: apps))
        // The same site from two profiles, nested under a root app: a tab's link only goes to
        // an app made from the tab's own profile, whatever order the folder lists them in.
        let app = u("https://ex.com/app/"), root = u("https://ex.com/")
        let personal = "personal-app", work = "work-app", rootID = "personal-root"
        let p: [(scope: URL, id: String, profile: String?)] =
            [(root, rootID, "personal"), (app, work, "work"), (app, personal, "personal")]
        for apps in [p, p.reversed()] {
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

    func testHandOffTakesOnlyTheAppsOwnSitesCookies() throws {
        func cookie(_ domain: String) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.name: "a", .value: "b", .domain: domain, .path: "/"]))
        }
        let json = try XCTUnwrap(WebAppRules.encodeCookies([cookie(".youtube.com"), cookie(".google.com"),
                                                            cookie("github.com"), cookie(".bank.example")]))
        let kept = WebAppRules.decodeCookies(json, scope: u("https://www.youtube.com/")).map(\.domain)
        XCTAssertEqual(kept, [".youtube.com", ".google.com"])
        XCTAssertEqual(WebAppRules.decodeCookies(json, scope: u("https://linear.app/")).count, 0)
    }

    func testOriginLabelOnlyOutsideTheScope() {
        let scope = u("https://example.com/app/")
        XCTAssertNil(WebAppRules.originLabel(u("https://example.com/app/inbox"), scope: scope))
        XCTAssertEqual(WebAppRules.originLabel(u("https://Accounts.Google.com/x"), scope: scope), "accounts.google.com")
        XCTAssertEqual(WebAppRules.originLabel(u("https://example.com/other"), scope: scope), "example.com")
        XCTAssertEqual(WebAppRules.originLabel(u("data:text/html,hi"), scope: scope), "data:")
        let long = "https://a.example.com." + String(repeating: "x", count: 60) + ".long.example/"
        XCTAssertTrue(WebAppRules.hostLabel(u(long)).hasPrefix("…"))
        XCTAssertTrue(WebAppRules.hostLabel(u(long)).hasSuffix(".long.example"))
    }

    func testFullscreenNoticeNamesThePageAndTheWayOut() {
        XCTAssertEqual(WebAppRules.fullscreenNotice(u("https://Example.com/watch?v=1")),
                       "Full screen · Browsing example.com · Press Esc to exit")
        XCTAssertEqual(WebAppRules.fullscreenNotice(nil), "Full screen · Press Esc to exit")
        XCTAssertEqual(WebAppRules.pointerNotice(u("https://Example.com/game?v=1")), "example.com hid your pointer · Press Esc to show it")
        XCTAssertEqual(WebAppRules.pointerNotice(nil), "This page hid your pointer · Press Esc to show it")
    }

    func testDialogsNameTheAskingSiteAndKeepTheirTextShort() {
        let page = u("https://example.com/app/")
        XCTAssertEqual(WebAppRules.dialogTitle(host: "Example.com", mainFrame: true, page: page), "example.com says")
        XCTAssertEqual(WebAppRules.dialogTitle(host: "ads.example", mainFrame: false, page: page),
                       "An embedded page on “example.com” (from “ads.example”) says")
        XCTAssertEqual(WebAppRules.dialogTitle(host: "", mainFrame: false, page: nil), "An embedded page says")
        XCTAssertEqual(WebAppRules.dialogTitle(host: "", mainFrame: true, page: page), "A page with an opaque origin says")
        XCTAssertEqual(WebAppRules.dialogText("Delete?\nReally?"), "Delete?\nReally?")
        XCTAssertEqual(WebAppRules.dialogText(String(repeating: "\n", count: 500)), String(repeating: "\n", count: 23) + "…")
        XCTAssertEqual(WebAppRules.dialogText(String(repeating: "x", count: 5000)).count, 1025)
    }

    func testASearchHandedToVaneKeepsItsWords() throws {
        let words = "Gr\u{FC}\u{DF}e & a+b = c? 100%\n#x"
        XCTAssertEqual(WebAppRules.searchText(try XCTUnwrap(WebAppRules.searchRequest(words))), words)
        XCTAssertNil(WebAppRules.searchText(u("https://example.com/?q=x")))
        XCTAssertNil(WebAppRules.searchText(u("https://search.vane.invalid.example.com/?q=x")))
    }
}
