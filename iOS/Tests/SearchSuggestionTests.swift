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

    func testOnlyPlainQueriesAreSent() {
        XCTAssertTrue(SearchEngine.mayAsk("weather vane"))
        XCTAssertTrue(SearchEngine.mayAsk("node.js tutorial"))
        for text in ["w", "example.com", "https://a.b", "me@mail.com", "/etc/hosts", "~/notes", "intranet.local"] {
            XCTAssertFalse(SearchEngine.mayAsk(text), text)
        }
        XCTAssertEqual(SearchEngine.google.url(for: "c++ & go")?.absoluteString, "https://www.google.com/search?q=c%2B%2B%20%26%20go")
        XCTAssertEqual(SearchEngine.bing.suggestionURL(for: "a&b")?.absoluteString, "https://api.bing.com/osjson.aspx?query=a%26b")
    }
}
