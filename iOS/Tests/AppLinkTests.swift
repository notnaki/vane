import XCTest
@testable import Vane

final class AppLinkTests: XCTestCase {
    func testOnlyATapInThePageItselfOpensAnotherApp() {
        XCTAssertEqual(PageDelegate.appLink(tapped: true, fromMainFrame: true, toMainFrame: true), .open)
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

    func testUserAgentEndsLikeSafari() {
        let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 2)
        XCTAssertEqual(Tab.userAgentSuffix(os), "Version/27.1 Mobile/15E148 Safari/604.1")
        XCTAssertEqual(Tab.desktopUserAgent(os), "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.1 Safari/605.1.15")
    }

    func testAnAddressOnlyShowsOnceItsPageCommits() {
        let shown = URL(string: "https://evil.example/")!
        XCTAssertTrue(Tab.pending(URL(string: "https://bank.example:81/")!, shown: shown, loading: true))
        XCTAssertFalse(Tab.pending(URL(string: "https://evil.example/next")!, shown: shown, loading: true))
        XCTAssertFalse(Tab.pending(URL(string: "https://bank.example/")!, shown: shown, loading: false))
        XCTAssertTrue(Tab.pending(URL(string: "https://evil.example/")!, shown: URL(string: "http://evil.example/")!, loading: true))
        XCTAssertTrue(Tab.pending(URL(string: "https://evil.example:8443/")!, shown: shown, loading: true))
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
    }
}
