import XCTest
@testable import vane

final class IntentsTests: XCTestCase {
    func testOnlyWebPagesComeInFromShortcuts() {
        XCTAssertTrue(VaneIntents.isWeb(URL(string: "https://example.com/a?b")!))
        XCTAssertTrue(VaneIntents.isWeb(URL(string: "HTTP://example.com")!))
        for raw in ["javascript:alert(1)", "data:text/html,hi", "file:///etc/hosts", "vane://settings", "https:///path"] {
            XCTAssertFalse(VaneIntents.isWeb(URL(string: raw)!), raw)
        }
    }

    func testSpaceNamesMatchLooselyAndKeepStripOrder() {
        let spaces = ["Work", "Café", "Homework"].map { SpaceEntity(id: UUID(), name: $0) }
        XCTAssertEqual(VaneIntents.matching("work", in: spaces).map(\.name), ["Work", "Homework"])
        XCTAssertEqual(VaneIntents.matching(" cafe ", in: spaces).map(\.name), ["Café"])
        XCTAssertEqual(VaneIntents.matching("", in: spaces).map(\.name), ["Work", "Café", "Homework"])
        XCTAssertTrue(VaneIntents.matching("school", in: spaces).isEmpty)
    }
}
