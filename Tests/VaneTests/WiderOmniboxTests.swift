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

    func testTypedSchemeCompletesAndStaysInTheText() {
        let urls = ["http://localhost:3000/a", "https://www.github.com/x"]
        XCTAssertEqual(Palette.completeHost("https://git", urls: urls)?.text, "https://github.com")
        XCTAssertEqual(Palette.completeHost("https://git", urls: urls)?.url.absoluteString, "https://www.github.com/")
        XCTAssertEqual(Palette.completeHost("HTTP://loc", urls: urls)?.text, "http://localhost:3000")
        XCTAssertNil(Palette.completeHost("http://git", urls: urls), "only sites of the typed scheme")
        XCTAssertNil(Palette.completeHost("https://", urls: urls), "nothing typed after the scheme")
    }
}
