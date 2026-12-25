import Foundation
import XCTest
import WebKit
@testable import vane
@testable import VaneExtensions

final class ExtensionFilterRulesTests: XCTestCase {
    func testExceptionsAndImportantRulesKeepTheirPrecedenceInEveryChunk() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ad-one\n/ad-two\n@@/allowed\n/ad-important$important"], trustedSites: [], chunkLimit: 3)
        XCTAssertEqual(result.chunks.count, 2)
        for chunk in result.chunks {
            let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(chunk.utf8)) as? [[String: Any]])
            let types = rules.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
            let filters = rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
            XCTAssertLessThanOrEqual(rules.count, 3)
            XCTAssertTrue(filters.contains("/allowed"))
            if let important = filters.firstIndex(of: "/ad-important"), let exception = filters.firstIndex(of: "/allowed") {
                XCTAssertGreaterThan(important, exception)
            }
            XCTAssertEqual(types[try XCTUnwrap(filters.firstIndex(of: "/allowed"))], "ignore-previous-rules")
        }
    }

    func testTrustedHostsAndExactURLsDoNotExpandToUnrelatedPages() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads\n/critical$important"], trustedSites: ["example.com", "https://other.test/page", "about-scheme", "# comment"])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        let last = try XCTUnwrap(rules.last)
        XCTAssertEqual((last["action"] as? [String: Any])?["type"] as? String, "ignore-previous-rules")
        let trigger = try XCTUnwrap(last["trigger"] as? [String: Any])
        let patterns = try XCTUnwrap(trigger["if-top-url"] as? [String])
        func matches(_ url: String) -> Bool { patterns.contains { url.range(of: $0, options: .regularExpression) != nil } }
        XCTAssertTrue(matches("https://sub.example.com/path"))
        XCTAssertFalse(matches("https://badexample.com/path"))
        XCTAssertTrue(matches("https://other.test/page"))
        XCTAssertFalse(matches("https://other.test/page2"))
    }

    @MainActor func testOffSitesTakeAnyHostWebKitGives() async throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads"], trustedSites: [], offHosts: ["my_site.example.com", "[::1]", "a-.test"])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        let patterns = try XCTUnwrap((rules.last?["trigger"] as? [String: Any])?["if-top-url"] as? [String])
        func matches(_ url: String) -> Bool { patterns.contains { url.range(of: $0, options: .regularExpression) != nil } }
        for url in ["https://my_site.example.com/", "https://m.my_site.example.com/x", "http://[::1]:8080/", "https://a-.test/"] { XCTAssertTrue(matches(url), url) }
        XCTAssertFalse(matches("https://example.com/"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        _ = try await store.compileContentRuleList(forIdentifier: "vane-test-\(UUID())", encodedContentRuleList: result.chunks[0])
    }

    @MainActor func testTrustedSitesKeepDomainRulesCompilingInEveryChunk() async throws {
        // `$domain=` rules already carry if-domain or unless-domain; a second condition
        // on the same trigger makes WebKit reject the whole list.
        let source = "/ads\n||track.example^$domain=a.com\n||track.example^$domain=~b.com\n@@/allowed\n/critical$important,domain=c.com"
        let result = try ExtensionFilterRules.compile(texts: [source], trustedSites: ["example.com", "https://other.test/page"], chunkLimit: 4)
        XCTAssertGreaterThan(result.chunks.count, 1)
        let conditions = ["if-domain", "unless-domain", "if-top-url", "unless-top-url"]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        for chunk in result.chunks {
            let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(chunk.utf8)) as? [[String: Any]])
            XCTAssertLessThanOrEqual(rules.count, 4)
            for rule in rules {
                let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
                XCTAssertLessThanOrEqual(conditions.filter { trigger[$0] != nil }.count, 1, "\(rule)")
            }
            let last = try XCTUnwrap(rules.last)
            XCTAssertEqual((last["action"] as? [String: Any])?["type"] as? String, "ignore-previous-rules")
            XCTAssertNotNil((last["trigger"] as? [String: Any])?["if-top-url"], "Trusted sites cancel every rule, important ones too")
            _ = try await store.compileContentRuleList(forIdentifier: "vane-test-\(UUID())", encodedContentRuleList: chunk)
        }
    }

    func testBadfilterCancelsAcrossListsAndHostsFilesConvert() throws {
        let result = try ExtensionFilterRules.compile(texts: ["||disabled.test^$image,third-party\n0.0.0.0 ads.test\n127.0.0.1 localhost", "||disabled.test^$third-party,image,badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertTrue(result.chunks[0].contains("ads"))
        XCTAssertFalse(result.chunks[0].contains("disabled"))
    }

    func testBadfilterUsesCaseInsensitivePatternsAndEquivalentPartyAliases() throws {
        let result = try ExtensionFilterRules.compile(texts: ["||Ads.test^$3p,image", "||ads.test^$image,third-party,badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 0)
        XCTAssertTrue(result.chunks.isEmpty)
    }

    func testUnrepresentableTypesAndConditionalsAreNotBroadened() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/xhr$xmlhttprequest\n/frame$subdocument\n/redirect$redirect=noop\n!#if env_chromium\n/conditional\n!#endif\n/image$image"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertEqual(result.report.skipped, 4)
        XCTAssertTrue(result.chunks[0].contains("image"))
        XCTAssertFalse(result.chunks[0].contains("conditional"))
    }

    func testRegexAnchorsCannotHideUnrepresentableResourceOptions() throws {
        let types = ["document", "subdocument", "frame", "xmlhttprequest", "xhr", "websocket", "ping", "other", "popup"]
        let result = try ExtensionFilterRules.compile(texts: [types.map { "/blocked$/$\($0)" }.joined(separator: "\n")], trustedSites: [])
        XCTAssertEqual(result.report.rules, 0)
        XCTAssertEqual(result.report.skipped, types.count)
        XCTAssertTrue(result.chunks.isEmpty)
    }

    func testAnchoredRegexKeepsBadfilterAndImportantPrecedence() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads$/$image\n/critical$/$image,important\n@@/critical$/$image", "/ads$/$image,badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 2)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        XCTAssertEqual(rules.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }, ["ignore-previous-rules", "block"])
        for rule in rules {
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            XCTAssertEqual(trigger["url-filter"] as? String, "critical$")
            XCTAssertEqual(trigger["resource-type"] as? [String], ["image"])
        }
    }

    func testWhitespaceCannotHideUnrepresentableResourceOptions() throws {
        let types = ["document", "subdocument", "frame", "xmlhttprequest", "xhr", "websocket", "ping", "other", "popup"]
        let result = try ExtensionFilterRules.compile(texts: [types.map { "/blocked$ \t\($0.uppercased()) \t,image" }.joined(separator: "\n")], trustedSites: [])
        XCTAssertEqual(result.report.rules, 0)
        XCTAssertEqual(result.report.skipped, types.count)
        XCTAssertTrue(result.chunks.isEmpty)
    }

    func testWhitespaceAroundImportantAndBadfilterKeepsTheirSemantics() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads$image\n/critical$image, important\n@@/critical$image", "/ads$ image , badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 2)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        XCTAssertEqual(rules.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }, ["ignore-previous-rules", "block"])
        XCTAssertTrue(rules.allSatisfy { ($0["trigger"] as? [String: Any])?["url-filter"] as? String == "/critical" })
    }

    func testBadfilterCanonicalizesDomainMembersForOrdinaryAndImportantRules() throws {
        for modifier in ["", ",important"] {
            let result = try ExtensionFilterRules.compile(texts: ["/Ad.js$domain=a.example|b.example\(modifier)", "/ad.js$domain=B.EXAMPLE|a.example\(modifier),badfilter"], trustedSites: [])
            XCTAssertEqual(result.report.rules, 0)
            XCTAssertTrue(result.chunks.isEmpty)
        }
    }

    func testBadfilterDoesNotConflateRepeatedOrderSensitiveOptions() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ad.js$domain=a.example,domain=b.example\n/ad.js$domain=b.example,domain=a.example,badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertEqual(result.report.skipped, 1)
    }

    func testBadfilterCannotCancelARuleInAnotherPriorityTier() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/critical$important\n/critical$badfilter\n/normal\n/normal$important,badfilter"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 2)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        XCTAssertEqual(rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }, ["/normal", "/critical"])
    }

    func testUntranslatableTrustedDirectivesAndOversizedPoliciesFailAsAWhole() {
        XCTAssertThrowsError(try ExtensionFilterRules.compile(texts: ["/ads"], trustedSites: ["/arbitrary-regex/"]))
        XCTAssertThrowsError(try ExtensionFilterRules.compile(texts: [String(repeating: "x", count: 65537)], trustedSites: []))
        XCTAssertThrowsError(try ExtensionFilterRules.compile(texts: ["/one\n/two\n@@/allowed"], trustedSites: [], chunkLimit: 1))
    }

    func testConditionalBadfiltersCannotDisableRulesAndStateStopsAtSourceBoundary() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads\n!#if env_other\n/ads$badfilter", "/image$IMAGE\n/xhr$XMLHTTPREQUEST"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 2)
        XCTAssertEqual(result.report.skipped, 2)
        XCTAssertEqual(result.report.reasonCounts["Conditional rule"], 1)
        XCTAssertEqual(result.report.reasonCounts["Resource type cannot be represented precisely"], 1)
    }

    func testTrustedWildcardHostsCannotMatchAHostEmbeddedInAnotherSitesPath() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads"], trustedSites: ["https://*.trusted.test/*"])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        let trigger = try XCTUnwrap(rules.last?["trigger"] as? [String: Any])
        let pattern = try XCTUnwrap((trigger["if-top-url"] as? [String])?.first)
        XCTAssertNotNil("https://sub.trusted.test/path".range(of: pattern, options: .regularExpression))
        XCTAssertNil("https://evil.test/https://sub.trusted.test/path".range(of: pattern, options: .regularExpression))
    }

    func testInvalidImportantExceptionsAndCosmeticRulesStayWithUBlock() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads$important\n@@/ads$important\n##.ad"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertEqual(result.report.skipped, 2)
        XCTAssertFalse(result.chunks[0].contains("ignore-previous-rules"))
        XCTAssertFalse(result.chunks[0].contains("css-display-none"))
    }

    func testNegatedTypesStayOutOfTheBridgeAndAllIsNotNarrowed() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads$~image\n/trap$all"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertEqual(result.report.skipped, 1)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        XCTAssertEqual((rules[0]["trigger"] as? [String: Any])?["resource-type"] as? [String], ["style-sheet", "script", "font", "media", "raw"])
    }

    /// These are for pages and hidden elements; on requests they would let every ad through there.
    func testPageExceptionsDoNotLetRequestsThrough() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads\n@@||shop.example^$generichide\n@@||b.example^$elemhide\n@@||c.example^$doc"], trustedSites: [])
        XCTAssertEqual(result.report.rules, 1)
        XCTAssertEqual(result.report.skipped, 3)
        XCTAssertFalse(result.chunks[0].contains("ignore-previous-rules"))
    }

    func testUntypedRulesDoNotCancelDocumentNavigation() throws {
        let result = try ExtensionFilterRules.compile(texts: ["/ads\n@@/allowed\n/important$important"], trustedSites: [])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.chunks[0].utf8)) as? [[String: Any]])
        for rule in rules {
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            let types = try XCTUnwrap(trigger["resource-type"] as? [String])
            XCTAssertFalse(types.contains("document"))
            XCTAssertTrue(types.contains("raw"))
        }
    }

    func testWildcardTrustWithoutALabelBoundaryFailsInsteadOfTrustingSuffixLookalikes() {
        XCTAssertThrowsError(try ExtensionFilterRules.compile(texts: ["/ads"], trustedSites: ["https://*trusted.test/*"]))
    }
}
