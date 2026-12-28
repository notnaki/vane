import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneTools
@testable import VaneSpaceTools
@testable import VaneExtensions
@testable import VaneImport
@testable import VaneLiveFolders

@MainActor final class SecurityPolicyTests: XCTestCase {
    func testHSTSHostsHaveNoCertificateClickThrough() throws {
        let suite = "vane-hsts-\(UUID())"
        let previous = CertificateTrust.defaults, clock = CertificateTrust.now
        CertificateTrust.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var time = Date(timeIntervalSince1970: 1_000_000)
        CertificateTrust.now = { time }
        defer { CertificateTrust.defaults = previous; CertificateTrust.now = clock; UserDefaults.dropScratchSuite(suite) }
        let profile = UUID(), other = UUID()
        func response(_ raw: String, _ header: String) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: raw)!, statusCode: 200, httpVersion: nil,
                            headerFields: ["Strict-Transport-Security": header])!
        }
        XCTAssertEqual(CertificateTrust.parseHSTS("max-age=31536000; includeSubDomains; preload")?.maxAge, 31_536_000)
        XCTAssertEqual(CertificateTrust.parseHSTS("max-age=\"60\"")?.subdomains, false)
        XCTAssertNil(CertificateTrust.parseHSTS("includeSubDomains"))
        XCTAssertTrue(CertificateTrust.isHSTS("accounts.google.com", profileID: profile), "Preloaded parent")
        XCTAssertTrue(CertificateTrust.isHSTS("example.dev", profileID: profile), "Preloaded TLD")
        XCTAssertFalse(CertificateTrust.isHSTS("example.test", profileID: profile))

        CertificateTrust.noteHSTS(response("https://bank.test/", "max-age=3600"), profileID: profile, servedWithException: false)
        CertificateTrust.noteHSTS(response("https://wide.test/", "max-age=3600; includeSubDomains"), profileID: profile, servedWithException: false)
        CertificateTrust.noteHSTS(response("https://excepted.test/", "max-age=3600"), profileID: profile, servedWithException: true)
        CertificateTrust.noteHSTS(response("http://plain.test/", "max-age=3600"), profileID: profile, servedWithException: false)
        XCTAssertTrue(CertificateTrust.isHSTS("bank.test", profileID: profile))
        XCTAssertFalse(CertificateTrust.isHSTS("www.bank.test", profileID: profile), "No includeSubDomains")
        XCTAssertTrue(CertificateTrust.isHSTS("a.wide.test", profileID: profile))
        XCTAssertFalse(CertificateTrust.isHSTS("excepted.test", profileID: profile), "Ignored over a clicked-through certificate")
        XCTAssertFalse(CertificateTrust.isHSTS("plain.test", profileID: profile), "Ignored over http")
        XCTAssertFalse(CertificateTrust.isHSTS("bank.test", profileID: other), "Per profile")
        CertificateTrust.noteHSTS(response("https://wide.test/", "max-age=0"), profileID: profile, servedWithException: false)
        XCTAssertFalse(CertificateTrust.isHSTS("a.wide.test", profileID: profile), "max-age=0 clears it")
        time += 3601
        XCTAssertFalse(CertificateTrust.isHSTS("bank.test", profileID: profile), "Expires")
    }

    func testHTTPLoginRequiresTheMainDocumentOriginForBasicAndDigest() {
        for method in [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest] {
            let space = URLProtectionSpace(host: "example.test", port: 443, protocol: "https",
                                           realm: "Fixture", authenticationMethod: method)
            for (raw, allowed) in [("https://EXAMPLE.test/path", true), ("https://example.test:443/", true),
                                   ("http://example.test/", false), ("https://example.test:8443/", false),
                                   ("https://sub.example.test/", false), ("https://other.test/", false)] {
                XCTAssertEqual(CertificateTrust.shouldOfferLogin(space, navigationURL: URL(string: raw)), allowed, raw)
            }
            XCTAssertFalse(CertificateTrust.shouldOfferLogin(space, navigationURL: nil))
            let proxy = URLProtectionSpace(proxyHost: "example.test", port: 443, type: NSURLProtectionSpaceHTTPSProxy,
                                           realm: nil, authenticationMethod: method)
            XCTAssertTrue(CertificateTrust.shouldOfferLogin(proxy, navigationURL: URL(string: "https://other.test")))
        }
        let plain = URLProtectionSpace(host: "example.test", port: 80, protocol: "http", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        XCTAssertTrue(CertificateTrust.shouldOfferLogin(plain, navigationURL: URL(string: "http://example.test")))
    }

    func testAScriptsClickOpensNoTabsSplitsOrWindows() {
        for action: LinkInteraction.Action in [.split, .little] {
            XCTAssertEqual(LinkInteraction.scripted(action, canPeek: true), .navigate)
        }
        XCTAssertEqual(LinkInteraction.scripted(.tab(focus: true), canPeek: false), .navigate, "Little Vane has no Peek")
        for action: LinkInteraction.Action in [.navigate, .popup(floating: false)] {
            XCTAssertEqual(LinkInteraction.scripted(action, canPeek: true), action)
        }
    }

    func testAScriptsClickInAPinnedTabLoadsInPlaceAndNeverOpensAPeek() {
        // A pinned tab's other-site link, clicked by script: no Peek, no tab, no focus;
        // it loads in the tab, so a download link still downloads.
        let pinned = LinkInteraction.Context(kind: .pinned, source: URL(string: "https://app.example/inbox")!)
        let link = URL(string: "https://files.other.example/report.pdf")!
        let routed = LinkInteraction.route(to: link, context: pinned, modifiers: [])
        XCTAssertTrue([.peek, .tab(focus: false), .tab(focus: true)].contains(routed), "\(routed)")
        XCTAssertEqual(LinkInteraction.scripted(routed, canPeek: true), .navigate)
        for action: LinkInteraction.Action in [.peek, .tab(focus: true), .tab(focus: false)] {
            XCTAssertEqual(LinkInteraction.scripted(action, canPeek: true), .navigate)
            XCTAssertEqual(LinkInteraction.scripted(action, canPeek: true, target: .newWindow), .popup(floating: false))
        }
    }

    func testFileLinksRequireAFileSourceForEveryModifierRoute() {
        let file = URL(fileURLWithPath: "/tmp/fixture.html")
        for source in [URL(string: "https://example.test"), URL(string: "about:blank"), nil] {
            XCTAssertFalse(LinkInteraction.allows(file, from: source))
        }
        XCTAssertTrue(LinkInteraction.allows(file, from: file))
        let context = LinkInteraction.Context(kind: .today, source: URL(string: "https://example.test")!)
        for flags: NSEvent.ModifierFlags in [.command, [.command, .option], [.command, .shift]] {
            XCTAssertEqual(LinkInteraction.route(to: file, context: context, modifiers: flags), .navigate)
        }
        XCTAssertEqual(LinkInteraction.route(to: file, context: context, modifiers: [], button: TabActions.middleButton), .navigate)
        XCTAssertEqual(LinkInteraction.route(to: file, context: .init(kind: .today, source: file), modifiers: .command), .tab(focus: false))
    }

    func testVerifiedSignerAppearsInInstallAndUpdatePrompts() {
        for installing in [true, false] {
            let review = ExtensionConsent.Review(name: "Manifest name", requested: .init(permissions: [], sites: []),
                previous: nil, installing: installing, updating: !installing,
                verifiedSigner: "Verified Team ID: ABCDE12345\nCertificate: Developer ID Application: Fixture")
            let alert = ExtensionConsent.makePrompt(review)
            XCTAssertTrue(alert.informativeText.contains("ABCDE12345"))
            XCTAssertTrue(alert.informativeText.contains("Developer ID Application: Fixture"))
        }
    }

    func testGitHubRedirectDelegateOnlyFollowsHTTPSAPIHost() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let origin = URL(string: "https://api.github.com/user")!
        let task = session.dataTask(with: origin) // Never resumed; no network or credentials.
        let response = try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: nil))
        for (raw, allowed) in [("https://api.github.com/next", true), ("https://elsewhere.test/", false),
                               ("https://api.github.com.elsewhere.test/", false), ("http://api.github.com/", false)] {
            let request = URLRequest(url: try XCTUnwrap(URL(string: raw)))
            let redirected: URLRequest? = await withCheckedContinuation { continuation in
                GitHub.Redirects().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertEqual(redirected != nil, allowed, raw)
        }
    }

    func testAnExternalAppAllowRightAfterTheCardAppearsIsIgnored() {
        let raised = ContinuousClock.now
        for answer in [ExternalApps.Answer.once, .always] {
            XCTAssertFalse(ExternalApps.accepts(answer, raisedAt: raised, now: raised + .milliseconds(100)))
            XCTAssertTrue(ExternalApps.accepts(answer, raisedAt: raised, now: raised + SitePermissionPrompt.armDelay))
        }
        XCTAssertTrue(ExternalApps.accepts(.cancel, raisedAt: raised, now: raised))
    }

    /// Both kinds of alert: macOS's own and Vane's.
    func testTheWayThroughAnAlertWaitsWhenItAppearsAndWhenItIsUncovered() async throws {
        let own = StyledAlert().addButton(withTitle: "Allow"), system = NSAlert(), native = system.addButton(withTitle: "Allow")
        defer { SitePermissionPrompt.uncoveredAt = nil }
        func waited(since start: ContinuousClock.Instant, _ step: String) async throws {
            XCTAssertFalse(own.isEnabled || native.isEnabled, step)
            let deadline = start + .seconds(20)
            while !(own.isEnabled && native.isEnabled), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(own.isEnabled && native.isEnabled, step)
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(450), step)
        }
        var start = ContinuousClock.now
        SitePermissionPrompt.hold(own)
        SitePermissionPrompt.hold(native)
        try await waited(since: start, "just raised")
        SitePermissionPrompt.uncoveredAt = .now
        try await Task.sleep(for: .milliseconds(200))
        // Another window over it closes during the wait: it starts again.
        start = .now
        SitePermissionPrompt.uncoveredAt = .now
        try await waited(since: start, "uncovered")
    }

    func testAnExtensionsQuestionsWaitBeforeTheyCanBeAllowed() {
        let review = ExtensionConsent.Review(name: "Fixture", requested: .init(permissions: ["tabs"], sites: []), previous: nil, installing: true)
        XCTAssertEqual(ExtensionConsent.makePrompt(review).buttons.map(\.isEnabled), [false, true])
        XCTAssertEqual(ExtensionHost.accessAlert("Fixture", ["tabs"]).buttons.map(\.isEnabled), [true, false])
        XCTAssertEqual(ExtensionDebugger.backgroundAlert("Fixture").buttons.map(\.isEnabled), [true, false])
    }

    func testClearingHistoryKeepsOnlyThePinnedRowsIconFiles() async throws {
        let profile = UUID()
        let dir = ProfileManager.faviconDir(for: profile, in: Store.directory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["visited.example", "pinned.example"] { try Data([1]).write(to: dir.appendingPathComponent(name)) }
        await Favicons.forget(profile, keeping: ["pinned.example"]).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("visited.example").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pinned.example").path))
    }

    func testOneClickOpensOnePopup() {
        var last: TimeInterval?
        XCTAssertTrue(Popup.firstForInput(true, input: 5, last: &last))
        XCTAssertFalse(Popup.firstForInput(true, input: 5, last: &last), "A second window.open in the same click")
        XCTAssertTrue(Popup.firstForInput(true, input: 6, last: &last), "The next click opens again")
        XCTAssertFalse(Popup.firstForInput(false, input: 7, last: &last))
        XCTAssertTrue(Popup.firstForInput(true, input: 7, last: &last), "A refused attempt does not use the click up")
        XCTAssertTrue(Popup.firstForInput(true, input: 0, last: &last))
        XCTAssertTrue(Popup.firstForInput(true, input: 0, last: &last), "No input seen yet is not consumed")
    }

    func testPasswordListArmsAfterTheDelayOrAnArrowKey() {
        var choice = PasswordChoice(host: "example.test", accounts: ["ada"], anchor: .zero)
        XCTAssertFalse(choice.armed(now: choice.openedAt + .milliseconds(100)))
        XCTAssertTrue(choice.armed(now: choice.openedAt + SitePermissionPrompt.armDelay))
        choice.walked = true
        XCTAssertTrue(choice.armed(now: choice.openedAt))
    }

    func testSiteControlsWriteOnlyForTheSiteTheyWereOpenedOn() {
        TestEnvironment.prepare()
        let store = TabStore(profileID: UUID(), session: [])
        defer { TabStore.all.removeAll { $0 === store } }
        let tab = store.newBlankTab(focus: false, as: .today)
        tab.park(url: URL(string: "https://meet.example/")!, Parked(title: "Meet"))
        SiteControl.shown[tab.id] = SitePermissions.scope(for: tab)
        defer { SiteControl.shown[tab.id] = nil }
        XCTAssertTrue(SiteControl.stillShows(tab))
        tab.park(url: URL(string: "https://other.example/")!, Parked(title: "Other"))
        XCTAssertFalse(SiteControl.stillShows(tab), "The page moved to another site under the open popover")
        let other = SitePermissions.scope(for: tab)!
        SiteControl.set(.camera, to: true, on: tab)
        XCTAssertNil(SitePermissions.remembered(scope: other, type: .camera), "Nothing granted to a site the user never saw")
        XCTAssertFalse(SiteControl.stillShows(tab, url: URL(string: "https://meet.example/")))
    }

    func testSignInWindowSubtitleNamesTheOriginAndAPlainHTTPScheme() {
        XCTAssertEqual(ExtensionAuthFlow.subtitle(URL(string: "https://accounts.example/x")), "accounts.example")
        XCTAssertEqual(ExtensionAuthFlow.subtitle(URL(string: "http://accounts.example:81/")), "http://accounts.example:81")
        XCTAssertEqual(ExtensionAuthFlow.subtitle(nil), "")
    }

    func testIconFetchesSendSafarisAgentAndNoCookies() {
        let configuration = Favicons(profileID: UUID()).session.configuration
        XCTAssertEqual(configuration.httpAdditionalHeaders?["User-Agent"] as? String, InstantLinks.userAgent,
                       "Not CFNetwork's default, which names Vane's build and the exact OS")
        XCTAssertFalse(configuration.httpShouldSetCookies)
    }

    func testAFileGrantReadsAsLocalFilesInTheExtensionReview() {
        let rows = ExtensionAccess(permissions: [], sites: ["file:///*", "https://example.com/*"]).sections()[1].rows
        XCTAssertTrue(rows.contains { $0.title == "Files you open on this Mac" && $0.detail == "file:///*" })
        XCTAssertTrue(rows.contains { $0.title == "https://example.com/*" })
    }

    func testAPasswordRowForAnUnwritableHostIsRefusedNotACrash() {
        for raw in ["https://[::1]:8080/", "https://[fe80::1%25en0]/", "https://a%25b.com/"] {
            XCTAssertNil(PasswordOrigin(url: URL(string: raw)!), raw)
        }
        XCTAssertNotNil(PasswordOrigin(url: URL(string: "https://example.com:8443/")!))
        XCTAssertEqual(PasswordOrigin(host: "::1").url.host(), "invalid.invalid", "Never traps")
    }

    /// A crafted Arc sidebar nesting thousands of containers stops at the depth cap instead
    /// of overflowing the import thread's stack.
    func testArcImportStopsAtTheDepthCap() throws {
        let depth = 2000
        var items: [Any] = []
        for i in 0..<depth {
            items += ["c\(i)", ["id": "c\(i)", "childrenIds": ["c\(i + 1)"], "data": ["itemContainer": [:]]] as [String: Any]]
        }
        items += ["c\(depth)", ["id": "c\(depth)", "childrenIds": [] as [String],
                                "data": ["tab": ["savedURL": "https://example.com/", "savedTitle": "Deep"]]] as [String: Any]]
        let json: [String: Any] = ["sidebar": ["containers": [["items": items, "spaces": [] as [Any],
                                   "topAppsContainerIDs": [["default": true], "c0"] as [Any]]]]]
        let sidebar = try XCTUnwrap(ArcSidebar.parse(try JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(sidebar.warnings.skippedRowTypes["nested too deep"], 1)
        XCTAssertTrue(sidebar.favourites.isEmpty)
    }

    func testActionPopupOpensBelowButtonAndStaysOnItsDisplay() {
        let screen = CGRect(x: -1440, y: 30, width: 1440, height: 870)
        let button = CGRect(x: -710, y: 820, width: 28, height: 28)
        for size in [CGSize(width: 400, height: 500), CGSize(width: 240, height: 190)] {
            let frame = ExtensionWindowPresentation.actionFrame(size: size, below: button, visible: screen)
            XCTAssertEqual(frame.midX, button.midX)
            XCTAssertEqual(frame.maxY, button.minY - 6)
            XCTAssertEqual(frame.size, size)
            for x in [screen.minX, screen.maxX - button.width] {
                let edge = CGRect(x: x, y: 70, width: button.width, height: button.height)
                XCTAssertTrue(screen.contains(ExtensionWindowPresentation.actionFrame(size: size, below: edge, visible: screen)))
            }
        }
    }

    /// AppKit throws, ending the app, on a non-finite or huge window frame; an extension's
    /// chrome.windows.update frame is made finite and kept on screen first.
    func testExtensionWindowFramesAreFiniteAndOnScreen() {
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let current = CGRect(x: 100, y: 100, width: 800, height: 600)
        let left = ExtensionWindowPresentation.updatedFrame(
            CGRect(x: 1e10, y: .nan, width: .nan, height: .infinity), current: current, visible: visible)
        XCTAssertTrue(visible.contains(left), "\(left)")
        XCTAssertEqual(left.size, current.size)
        let huge = ExtensionWindowPresentation.updatedFrame(CGRect(x: -1e300, y: 0, width: 1e9, height: -5),
                                                            current: current, visible: visible)
        XCTAssertTrue(visible.contains(huge), "\(huge)")
        let created = ExtensionWindowPresentation.normalizedFrame(CGRect(x: 1e10, y: .nan, width: .nan, height: .nan),
                                                                  fallback: current, screen: nil)
        XCTAssertTrue([created.minX, created.minY, created.width, created.height].allSatisfy(\.isFinite))
        let placed = CGRect(x: 900, y: 550, width: 300, height: 200)
        XCTAssertEqual(ExtensionWindowPresentation.normalizedFrame(placed, fallback: current, screen: nil), placed,
                       "WebKit has turned the extension's top edge into AppKit's coordinates")
        let none = CGRect(x: CGFloat.nan, y: CGFloat.nan, width: CGFloat.nan, height: CGFloat.nan)
        XCTAssertEqual(ExtensionWindowPresentation.normalizedFrame(none, fallback: current, screen: nil, keepsPlace: true), current,
                       "a browser window no frame was asked for stays where it opened")
        XCTAssertEqual(ExtensionWindowPresentation.normalizedFrame(
            CGRect(x: CGFloat.nan, y: CGFloat.nan, width: 400, height: 300), fallback: current, screen: nil, keepsPlace: true),
                       CGRect(x: 100, y: 400, width: 400, height: 300))
    }

    /// A server's realm can't pass for instructions: one line, 40 characters at most.
    func testLoginRealmIsShortAndOnOneLine() {
        XCTAssertEqual(CertificateTrust.realmText("Intranet"), "Intranet")
        let long = CertificateTrust.realmText("Your Apple Account password is required\nto continue signing in")
        XCTAssertFalse(long.contains("\n"))
        XCTAssertEqual(long.count, 41)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    /// Cancel on the open-in-app card holds for that scheme until your next click or key.
    func testOpenInAppCancelHoldsUntilTheNextInput() {
        let tab = UUID()
        ExternalApps.cancelForTesting(tab, scheme: "zoommtg", input: 10)
        XCTAssertTrue(ExternalApps.hushed(tab, scheme: "zoommtg", input: 10), "A script's click can't re-raise it")
        XCTAssertFalse(ExternalApps.hushed(tab, scheme: "mailto", input: 10), "Other schemes still ask")
        XCTAssertFalse(ExternalApps.hushed(UUID(), scheme: "zoommtg", input: 10), "Other tabs still ask")
        XCTAssertFalse(ExternalApps.hushed(tab, scheme: "zoommtg", input: 11), "A real click lifts it")
        XCTAssertFalse(ExternalApps.hushed(tab, scheme: "zoommtg", input: 10), "and it stays lifted")
    }

    func testFeedTagsAndTitlesAreReadInOnePass() throws {
        let base = try XCTUnwrap(URL(string: "https://a.com/blog/"))
        let html = #"<linker rel=1><LINK rel=stylesheet href=x.css><link title='a<b' data-x type="application/rss+xml" rel = "alternate home" href='/f?a=1&amp;b=2'/>"#
        XCTAssertEqual(Feeds.discover(Data(html.utf8), base: base)?.absoluteString, "https://a.com/f?a=1&b=2")
        XCTAssertEqual(Feeds.links(#"<link a="b c='d' e=f><link g>"#), [["c": "d", "e": "f"], [:]])
        XCTAssertEqual(Feeds.plain("a <b>c</b> &amp;amp; d <i"), "a c & d <i")
        XCTAssertEqual(Feeds.plain("1 < 2"), "1 < 2")
        // Large input.
        XCTAssertTrue(Feeds.links(String(repeating: "<link ", count: 200_000)).isEmpty)
        XCTAssertEqual(Feeds.plain(String(repeating: "<", count: 1_000_000)).count, Feeds.titleCap)
    }
}
