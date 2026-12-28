import XCTest
@testable import vane

final class ChromeMenuTests: XCTestCase {
    func testFastTypingFindsTheWholePrefixInsteadOfTheLastLetter() {
        var search = ChromeMenuTypeahead()
        let titles = ["Work", "Web", "Entertainment"]
        let first = search.match("w", at: 1, titles: titles, current: nil)
        XCTAssertEqual(first, 0)
        XCTAssertEqual(search.match("e", at: 1.1, titles: titles, current: first), 1)
    }

    func testRepeatedLettersCycleAndAPauseStartsANewPrefix() {
        var search = ChromeMenuTypeahead()
        let titles = ["Work", "Web", "Entertainment"]
        XCTAssertEqual(search.match("w", at: 1, titles: titles, current: nil), 0)
        XCTAssertEqual(search.match("W", at: 1.1, titles: titles, current: 0), 1)
        XCTAssertEqual(search.match("e", at: 2.5, titles: titles, current: 1), 2)
    }

    func testTypeaheadDistinguishesCreationActionsWithTheSameFirstWord() {
        var search = ChromeMenuTypeahead()
        let titles = ["New Space", "New Folder", "New Tab"]
        var selection: Int?
        for (index, char) in "new f".enumerated() {
            selection = search.match(String(char), at: Double(index) / 10, titles: titles, current: selection)
        }
        XCTAssertEqual(selection, 1)
    }

    /// Typed "i" is the first letter of "Import" and "İş" in any region, and "s" that of "Şarkılar".
    func testTypeaheadIgnoresAccentsAndTheRegionsOwnCapitals() {
        let titles = ["Import", "Şarkılar", "IŞIK"]
        for (typed, index) in [("i", 0), ("ı", 0), ("s", 1), ("ışık", 2), ("isik", 2)] {
            var search = ChromeMenuTypeahead()
            XCTAssertEqual(search.match(typed, at: 1, titles: titles, current: nil), index, typed)
            XCTAssertEqual(FolderHoverList.matches(titles, typed).first, index, typed)
        }
    }
}
