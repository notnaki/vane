import Foundation
import XCTest
@testable import VaneLiveFolders

final class WiderRegionTests: XCTestCase {
    /// RFC 822 allows a two-digit year; it used to read as the year 24 AD and sort last.
    func testFeedDatesWithTwoAndFourDigitYears() {
        let expected = Date(timeIntervalSince1970: 1_733_133_600)   // 2024-12-02 10:00 UTC
        XCTAssertEqual(Feeds.date("Mon, 02 Dec 24 10:00:00 GMT"), expected)
        XCTAssertEqual(Feeds.date("Mon, 02 Dec 2024 10:00:00 GMT"), expected)
        XCTAssertEqual(Feeds.date("02 Dec 24 10:00:00 GMT"), expected)
    }
}
