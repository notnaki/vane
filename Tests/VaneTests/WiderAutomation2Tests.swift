import Foundation
import XCTest
@testable import vane
@testable import VaneTools

final class WiderAutomation2Tests: XCTestCase {
    /// `<` or `"` followed by a combining mark is one Swift Character; the HTML escape must
    /// still catch it, or an exported bookmark's title swallows its own `</A>` on re-import.
    func testBookmarkExportEscapesBeforeCombiningMarks() throws {
        XCTAssertEqual(Export.escape("a<\u{301}b \"\u{FE0F} &\u{20DD}"), "a&lt;\u{301}b &quot;\u{FE0F} &amp;\u{20DD}")
        let row = Export.Row(url: "https://example.invalid/", title: "x <\u{301} y", at: Date(timeIntervalSince1970: 12))
        let back = try Export.checkedNetscapeEntries(Export.bookmarksHTML([row]))
        XCTAssertEqual(back.map(\.row), [row])
    }
}
