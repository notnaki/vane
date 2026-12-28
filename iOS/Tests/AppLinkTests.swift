import WebKit
import XCTest
@testable import Vane

final class AppLinkTests: XCTestCase {
    func testAnotherAppAlwaysAsksFirst() {
        XCTAssertEqual(PageDelegate.appLink(tapped: true, fromMainFrame: true, toMainFrame: true), .ask, "even a tap in the page itself")
        XCTAssertEqual(PageDelegate.appLink(tapped: true, fromMainFrame: false, toMainFrame: true), .ask, "an ad frame turning a tap into an app link")
        XCTAssertEqual(PageDelegate.appLink(tapped: false, fromMainFrame: true, toMainFrame: true), .ask)
        XCTAssertEqual(PageDelegate.appLink(tapped: false, fromMainFrame: false, toMainFrame: false), .cancel)
        // Without WebKit's gesture accessor nothing counts as a tap, so a page asks.
        XCTAssertFalse(PageDelegate.userInitiated(NSObject()))
    }

    func testOnlyALeadingWWWIsDroppedFromTheShownAddress() {
        XCTAssertEqual(URL.shownHost("www.paypal.com"), "paypal.com")
        XCTAssertEqual(URL.shownHost("pwww.aypal.com"), "pwww.aypal.com")
        XCTAssertEqual(URL.shownAddress("https://www.example.com/a/https://www.b"), "example.com/a/https://www.b")
        XCTAssertEqual(URL.shownAddress("http://www.example.com/"), "http://www.example.com/")
        XCTAssertEqual(URL.shownParts("https://www.example.com/a/b").site, "example.com")
        XCTAssertEqual(URL.shownParts("https://www.example.com/a/b").rest, "/a/b")
        XCTAssertEqual(URL.shownParts("http://example.com:8080/x").site, "http://example.com:8080")
        XCTAssertEqual(URL.shownParts("https://example.com").rest, "")
        XCTAssertEqual(URL.shownParts("https://a.example?r=https://b.example").site, "a.example")
    }

    func testOnlyYourOwnNetworkSkipsTheInsecureQuestion() {
        for host in ["localhost", "router", "printer.local", "192.168.1.1", "10.0.0.1", "172.20.1.1", "127.0.0.1", "::1", "fe80::1", "fd12:3456::1", "[::1]"] {
            XCTAssertTrue(SitePrefs.isLocal(host), host)
        }
        for host in ["m.chathour.com", "172.32.0.1", "8.8.8.8", "192.168.1.1.evil.example", "local.example", "2001:db8::1", "::ffff:8.8.8.8", "::"] {
            XCTAssertFalse(SitePrefs.isLocal(host), host)
        }
    }

    /// After the network's login page, the site that failed asks before http under any of its names.
    func testALoginPageLeadingBackToTheFailedSiteStillAsks() {
        for host in ["shop.example", "www.shop.example", "a.b.shop.example", "WWW.Shop.example", "shop.example."] {
            XCTAssertTrue(PageDelegate.related(host, "www.shop.example"), host)
        }
        for host in ["login.hotel.example", "notshop.example", "shop.example.net"] {
            XCTAssertFalse(PageDelegate.related(host, "www.shop.example"), host)
        }
        XCTAssertFalse(PageDelegate.related("shop.example", nil))
        XCTAssertFalse(PageDelegate.related("10.0.0.1", "11.0.0.1"))
    }

    func testUserAgentEndsLikeSafari() {
        let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 2)
        XCTAssertEqual(Tab.userAgentSuffix(os), "Version/27.1 Mobile/15E148 Safari/604.1")
        XCTAssertEqual(Tab.desktopUserAgent(os), "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.1 Safari/605.1.15")
    }

    func testAnAddressOnlyShowsOnceItsPageCommits() {
        let shown = URL(string: "https://evil.example/")!, next = URL(string: "https://evil.example/next")!
        XCTAssertTrue(Tab.pending(URL(string: "https://bank.example:81/")!, loading: true, provisional: true, current: shown))
        XCTAssertTrue(Tab.pending(next, loading: true, provisional: false, current: shown), "a page of the same site is not there yet either")
        XCTAssertFalse(Tab.pending(next, loading: true, provisional: false, current: next), "the page moved there itself")
        XCTAssertTrue(Tab.pending(next, loading: true, provisional: true, current: next), "history.back(): the list is there before the page")
        XCTAssertFalse(Tab.pending(URL(string: "https://bank.example/")!, loading: false, provisional: false, current: shown))
        XCTAssertTrue(Tab.pending(shown, loading: true, provisional: false, current: nil), "a new tab's address, before its page")
    }

    func testDownloadNamesCannotHideTheirTypeOrBeHidden() {
        XCTAssertEqual(Downloads.safeName("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
        XCTAssertEqual(Downloads.safeName(".bash_profile"), "bash_profile")
        XCTAssertEqual(Downloads.safeName("report.v2.pdf"), "report.v2.pdf")
    }

    func testAPageAsksOneQuestionAtATimeAndNothingMoreAfterACancel() {
        var questions = PageDelegate.Questions()
        XCTAssertTrue(questions.mayAsk(tapped: false))
        XCTAssertFalse(questions.mayAsk(tapped: false), "Never two on screen")
        XCTAssertFalse(questions.mayAsk(tapped: true))
        questions.answered(yes: false)
        XCTAssertFalse(questions.mayAsk(tapped: false), "Cancelled: the page can't ask again on its own")
        XCTAssertTrue(questions.mayAsk(tapped: true), "A tap still asks")
        questions.answered(yes: true)
        questions.committed()
        XCTAssertTrue(questions.mayAsk(tapped: false), "A new page may ask again")
        questions.answered(yes: false)
        XCTAssertTrue(questions.mayAsk(tapped: true))
        questions.closed()
        XCTAssertFalse(questions.mayAsk(tapped: false), "An alert() doesn't lift the hush")
        XCTAssertTrue(questions.mayAsk(tapped: true))
        questions.answered(yes: true)
        XCTAssertTrue(questions.mayAsk(tapped: false), "A site you just let through may offer its download")
    }

    /// Old links say http for sites that have https: that is tried before anything is said about them.
    func testAPlainHttpLinkIsTriedOverHttpsOnce() throws {
        let get = { (url: String) in URLRequest(url: URL(string: url)!) }
        let first = try XCTUnwrap(PageDelegate.upgrade(get("http://News.example:80/a?b=c%20d#e"), after: nil))
        XCTAssertEqual(first.to.absoluteString.lowercased(), "https://news.example/a?b=c%20d#e")
        XCTAssertNil(PageDelegate.upgrade(get("http://news.example/a"), after: first), "sent back to http, it asks")
        let next = try XCTUnwrap(PageDelegate.upgrade(get("http://www.news.example/a"), after: first), "sent on to another site")
        XCTAssertNil(PageDelegate.upgrade(get("http://news.example/a"), after: next), "round in a circle")
        var form = get("http://news.example/a")
        form.httpMethod = "POST"
        XCTAssertNil(PageDelegate.upgrade(form, after: nil))
    }

    /// A router answers https with a certificate of its own, which no phone trusts. A site must not get past that.
    func testOnlyARouterFallsBackToHttpOverItsCertificate() {
        func http(_ url: String, _ code: Int, linked: Bool = false) -> String? {
            let error = NSError(domain: NSURLErrorDomain, code: code, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: url)!])
            return PageDelegate.httpVersion(after: error, linked: linked)?.absoluteString
        }
        XCTAssertEqual(http("https://192.168.1.1/", NSURLErrorServerCertificateUntrusted), "http://192.168.1.1/")
        XCTAssertNil(http("https://192.168.1.1:8443/", NSURLErrorServerCertificateUntrusted), "that port speaks https only")
        XCTAssertEqual(http("https://192.168.1.1:8123/", NSURLErrorSecureConnectionFailed), "http://192.168.1.1:8123/")
        XCTAssertNil(http("https://shop.example/", NSURLErrorServerCertificateUntrusted))
        XCTAssertEqual(http("https://shop.example/", NSURLErrorCannotConnectToHost), "http://shop.example/")
        XCTAssertEqual(http("https://shop.example/", NSURLErrorServerCertificateUntrusted, linked: true), "http://shop.example/", "an http link was to be http")
        XCTAssertNil(http("https://192.168.1.1/", NSURLErrorNotConnectedToInternet))
    }

    /// Cancelling a download must not leave the address bar, Reload or a new-window link dead.
    @MainActor func testWhatYouAskForCountsAsATapOnce() {
        let delegate = PageDelegate(), web = WKWebView()
        let url = URL(string: "https://example.com/file.zip")!
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: url, title: ""))
        delegate.tab = tab
        let load = FakeAction(.other, user: false), reload = FakeAction(.reload, user: false)
        for action in [load, reload] {
            _ = Unmanaged.passRetained(action)
            tab.typed = url
            delegate.webView(web, decidePolicyFor: action, preferences: WKWebpagePreferences()) { _, _ in }
            XCTAssertTrue(delegate.tapped)
            delegate.webView(web, decidePolicyFor: action, preferences: WKWebpagePreferences()) { _, _ in }
            XCTAssertFalse(delegate.tapped, "The page repeating it is the page's own")
        }
    }

    @MainActor func testPageDialogsNameTheirSiteAndAlwaysAnswer() async throws {
        XCTAssertEqual(PageDelegate.speaker(host: "shop.example", page: "shop.example", mainFrame: true), "shop.example says")
        XCTAssertEqual(PageDelegate.speaker(host: "ad.example", page: "shop.example", mainFrame: false), "An embedded page on “shop.example” says")
        // Not on screen: WebKit still gets each answer, or the page's script would hang.
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: URL(string: "about:blank")!, title: ""))
        let result = try await tab.webView.evaluateJavaScript("alert('a'); String(confirm('b')) + prompt('c')") as? String
        XCTAssertEqual(result, "falsenull")
    }

    @MainActor func testMobileAndDesktopAreBothRemembered() {
        let url = URL(string: "https://\(UUID().uuidString.lowercased()).example/")!
        let saved = ["desktopSites", "mobileSites"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        XCTAssertNil(SitePrefs.desktop(url))
        SitePrefs.setDesktop(true, for: url)
        XCTAssertEqual(SitePrefs.desktop(url), true)
        SitePrefs.setDesktop(false, for: url)
        XCTAssertEqual(SitePrefs.desktop(url), false)
    }

    func testForgettingSitePrefsClearsEveryList() {
        let url = URL(string: "http://\(UUID().uuidString.lowercased()).example/")!, host = url.host()!
        let saved = ["pageZoom", "desktopSites", "mobileSites", "insecureSites"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        SitePrefs.setZoom(1.5, for: url)
        SitePrefs.setDesktop(true, for: url)
        SitePrefs.allowInsecure(host)
        XCTAssertTrue(SitePrefs.insecureAllowed(host))
        SitePrefs.forget()
        XCTAssertEqual(SitePrefs.zoom(url), 1)
        XCTAssertNil(SitePrefs.desktop(url))
        XCTAssertFalse(SitePrefs.insecureAllowed(host))
    }

    @MainActor func testOnlyAddressesOpenAsAddresses() {
        let browser = Browser()
        for text in ["3.14", "v1.2", "ada@example.com", "hello", "swift 6.2 concurrency"] {
            XCTAssertEqual(browser.destination(for: text), browser.engine.url(for: text), text)
        }
        XCTAssertEqual(Browser.otherApp(" mailto:ada@example.com ")?.scheme, "mailto")
        XCTAssertEqual(Browser.otherApp("tel:+90 555 123")?.absoluteString, "tel:+90%20555%20123")
        for text in ["sms: what is it", "tel aviv", "https://example.com", "localhost:3000"] { XCTAssertNil(Browser.otherApp(text), text) }
        for text in ["example.com", "example.com:8080/a?b=c", "localhost:3000", "192.168.1.1", "[::1]:80"] {
            XCTAssertEqual(browser.destination(for: text)?.absoluteString, "https://" + text)
        }
    }

    /// The answer to a tapped link is judged by that tap; a script's load after it isn't.
    @MainActor func testADownloadRemembersTheTapThatLedToIt() {
        let delegate = PageDelegate(), web = WKWebView()
        let link = FakeAction(.linkActivated, user: true), script = FakeAction(.other, user: false), redirect = FakeAction(.other, user: false, redirect: true)
        let button = FakeAction(.other, user: true)
        // WebKit's classes can't be freed when made by hand.
        for action in [link, script, redirect, button] { _ = Unmanaged.passRetained(action) }
        func decide(_ action: WKNavigationAction) {
            delegate.webView(web, decidePolicyFor: action, preferences: WKWebpagePreferences()) { _, _ in }
        }
        decide(link)
        XCTAssertTrue(delegate.tapped)
        decide(redirect)
        XCTAssertTrue(delegate.tapped, "A redirect is still the tapped load")
        decide(script)
        XCTAssertFalse(delegate.tapped)
        decide(button)
        XCTAssertTrue(delegate.tapped, "A page's Download button that works by script is a tap too")
        let frame = FakeFrame()
        _ = Unmanaged.passRetained(frame)
        for (user, redirect, expected) in [(true, false, true), (false, true, true), (false, false, false)] {
            let action = FakeAction(.other, user: user, redirect: redirect, frame: frame)
            _ = Unmanaged.passRetained(action)
            decide(action)
            XCTAssertEqual(delegate.frameTapped, expected, "as is one that uses a hidden frame")
        }
        XCTAssertTrue(delegate.tapped, "A frame's load says nothing about the page's")
    }

    /// The answer to a form, an order say, that iOS ended: the form is not sent again.
    @MainActor func testAFormsPageComesBackByItsAddress() {
        let delegate = PageDelegate(), web = WKWebView()
        let tab = Tab(.init(id: UUID(), spaceID: Local.space, url: URL(string: "https://example.com/file.zip")!, title: ""))
        delegate.tab = tab
        let again = FakeAction(.formResubmitted, user: false)
        _ = Unmanaged.passRetained(again)
        for returning in [true, false] {
            tab.returning = returning
            var answer: WKNavigationActionPolicy?
            delegate.webView(web, decidePolicyFor: again, preferences: WKWebpagePreferences()) { policy, _ in answer = policy }
            XCTAssertEqual(answer, .cancel)
            XCTAssertEqual(web.isLoading, returning, "by its address; one not on screen asks nothing")
            web.stopLoading()
        }
    }

    /// ⌘-click and a mouse's wheel click leave the page where it is. A script's own click doesn't count.
    @MainActor func testACommandClickOpensATabOfItsOwn() {
        let delegate = PageDelegate(), web = WKWebView(), before = PopupOpener.shared.openInNewTab
        defer { PopupOpener.shared.openInNewTab = before }
        var shown: [Bool] = []
        PopupOpener.shared.openInNewTab = { _, show in shown.append(show) }
        let clicks = [FakeAction(.linkActivated, user: true, keys: .command), FakeAction(.linkActivated, user: true, keys: [.command, .shift]),
                      FakeAction(.linkActivated, user: true, button: .button(3)), FakeAction(.linkActivated, user: false, keys: .command),
                      FakeAction(.linkActivated, user: true, button: .primary)]
        for action in clicks {
            _ = Unmanaged.passRetained(action)
            delegate.webView(web, decidePolicyFor: action, preferences: WKWebpagePreferences()) { _, _ in }
        }
        XCTAssertEqual(shown, [false, true, false])
    }

    func testTextSizeStepsAndGoesBackTo100Percent() {
        XCTAssertEqual(SitePrefs.zoom(from: 1, step: 1), 1.15)
        XCTAssertEqual(SitePrefs.zoom(from: 1, step: -1), 0.85)
        XCTAssertEqual(SitePrefs.zoom(from: 3, step: 1), 3)
        XCTAssertEqual(SitePrefs.zoom(from: 0.5, step: -1), 0.5)
        XCTAssertEqual(SitePrefs.zoom(from: 1.75, step: nil), 1)
    }

    /// A site's phone and desktop addresses share one choice: each sends the other's browser away.
    func testDesktopChoiceIsForTheSite() {
        for (host, site) in [("m.facebook.com", "facebook.com"), ("www.facebook.com", "facebook.com"), ("en.m.wikipedia.org", "en.wikipedia.org"),
                             ("mobile.de", "mobile.de"), ("m.bbc.co.uk", "bbc.co.uk"), ("localhost", "localhost")] {
            XCTAssertEqual(SitePrefs.site(host), site)
        }
    }

    func testAnInternationalAddressIsTheSameSiteHoweverWritten() throws {
        let typed = try XCTUnwrap(URL(page: "https://пример.рф"))
        XCTAssertTrue(PageDelegate.sameSite(typed, URL(string: "https://xn--e1afmkfd.xn--p1ai/")))
        XCTAssertFalse(PageDelegate.sameSite(typed, URL(string: "https://example.com/")))
    }
}

/// A frame inside a page.
private final class FakeFrame: WKFrameInfo {
    override var isMainFrame: Bool { false }
}

/// A navigation as WebKit would report it, of the main frame unless it names another.
private final class FakeAction: WKNavigationAction {
    private let type: WKNavigationType, user: Bool, redirected: Bool, keys: UIKeyModifierFlags, button: UIEvent.ButtonMask, frame: WKFrameInfo?
    init(_ type: WKNavigationType, user: Bool, redirect: Bool = false, keys: UIKeyModifierFlags = [], button: UIEvent.ButtonMask = [], frame: WKFrameInfo? = nil) {
        self.type = type; self.user = user; redirected = redirect; self.keys = keys; self.button = button; self.frame = frame; super.init()
    }
    override var modifierFlags: UIKeyModifierFlags { keys }
    override var buttonNumber: UIEvent.ButtonMask { button }
    override var navigationType: WKNavigationType { type }
    override var request: URLRequest { URLRequest(url: URL(string: "https://example.com/file.zip")!) }
    override var targetFrame: WKFrameInfo? { frame }
    override var shouldPerformDownload: Bool { false }
    @objc(_isUserInitiated) func isUserInitiated() -> Bool { user }
    @objc(_isRedirect) func isRedirect() -> Bool { redirected }
}
