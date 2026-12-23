import XCTest
@testable import vane

/// Regression checks for the third bug hunt's command bar lens. Windowless.
@MainActor final class WiderOmniboxTests: XCTestCase {
    func testTypedWWWCompletesToTheWWWHost() {
        let urls = ["https://www.google.com/search?q=x"]
        XCTAssertEqual(Palette.completeHost("www.goo", urls: urls)?.text, "www.google.com")
        XCTAssertEqual(Palette.completeHost("www.goo", urls: urls)?.url.absoluteString, "https://www.google.com/")
        XCTAssertEqual(Palette.completeHost("goo", urls: urls)?.text, "google.com")
    }
}
