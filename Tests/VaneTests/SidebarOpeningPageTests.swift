import WebKit
import XCTest
@testable import vane

/// The page a sidebar opening narrows by hand goes back to its host's autoresizing exactly
/// once, at the host's own resize, without the width change being applied twice. No window.
@MainActor final class SidebarOpeningPageTests: XCTestCase {
    func testHostResizeHandsTheSlidPageBack() {
        let web = WKWebView(frame: .zero)
        let host = WebHost(web)
        host.setFrameSize(NSSize(width: 800, height: 600))
        XCTAssertEqual(web.frame, host.bounds)

        host.slidePage(toWidth: 700)
        host.slidePage(toWidth: 560)
        XCTAssertEqual(web.frame.size, NSSize(width: 560, height: 600))
        XCTAssertTrue(web.autoresizingMask.isEmpty)

        // The landing layout gives the host the width the page already has.
        host.setFrameSize(NSSize(width: 560, height: 600))
        XCTAssertEqual(web.frame, host.bounds)
        XCTAssertEqual(web.autoresizingMask, [.width, .height])

        // Autoresizing owns it again.
        host.setFrameSize(NSSize(width: 900, height: 600))
        XCTAssertEqual(web.frame, host.bounds)
    }

    func testEndingWithoutAResizeFillsTheHost() {
        let web = WKWebView(frame: .zero)
        let host = WebHost(web)
        host.setFrameSize(NSSize(width: 800, height: 600))
        host.slidePage(toWidth: 600)
        host.endPageSlide()
        XCTAssertEqual(web.frame, host.bounds)
        XCTAssertEqual(web.autoresizingMask, [.width, .height])
    }
}
