import XCTest
@testable import vane

@MainActor final class CaptivePortalTests: XCTestCase {
    func testOnlyApplesSuccessPageMeansNoPortal() {
        let apple = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
        XCTAssertFalse(CaptivePortal.isPortal(status: 200, body: apple))
        XCTAssertTrue(CaptivePortal.isPortal(status: 302, body: ""), "a portal's redirect to its login page")
        XCTAssertTrue(CaptivePortal.isPortal(status: 200, body: "<html><title>Hotel Wi-Fi Login</title></html>"))
    }

    func testOnlyConnectionFailuresAskTheNetwork() {
        func error(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }
        XCTAssertTrue(CaptivePortal.mayBePortal(error(NSURLErrorTimedOut)))
        XCTAssertTrue(CaptivePortal.mayBePortal(error(NSURLErrorServerCertificateUntrusted)))
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorCannotFindHost)), "DNS failure")
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorNotConnectedToInternet)))
        XCTAssertFalse(CaptivePortal.mayBePortal(error(NSURLErrorCancelled)))
    }
}
