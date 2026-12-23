import Foundation
import WebKit
import XCTest
@testable import vane
@testable import VanePasswords
@testable import VaneTools
@testable import VaneBlocker
import VaneCore

final class WiderParsersTests: XCTestCase {
    /// A comma or quote followed by a combining mark, a zero-width joiner or a variation
    /// selector is one Swift Character; the CSV reader and writer must still see the comma.
    func testCSVKeepsSeparatorsBeforeCombiningMarks() throws {
        XCTAssertEqual(try CSV.parse("url,password\r\nsite.com,\u{301}abc\r\n", checkCancellation: {}),
                       [["url", "password"], ["site.com", "\u{301}abc"]])
        let rows = [["a,\u{301}b", "\"\u{FE0F}", "x\u{200D}\""], ["\r\n\u{301}", "", "ok"]]
        XCTAssertEqual(try CSV.parse(Export.csv(rows), checkCancellation: {}), rows)
    }

    /// uBlock Origin and AdGuard lists write `$xhr`, `$frame` and `$css`; those rules were dropped.
    func testFilterListShortTypeNamesConvert() throws {
        let rule = try XCTUnwrap(Blocker.rule(for: "||ads.example^$xhr,frame,css,3p"))
        XCTAssertEqual(rule.trigger.resourceType, ["raw", "document", "style-sheet"])
        XCTAssertEqual(rule.trigger.loadType, ["third-party"])
    }

    /// A rule for embedded pages alone must not stop the same address opened as a page.
    @MainActor func testFrameRulesLeavePagesAlone() async throws {
        let rule = try XCTUnwrap(Blocker.rule(for: "||widgets.example^$frame"))
        XCTAssertEqual(rule.trigger.resourceType, ["document"])
        XCTAssertEqual(rule.trigger.loadContext, ["child-frame"])
        XCTAssertNil(try XCTUnwrap(Blocker.rule(for: "||widgets.example^$frame,script")).trigger.loadContext)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert("||widgets.example^$frame").json, store: store)
        XCTAssertEqual(lists.count, 1)
    }
}
