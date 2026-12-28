import Foundation
import WebKit
import XCTest
@testable import vane

@MainActor final class HTTPSOnlySessionTests: XCTestCase {
    private var originalDefaults: UserDefaults!
    private var suite: String!
    private let normal = UUID()
    private let other = UUID()
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let http = URL(string: "http://probe.example/path")!
    private let https = URL(string: "https://probe.example/path")!
    private let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

    override func setUp() async throws {
        TestEnvironment.prepare()
        suite = "vane.https-session-tests.\(UUID())"
        originalDefaults = HTTPSOnly.defaults
        HTTPSOnly.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        HTTPSOnly.enabled = true
        HTTPSOnly.forgetAll()
        HTTPSOnly.forgetLoopState()
    }

    override func tearDown() async throws {
        HTTPSOnly.forgetAll()
        HTTPSOnly.forgetLoopState()
        HTTPSOnly.defaults = originalDefaults
        UserDefaults.dropScratchSuite(suite)
    }

    private var isolationPairs: [(UUID, UUID)] {
        [(normal, Profile.incognito.id), (Profile.incognito.id, normal), (normal, other)]
    }

    func testExceptionsAreSealedAndExpireAfterAWeek() {
        let clock = CertificateTrust.now
        var time = Date.now
        CertificateTrust.now = { time }
        defer { CertificateTrust.now = clock }
        HTTPSOnly.allow(host: "probe.example", profileID: normal)
        XCTAssertTrue(HTTPSOnly.isExcepted(host: "probe.example", profileID: normal))
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "probe.example", profileID: other), "Sealed to its profile")
        HTTPSOnly.defaults.set(["planted.example": "9999999999|forged"], forKey: HTTPSOnly.key(normal))
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "planted.example", profileID: normal), "Not written by Vane")
        HTTPSOnly.defaults.set(["legacy.example"], forKey: HTTPSOnly.key(other))
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "legacy.example", profileID: other), "An old plain list is not read")
        HTTPSOnly.allow(host: "probe.example", profileID: normal)
        time += CertificateTrust.lifetime + 1
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "probe.example", profileID: normal), "Expired after a week")
    }

    func testTheInterstitialOffersGoBackOnlyWhenThereIsSomewhereToGo() async throws {
        let web = WKWebView(), sentinel = try XCTUnwrap(HTTPSOnly.sentinel(for: http))
        func offered() -> Bool { HTTPSOnly.interstitial(for: http, sentinel: sentinel, in: web).contains("Go Back</button>") }
        func show(_ url: URL) async throws {
            web.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<p>\(url)</p>")
            try await compatibilityWait { web.url == url && !web.isLoading }
        }
        XCTAssertFalse(offered(), "A new tab has no page behind it")
        try await show(http)
        XCTAssertFalse(offered(), "The same address again replaces its entry")
        try await show(try XCTUnwrap(URL(string: "https://first.example/")))
        XCTAssertTrue(offered())
        let fresh = WKWebView()
        let first = try XCTUnwrap(URL(string: "https://first.example/"))
        fresh.loadSimulatedRequest(URLRequest(url: first), responseHTML: "<p>first</p>")
        try await compatibilityWait { fresh.url == first && !fresh.isLoading }
        XCTAssertFalse(fresh.canGoBack)
        XCTAssertTrue(HTTPSOnly.interstitial(for: http, sentinel: sentinel, in: fresh).contains("Go Back</button>"))
        fresh.loadSimulatedRequest(URLRequest(url: http), responseHTML: "<p>interstitial</p>")
        try await compatibilityWait { fresh.url == self.http && !fresh.isLoading }
        XCTAssertTrue(fresh.canGoBack, "The page on screen is what the interstitial goes back to")
    }

    func testOnlyTheTabFollowingAPortalCheckSkipsTheUpgrade() {
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, portal: true, now: now), .allow)
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now), .upgrade(https),
                       "every other tab keeps HTTPS-Only while a portal is suspected")
    }

    func testOnlyABounceIsMistakenForABrokenHTTPSSite() {
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, fresh: true, now: now), .upgrade(https))
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, fresh: true, now: now), .upgrade(https),
                       "a second tab opening the same site has not been bounced")
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, clicked: true, now: now), .upgrade(https),
                       "clicking the link again is not a bounce either")
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now), .block(http))
        HTTPSOnly.forgetLoopState()
        for _ in 0..<3 {
            _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, clicked: true, now: now)
            HTTPSOnly.noteCommitted(https, profileID: normal, now: now)
        }
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, clicked: true, now: now), .block(http),
                       "a page that keeps clicking its way back to http is a loop")
    }

    func testAHostThatOnlyRedirectsAnsweredHTTPSAsWell() {
        let www = URL(string: "https://www.probe.example/")!
        for round in 0..<3 {
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now), .upgrade(https),
                           "round \(round): it answered with a redirect to a page that loaded")
            HTTPSOnly.noteCommitted(www, upgraded: ["probe.example"], profileID: normal, now: now)
        }
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now), .block(http),
                       "pages that keep sending each other back to http are a loop")
    }

    func testANameTypedWithoutASchemeIsOfferedHTTPWhenHTTPSDoesNotAnswer() throws {
        func typed(_ text: String) throws -> (url: URL, upgraded: Bool) {
            HTTPSOnly.typed(text, target: try XCTUnwrap(Search.url(for: text)), profileID: normal)
        }
        func offered(typed: Bool) -> URL? { HTTPSOnly.downgradeOffer(after: timeout, url: https, typed: typed, profileID: normal, now: now) }
        let name = try typed("probe.example/path")
        XCTAssertEqual(name.url, https)
        XCTAssertTrue(name.upgraded)
        XCTAssertFalse(try typed("https://probe.example/path").upgraded, "https was asked for by name")
        XCTAssertFalse(try typed("github.com").upgraded, "it asked for https only")
        XCTAssertFalse(try typed("two words").upgraded, "the search engine was not typed")
        XCTAssertEqual(offered(typed: true), http)
        XCTAssertNil(offered(typed: false), "another load of the site was never upgraded")
        HTTPSOnly.enabled = false
        XCTAssertNil(offered(typed: true), "a server that never answers is not waited for twice")
        let refused = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        XCTAssertEqual(HTTPSOnly.downgradeOffer(after: refused, url: https, typed: true, profileID: normal, now: now), http)
        HTTPSOnly.enabled = true
        HTTPSOnly.allow(host: "probe.example", profileID: normal)
        XCTAssertEqual(try typed("probe.example/path").url, http, "already agreed to")
        HTTPSOnly.forget(host: "probe.example", profileID: normal)
        HTTPSOnly.noteCommitted(https, profileID: normal, now: now)
        XCTAssertNil(offered(typed: true), "it has a page on https")
    }

    func testUpgradeAttemptsStayWithinTheirBrowsingSession() {
        for (source, destination) in isolationPairs {
            HTTPSOnly.forgetLoopState()
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .upgrade(https))
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: destination, now: now), .upgrade(https),
                           "A different session must make its own observable HTTPS request")
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .block(http))
        }
    }

    func testConnectionFailuresAreAttributedOnlyToTheSessionThatUpgraded() {
        for (source, destination) in isolationPairs {
            HTTPSOnly.forgetLoopState()
            _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now)
            XCTAssertNil(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: destination, now: now))
            XCTAssertEqual(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: source, now: now), http)
        }
    }

    func testRedirectInterstitialAllowanceCannotBeConsumedByAnotherSession() {
        for (source, destination) in isolationPairs {
            HTTPSOnly.forgetLoopState()
            _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now)
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .block(http))
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: destination, now: now), .upgrade(https))
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .allow)
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .block(http))
        }
    }

    func testFailureInterstitialAllowanceCannotBeConsumedByAnotherSession() {
        for (source, destination) in isolationPairs {
            HTTPSOnly.forgetLoopState()
            _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now)
            XCTAssertEqual(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: source, now: now), http)
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: destination, now: now), .upgrade(https))
            XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: source, now: now), .allow)
        }
    }

    func testPrivateExceptionsEndOnlyAfterTheLastPrivateWindow() {
        let first = TabStore(isPrivate: true, profileID: normal, session: [])
        let floating = TabStore(isPrivate: true, profileID: normal, isLittle: true, session: [])
        defer { TabStore.all.removeAll { $0 === first || $0 === floating } }
        HTTPSOnly.allow(host: "probe.example", profileID: Profile.incognito.id)
        HTTPSOnly.allow(host: "probe.example", profileID: normal)
        TabStore.all.removeAll { $0 === first }
        XCTAssertTrue(HTTPSOnly.isExcepted(host: "probe.example", profileID: Profile.incognito.id))
        TabStore.all.removeAll { $0 === floating }
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "probe.example", profileID: Profile.incognito.id))
        XCTAssertEqual(HTTPSOnly.upgrade(http, profileID: Profile.incognito.id), https)
        XCTAssertTrue(HTTPSOnly.isExcepted(host: "probe.example", profileID: normal))
    }

    func testLastPrivateStoreClearsAttemptsAndInterstitialAllowanceOnlyForPrivateBrowsing() {
        let first = TabStore(isPrivate: true, profileID: normal, session: [])
        defer { TabStore.all.removeAll { $0 === first } }
        let privateID = Profile.incognito.id
        _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now)
        _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: privateID, now: now)
        XCTAssertEqual(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: privateID, now: now), http)
        // Same registry removal used by browser and floating window teardown; no NSWindow needed.
        TabStore.all.removeAll { $0 === first }
        XCTAssertNil(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: privateID, now: now))
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: privateID, now: now), .upgrade(https),
                       "The next private session inherits neither an attempt nor the old one-shot allowance")
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: normal, now: now), .block(http),
                       "Ending private browsing must preserve normal session attempts")
    }

    func testPrivatePageOutlivingItsWindowKeepsTheSessionUntilPageTeardown() {
        let window = TabStore(isPrivate: true, profileID: normal, session: [])
        // A website popup owns a private Tab without a TabStore. Keep its model alive,
        // without making the WebKit configuration or window needed by an actual popup.
        let page = Tab(isPrivate: true, profileID: normal)
        defer {
            TabStore.all.removeAll { $0 === window }
            page.tearDown()
        }
        HTTPSOnly.allow(host: "exception.example", profileID: Profile.incognito.id)
        _ = HTTPSOnly.decide(url: http, isMainFrame: true, profileID: Profile.incognito.id, now: now)
        TabStore.all.removeAll { $0 === window }
        XCTAssertTrue(HTTPSOnly.isExcepted(host: "exception.example", profileID: Profile.incognito.id))
        page.tearDown()
        page.tearDown() // Teardown is idempotent.
        XCTAssertFalse(HTTPSOnly.isExcepted(host: "exception.example", profileID: Profile.incognito.id))
        XCTAssertNil(HTTPSOnly.downgradeOffer(after: timeout, url: https, profileID: Profile.incognito.id, now: now))
        XCTAssertEqual(HTTPSOnly.decide(url: http, isMainFrame: true, profileID: Profile.incognito.id, now: now), .upgrade(https))
    }
}
