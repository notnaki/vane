import XCTest
@testable import Vane

final class VaneLinkTests: XCTestCase {
    func testParsesSearchAndOpen() {
        XCTAssertEqual(VaneLink(URL(string: "vane://search")!), .search)
        XCTAssertEqual(VaneLink(URL(string: "VANE://Search")!), .search)
        XCTAssertEqual(VaneLink(URL(string: "vane://open?url=https://example.com/a?b=1")!), .open(URL(string: "https://example.com/a?b=1")!))
    }

    func testRejectsEverythingElse() {
        for raw in ["vane://", "vane://settings", "vane://open", "vane://open?url=javascript:alert(1)",
                    "vane://open?url=file:///etc/passwd", "vane://open?url=https://", "https://example.com"] {
            XCTAssertNil(VaneLink(URL(string: raw)!), raw)
        }
    }

    func testRoundTrips() {
        let page = URL(string: "https://example.com/search?q=a&b=c#top")!
        XCTAssertEqual(VaneLink(VaneLink.open(page).url), .open(page))
        XCTAssertEqual(VaneLink(VaneLink.search.url), .search)
    }
}
