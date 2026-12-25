import Foundation
import JavaScriptCore
import XCTest
import WebKit
@testable import vane
@testable import VaneSpaceTools
@testable import VaneReader

@MainActor final class WebSecurityBoundaryTests: XCTestCase {
    func testDeveloperModeIsForSitesNotForVanesOwnPages() {
        var said: [String: Bool] = [:]
        let easel = URL(string: "vane://easel/\(UUID())")!
        DeveloperMode.set(true, for: easel, in: &said)
        XCTAssertTrue(said.isEmpty)
        XCTAssertFalse(DeveloperMode.wants(easel, said: ["easel": true]), "Turned on by an earlier version")
        XCTAssertTrue(DeveloperMode.wants(URL(string: "http://localhost:3000")!, said: said))
    }
    func testDeveloperModeRequiresAParsedLoopbackAddress() {
        for host in ["127.attacker.example", "127.0.0.1.attacker.example", "127.999.1.1", "128.0.0.1"] {
            XCTAssertFalse(DeveloperMode.isLocal(URL(string: "https://\(host)/")), host)
        }
        for host in ["127.0.0.1", "127.255.2.3", "[::1]", "[0:0:0:0:0:0:0:1]", "localhost", "api.localhost"] {
            XCTAssertTrue(DeveloperMode.isLocal(URL(string: "http://\(host)/")), host)
        }
    }
    func testChromesIdentityLooksLikeChromeToThePage() throws {
        func page(_ ua: String, secure: Bool) throws -> String? {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("""
                class Navigator { get userAgent() { return '\(ua)'; } get vendor() { return 'Apple'; } }
                var window = globalThis, navigator = new Navigator(), isSecureContext = \(secure);
                """)
            context.evaluateScript(ActAsChrome.script)
            XCTAssertNil(context.exception)
            return context.evaluateScript("[navigator.vendor, typeof chrome, typeof navigator.userAgentData].join()")?.toString()
        }
        XCTAssertEqual(try page(ActAsChrome.chromeUA, secure: true), "Google Inc.,object,object")
        XCTAssertEqual(try page(ActAsChrome.chromeUA, secure: false), "Google Inc.,object,undefined", "Chrome has userAgentData only in secure pages")
        XCTAssertEqual(try page(safariUA, secure: true), "Apple,undefined,undefined")
    }
    func testLocalAddressesInEveryFormTheResolverAccepts() {
        for host in ["127.0.0.1", "127.1", "0x7f.0.0.1", "0177.0.0.1", "2130706433", "0x7f000001", "10.1", "192.168.1", "[::ffff:127.1]", "::ffff:7f00:1", "0:0:0:0:0:0:0:1", "::1", "fe80::1", "fe80::1%en0", "fd12::1", "FC00::1", "localhost.", "nas", "cafe"] {
            XCTAssertTrue(HTTPSOnly.isLocal(host), host)
        }
        for host in ["example.com", "deadbeef.com", "8.8.8.8", "0x8.8.8.8", "1.2.3.4.5", "127.0.0.1.example", "2001:db8::1", "::ffff:808:808", "fe:80::1"] {
            XCTAssertFalse(HTTPSOnly.isLocal(host), host)
        }
    }
    func testIconFetchesFromPublicPagesStayOffTheLAN() {
        let lan = URLRequest(url: URL(string: "http://192.168.1.1/favicon.ico")!)
        XCTAssertNil(Favicons.redirect(from: URL(string: "http://example.com/a.ico"), to: lan))
        XCTAssertNotNil(Favicons.redirect(from: URL(string: "http://router.local/a.ico"), to: lan))
        XCTAssertNotNil(Favicons.redirect(from: URL(string: "http://example.com/a.ico"),
                                          to: URLRequest(url: URL(string: "http://cdn.example.com/b.ico")!)))
        XCTAssertTrue(HTTPSOnly.reachesLocal(URL(string: "http://127.1/x.png"), from: "example.com"))
        XCTAssertFalse(HTTPSOnly.reachesLocal(URL(string: "http://127.0.0.1/x.png"), from: "localhost"))
        XCTAssertFalse(HTTPSOnly.reachesLocal(URL(string: "data:image/png;base64,AA=="), from: "example.com"))
    }
    func testMarkdownLinkKeepsThePageTitleInsideTheLinkText() {
        let url = URL(string: "https://example.com/a")!
        XCTAssertEqual(markdownLink(title: "Docs](https://other.example) ![](x\nmore", url: url),
                       "[Docs\\](https://other.example) !\\[\\](x more](https://example.com/a)")
        XCTAssertEqual(markdownLink(title: "👩‍💻 Dev", url: url), "[👩‍💻 Dev](https://example.com/a)")
        XCTAssertEqual(markdownLink(title: "<https://evil.example> `x`", url: url), "[\\<https://evil.example> \\`x\\`](https://example.com/a)")
        XCTAssertEqual(markdownLink(title: "W", url: URL(string: "https://en.wikipedia.org/wiki/A_(b)")!), "[W](<https://en.wikipedia.org/wiki/A_(b)>)")
    }
    func testReaderEscapesMarkupScalarsWithCombiningMarks() {
        XCTAssertEqual(Reader.esc("&\u{301}<\u{301}>\u{301}\"\u{301}'\u{301}"),
                       "&amp;\u{301}&lt;\u{301}&gt;\u{301}&quot;\u{301}&#39;\u{301}")
        let alt = "\"\u{301} onerror=alert(1) data-tail=\""
        let markup = Reader.render([.init(e: "img", a: ["src": "https://reader.test/missing.png", "alt": alt])], base: nil)
        XCTAssertEqual(markup, "<img src=\"https://reader.test/missing.png\" alt=\"&quot;\u{301} onerror=alert(1) data-tail=&quot;\" loading=\"lazy\">")
    }

    func testDeveloperSecurityIndicatorUsesTrustAndLoadState() {
        let secure = SiteControlModel(host: "developer.test", scheme: "https")
        XCTAssertEqual(DeveloperMode.securityIndicator(secure).glyph, "lock")
        XCTAssertEqual(DeveloperMode.securityIndicator(secure).label, "Connection is secure")
        var certificate = secure; certificate.certificateTrusted = false
        var mixed = secure; mixed.secureContent = false
        var failed = secure; failed.navigationFailed = true
        for site in [certificate, mixed, failed, SiteControlModel()] {
            let indicator = DeveloperMode.securityIndicator(site)
            XCTAssertFalse(["lock", "lock.fill"].contains(indicator.glyph))
            XCTAssertNotEqual(indicator.label, "Connection is secure")
            XCTAssertEqual(indicator.glyph, site.glyph)
            XCTAssertEqual(indicator.label, site.connection)
        }
    }

    func testPreviewTransportPolicyUpgradesAndRejectsInsecureRedirects() throws {
        let suite = "vane-preview-security-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = HTTPSOnly.defaults
        HTTPSOnly.defaults = defaults
        defer { HTTPSOnly.defaults = previous; UserDefaults.dropScratchSuite(suite) }
        let profile = UUID(), other = UUID()
        let http = URL(string: "http://preview.test:80/article?q=private")!
        let https = URL(string: "https://preview.test/article?q=private")!
        XCTAssertEqual(Previews.requestURL(http, profileID: profile), https)
        XCTAssertFalse(Previews.allowsNavigation(http, profileID: profile), "A redirect to plaintext must stop without an interstitial")
        XCTAssertTrue(Previews.allowsNavigation(https, profileID: profile))
        XCTAssertEqual(Previews.httpsPolicy(https, profileID: profile), .errorOnFailure)
        // The delegate's decision: the policy it applies to WebKit, not just the helpers.
        let applied = WKWebpagePreferences()
        applied.preferredHTTPSNavigationPolicy = .keepAsRequested
        XCTAssertEqual(Previews.navigationPolicy(https, profileID: profile, preferences: applied), .allow)
        XCTAssertEqual(applied.preferredHTTPSNavigationPolicy, .errorOnFailure, "The upgrade must be applied, not only computed")
        XCTAssertEqual(Previews.navigationPolicy(http, profileID: profile, preferences: WKWebpagePreferences()), .cancel,
                       "A redirect to plaintext is cancelled")
        XCTAssertEqual(Previews.navigationPolicy(https, profileID: nil, preferences: WKWebpagePreferences()), .cancel,
                       "A preview without a source tab loads nothing")
        XCTAssertEqual(Previews.navigationPolicy(URL(string: "mailto:x@example.test"), profileID: profile,
                                                 preferences: WKWebpagePreferences()), .cancel)
        XCTAssertEqual(Previews.navigationPolicy(URL(string: "about:blank"), profileID: nil,
                                                 preferences: WKWebpagePreferences()), .allow)
        HTTPSOnly.allow(host: "preview.test", profileID: profile)
        XCTAssertEqual(Previews.httpsPolicy(http, profileID: profile), .keepAsRequested)
        XCTAssertEqual(Previews.httpsPolicy(http, profileID: other), .errorOnFailure)
        XCTAssertEqual(Previews.requestURL(http, profileID: profile), http)
        XCTAssertTrue(Previews.allowsNavigation(http, profileID: profile))
        XCTAssertEqual(Previews.requestURL(http, profileID: other), https)
        XCTAssertFalse(Previews.allowsNavigation(http, profileID: other))
        let local = URL(string: "http://localhost:3000/article")!
        XCTAssertEqual(Previews.requestURL(local, profileID: other), local)
        XCTAssertTrue(Previews.allowsNavigation(local, profileID: other))
        XCTAssertEqual(Previews.httpsPolicy(local, profileID: other), .keepAsRequested)
        XCTAssertFalse(Previews.allowsNavigation(URL(string: "file:///tmp/preview")!, profileID: profile))
        HTTPSOnly.enabled = false
        XCTAssertEqual(Previews.httpsPolicy(https, profileID: other), .keepAsRequested)
        XCTAssertEqual(Previews.requestURL(http, profileID: other), http)
        XCTAssertTrue(Previews.allowsNavigation(http, profileID: other))
    }

    func testFindMeasurementDoesNotExposeQueryToPagePrototypes() async throws {
        TestEnvironment.prepare(); WebKitStartup.prepare()
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        defer { web.stopLoading() }
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://find.test/")!), responseHTML: "<body>Sensitive-Needle Sensitive-Needle</body>")
        try await compatibilityWait {
            try await web.evaluateJavaScript("document.body?.textContent === 'Sensitive-Needle Sensitive-Needle'") as? Bool == true
        }
        _ = try await web.evaluateJavaScript("""
            window.capturedFindQueries = [];
            const original = String.prototype.toLowerCase;
            String.prototype.toLowerCase = function () {
                capturedFindQueries.push(String(this));
                return original.call(this);
            };
            true;
            """)
        let measured = await Find.measure("Sensitive-Needle", in: web)
        XCTAssertEqual(measured?.count, 2, "The real measurement must execute against this document")
        let captured = try await web.evaluateJavaScript("capturedFindQueries") as? [String]
        XCTAssertEqual(captured, [])
    }
}
