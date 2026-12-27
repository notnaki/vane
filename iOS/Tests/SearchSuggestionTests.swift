import XCTest
@testable import Vane

/// Search suggestions: both answer shapes parse, and nothing that could be an address leaves the phone.
final class SearchSuggestionTests: XCTestCase {
    func testParsesBothShapes() {
        XCTAssertEqual(SearchEngine.parseSuggestions(Data(#"[{"phrase":"swift a"},{"phrase":"swift b"}]"#.utf8)), ["swift a", "swift b"])
        XCTAssertEqual(SearchEngine.parseSuggestions(Data(#"["sw",["swift a","swift b"],[],{"google:x":1}]"#.utf8)), ["swift a", "swift b"])
        XCTAssertEqual(SearchEngine.parseSuggestions(Data("not json".utf8)), [])
        XCTAssertEqual(SearchEngine.parseSuggestions(Data(#"["q",[\#(Array(repeating: #""x""#, count: 9).joined(separator: ","))]]"#.utf8)).count, 5)
    }

    /// A completion's row searches for it, even when typing the same text would open an address.
    @MainActor func testACompletionThatLooksLikeAnAddressIsSearched() throws {
        let browser = Browser()
        XCTAssertEqual(browser.destination(for: "booking.com")?.absoluteString, "https://booking.com")
        browser.editing = .newTab
        browser.go(browser.engine.url(for: "booking.com"))
        let tab = try XCTUnwrap(browser.selected)
        XCTAssertTrue(tab.url.absoluteString.contains("?q=booking.com"))
        browser.close(tab)
    }

    func testOnlyPlainQueriesAreSent() {
        XCTAssertTrue(SearchEngine.mayAsk("weather vane"))
        XCTAssertTrue(SearchEngine.mayAsk("node.js tutorial"))
        XCTAssertTrue(SearchEngine.mayAsk("site:example.com shoes"))
        XCTAssertTrue(SearchEngine.mayAsk("3:10 to Yuma"))
        for text in ["ada:some", "w", "example.com", "https://a.b", "me@mail.com", "/etc/hosts", "~/notes", "intranet.local", "localhost:3000/admin?token=abc", "nas:5000/photo", "nas:/My Files/tax.pdf", "nas:My Files/tax.pdf", "tel:+905551234567"] {
            XCTAssertFalse(SearchEngine.mayAsk(text), text)
        }
        XCTAssertEqual(SearchEngine.google.url(for: "c++ & go")?.absoluteString, "https://www.google.com/search?q=c%2B%2B%20%26%20go")
        XCTAssertEqual(SearchEngine.bing.suggestionURL(for: "a&b")?.absoluteString, "https://api.bing.com/osjson.aspx?query=a%26b")
    }
}
