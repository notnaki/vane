import XCTest
@testable import vane
@testable import VaneSpaceTools
@testable import VaneImport

@MainActor final class SpaceIconTests: XCTestCase {
    func testArcEmojiAndObviousBuiltInIconsSurviveParsing() throws {
        let icons: [[String: Any]] = [["emoji_v2": "🤖", "emoji": 129302],
            ["emoji_v2": "🖥️"], ["emoji": 129302], ["icon": "leaf"], ["icon": "star"],
            ["icon": "not-a-supported-arc-icon"], ["emoji_v2": "not emoji"]]
        let spaces = icons.enumerated().map { index, icon in
            ["id": "space-\(index)", "title": "Space", "profile": ["default": true],
             "customInfo": ["iconType": icon]] as [String: Any]
        }
        let json: [String: Any] = ["sidebar": ["containers": [["spaces": spaces, "items": []]]]]
        let parsed = try XCTUnwrap(ArcSidebar.parse(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(parsed.spaces.map(\.icon), ["🤖", "🖥️", "🤖", "leaf", "star", nil, nil])
    }

    func testEmojiInputKeepsAWholeGraphemeAndRejectsOrdinaryText() {
        for emoji in ["🤖", "🖥️", "👩🏽‍💻", "👨‍👩‍👧‍👦", "🇹🇷", "1️⃣"] {
            XCTAssertEqual(Spaces.emojiIcon(emoji + " extra text"), emoji)
        }
        for invalid in ["", "hello", "123", "cloud", " \n", "é"] {
            XCTAssertNil(Spaces.emojiIcon(invalid))
        }
    }

    func testEmojiCatalogIncludesSearchableNamesAndAllPickerCategories() {
        let entries = SpaceEmojiCatalog.entries
        XCTAssertGreaterThan(entries.count, 3000)
        XCTAssertEqual(Set(entries.map(\.category)), Set(SpaceEmojiCatalog.Category.allCases))
        XCTAssertTrue(SpaceEmojiCatalog.search("robot", category: .nature).contains { $0.emoji == "🤖" },
                      "Search covers every category")
        XCTAssertTrue(SpaceEmojiCatalog.search("flag turkey", category: .people).contains { $0.emoji == "🇹🇷" })
        XCTAssertTrue(SpaceEmojiCatalog.search("", category: .food).allSatisfy { $0.category == .food })
        XCTAssertTrue(entries.contains { $0.emoji == "🖥️" })
        XCTAssertEqual(Set(entries.map(\.emoji)).count, entries.count)
        for symbol in Spaces.pickerIcons { XCTAssertNotNil(Spaces.iconImage(symbol), symbol) }
    }

}
