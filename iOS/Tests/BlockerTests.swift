import XCTest
@testable import Vane

/// The Mac's EasyList converter, shared with this app, turns filter lines into WebKit rules.
final class BlockerTests: XCTestCase {
    func testEasyListLinesBecomeContentRules() throws {
        let conversion = Blocker.convert("""
        ! a comment
        ||ads.example.com^$third-party
        @@||good.example.com^
        example.com##.banner
        """)
        XCTAssertEqual(conversion.rules, 3)
        XCTAssertEqual(conversion.skipped, 0)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(conversion.json.utf8)) as? [[String: [String: Any]]])
        XCTAssertEqual(rules.map { $0["action"]?["type"] as? String }, ["block", "css-display-none", "ignore-previous-rules"])
        XCTAssertEqual(rules[0]["trigger"]?["load-type"] as? [String], ["third-party"])
        XCTAssertEqual(rules[1]["action"]?["selector"] as? String, ".banner")
        XCTAssertEqual(rules[1]["trigger"]?["if-domain"] as? [String], ["*example.com"])
        XCTAssertEqual(Blocker.convert(Blocker.builtin).skipped, 0, "the Mac's built-in list converts whole")
    }
}
