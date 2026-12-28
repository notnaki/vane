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
        XCTAssertEqual(rule.trigger.resourceType, ["fetch", "child-document", "style-sheet"])
        XCTAssertEqual(rule.trigger.loadType, ["third-party"])
    }

    /// EasyList and AdGuard's lists write these in hundreds of rules, which were dropped.
    @MainActor func testNegatedPartiesNegatedTypesAndAllConvert() async throws {
        XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: "@@/advertisement.js$~3p")).trigger.loadType, ["first-party"])
        XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: "/ads.js$~1p")).trigger.loadType, ["third-party"])
        XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: "-ad-manager/$~stylesheet,~image")).trigger.resourceType,
                       BlockRule.allButThePage.filter { $0 != "style-sheet" && $0 != "image" })
        let all = try XCTUnwrap(Blocker.rule(for: "||trap.example^$all"))
        XCTAssertEqual(all.trigger.resourceType, ["top-document", "popup"] + BlockRule.allButThePage)
        XCTAssertEqual(Blocker.convert("/ads.js$~3p\n/ads.js$first-party,badfilter").rules, 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert("||trap.example^$all\n/ads.$~script").json, store: store)
        XCTAssertEqual(lists.count, 1)
    }

    /// Words such as `/banner-ads/` are in the addresses of articles too; only what a page loads is blocked.
    @MainActor func testUntypedPathRulesLeavePagesAlone() async throws {
        for line in ["/banner-ads/*", "||news.example/ads/", "-ad-unit.$domain=news.example", "/ads.$~third-party",
                     "||ads.example^$third-party", "/banner-ads/*$third-party"] {
            XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: line), line).trigger.resourceType, BlockRule.allButThePage, line)
        }
        for line in ["||ads.example^", "||ads.example", "@@/banner-ads/*"] {
            XCTAssertNil(try XCTUnwrap(Blocker.rule(for: line), line).trigger.resourceType, line)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert("/banner-ads/*").json, store: store)
        XCTAssertEqual(lists.count, 1, "WebKit knows every type in the list")
    }

    /// A rule for embedded pages alone must not stop the same address opened as a page.
    @MainActor func testFrameRulesLeavePagesAlone() async throws {
        XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: "||widgets.example^$frame")).trigger.resourceType, ["child-document"])
        XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: "||widgets.example^$script,subdocument")).trigger.resourceType, ["script", "child-document"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert("||widgets.example^$frame").json, store: store)
        XCTAssertEqual(lists.count, 1)
    }

    /// EasyPrivacy has `*$ping,third-party` and `||soundcloud.com^$ping`: a rule for pings alone
    /// must leave the requests a site works with.
    @MainActor func testRequestKindsStayApart() async throws {
        let kinds: [(line: String, types: [String])] = [
            ("*$ping,third-party", ["ping"]), ("/api/ad-track$ping", ["ping", "other"]), ("|https://music.example^$ping", ["ping"]), ("||music.example^$websocket", ["websocket"]), ("||music.example^$other", ["other"]),
            ("||music.example^$xmlhttprequest", ["fetch"]), ("||music.example/log$ping,xhr", ["ping", "fetch", "other"]),
        ]
        for kind in kinds { XCTAssertEqual(try XCTUnwrap(Blocker.rule(for: kind.line), kind.line).trigger.resourceType, kind.types, kind.line) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert(kinds.map { $0.line }.joined(separator: "\n")).json, store: store)
        XCTAssertEqual(lists.count, 1, "WebKit knows every type")
    }
}
