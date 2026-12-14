import XCTest
@testable import vane

@MainActor final class CaptivePortalTests: XCTestCase {
    func testOnlyApplesSuccessPageMeansNoPortal() {
        let apple = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
        XCTAssertEqual(CaptivePortal.isPortal(status: 200, body: apple), false)
        XCTAssertEqual(CaptivePortal.isPortal(status: 302, body: ""), true, "a portal's redirect to its login page")
        XCTAssertEqual(CaptivePortal.isPortal(status: 200, body: "<html><title>Hotel Wi-Fi Login</title></html>"), true)
        XCTAssertNil(CaptivePortal.isPortal(status: 403, body: ""), "a proxy's block says nothing either way")
        XCTAssertNil(CaptivePortal.isPortal(status: 503, body: ""))
    }

    func testOnlyConnectionFailuresAskTheNetwork() {
        func error(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }
        XCTAssertTrue(CaptivePortal.mayBePortal(error(NSURLErrorTimedOut)))
        XCTAssertTrue(CaptivePortal.mayBePortal(error(NSURLErrorServerCertificateUntrusted)))
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorCannotFindHost)), "DNS failure")
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorNotConnectedToInternet)))
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorCancelled)))
        let probe = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                            userInfo: [NSURLErrorFailingURLErrorKey: CaptivePortal.probe])
        XCTAssertFalse(CaptivePortal.mayBePortal(probe), "an http load failing is no portal: the check itself must not loop")
    }
}
