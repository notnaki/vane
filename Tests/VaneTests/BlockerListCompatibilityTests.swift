import Foundation
import WebKit
import XCTest
@testable import vane

@MainActor final class BlockerListCompatibilityTests: XCTestCase {
    func testLargePoliciesKeepEveryBlockAndRepeatExceptionsWithinWebKitLimit() throws {
        let source = (0..<150_001).map { "/ad-\($0)$script" }.joined(separator: "\n")
        let conversion = Blocker.convertSources([source, "@@/allowed$script\n@@/safe$script"])
        let original = try JSONDecoder().decode([BlockRule].self, from: Data(conversion.json.utf8))
        let chunks = try Blocker.ruleChunks(conversion.json)
        XCTAssertEqual(chunks.count, 2)
        var blocks: [BlockRule] = []
        for chunk in chunks {
            let rules = try JSONDecoder().decode([BlockRule].self, from: Data(chunk.utf8))
            XCTAssertLessThanOrEqual(rules.count, 150_000)
            XCTAssertEqual(Array(rules.suffix(2)), Array(original.suffix(2)))
            blocks += rules.filter { !$0.isException }
        }
        XCTAssertEqual(blocks, original.filter { !$0.isException })
    }

    func testSmallPoliciesKeepTheirCacheIdentityAndOversizedExceptionTailsFail() throws {
        let json = Blocker.convert("/ad$script\n@@/allowed$script").json
        XCTAssertEqual(try Blocker.ruleChunks(json, ruleLimit: 2), [json])
        XCTAssertEqual(try Blocker.ruleChunks("[]"), ["[]"])
        XCTAssertThrowsError(try Blocker.ruleChunks(json, ruleLimit: 1))
        XCTAssertThrowsError(try Blocker.ruleChunks(json, ruleLimit: 0))
        let many = Blocker.convert((0..<9).map { "/ad-\($0)" }.joined(separator: "\n") + "\n@@/allowed").json
        XCTAssertThrowsError(try Blocker.ruleChunks(many, ruleLimit: 2), "Exception replication must stay bounded")
    }

    func testCachedPoliciesRestoreAllChunksAndAcceptLegacyIdentifiers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let lists = try await Blocker.compileRuleLists(Blocker.convert("/one\n/two\n@@/allowed").json,
                                                      store: store, ruleLimit: 2)
        XCTAssertEqual(lists.count, 2)
        let identifiers = lists.map { $0.identifier! }
        XCTAssertEqual(Blocker.savedIdentifiers("legacy"), ["legacy"])
        XCTAssertEqual(Blocker.savedIdentifiers(identifiers), identifiers)
        XCTAssertEqual(Blocker.savedIdentifiers(nil), [])
        let restored = await Blocker.restoreLists(identifiers, store: store)
        XCTAssertEqual(restored?.map { $0.identifier! }, identifiers)
        try await store.removeContentRuleList(forIdentifier: identifiers[1])
        let incomplete = await Blocker.restoreLists(identifiers, store: store)
        XCTAssertNil(incomplete, "A missing chunk must never restore a partial policy")
        try await store.removeContentRuleList(forIdentifier: identifiers[0])
    }

    func testFailedLaterChunkRemovesNewCompilesAndKeepsCachedChunks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let cached = try await Blocker.compileRuleLists(Blocker.convert("/cached").json, store: store)
        var rules = try JSONDecoder().decode([BlockRule].self, from: Data(Blocker.convert("/cached\n/new").json.utf8))
        rules.append(BlockRule(trigger: .init(urlFilter: "(?=unsupported)"), action: .init(type: "block")))
        let json = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
        do {
            _ = try await Blocker.compileRuleLists(json, store: store, ruleLimit: 1)
            XCTFail("The invalid last chunk must reject the entire candidate")
        } catch { }
        let remaining = await store.availableIdentifiers() ?? []
        XCTAssertEqual(Set(remaining), Set(cached.map { $0.identifier! }))
        for list in cached { try await store.removeContentRuleList(forIdentifier: list.identifier) }
    }

    /// Optional upstream smoke; ordinary CI uses the deterministic boundary tests above.
    func testCurrentEasyListFamilyCompilesTogether() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VANE_FILTER_LIST_DIRECTORY"] else {
            throw XCTSkip("Set VANE_FILTER_LIST_DIRECTORY to downloaded EasyList, EasyPrivacy, Cookie Notices and Liste FR files")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        var texts: [String] = []
        for name in ["easylist", "easyprivacy", "easylist-cookie", "liste-fr"] {
            let file = URL(fileURLWithPath: directory).appendingPathComponent(name + ".txt")
            let text = try BlockerFiles.readText(file)
            _ = try FilterSubscriptions.usableText(.init(status: 200, text: text))
            let converted = try Blocker.convertBoundedSources([text])
            XCTAssertGreaterThan(converted.rules, 1_000, name)
            let lists = try await Blocker.compileRuleLists(converted.json, store: store)
            XCTAssertFalse(lists.isEmpty, name)
            print("\(name): \(converted.report.summary)")
            texts.append(text)
        }
        let combined = try Blocker.convertBoundedSources([Blocker.builtin] + texts)
        let lists = try await Blocker.compileRuleLists(combined.json, store: store)
        XCTAssertGreaterThan(lists.count, 1)
        print("Combined native policy: \(combined.report.summary), \(lists.count) compiled lists")
        let bridge = try ExtensionFilterRules.compile(texts: texts, trustedSites: [])
        for (index, chunk) in bridge.chunks.enumerated() {
            let list = try await store.compileContentRuleList(forIdentifier: "bridge-\(index)", encodedContentRuleList: chunk)
            XCTAssertNotNil(list)
        }
        print("Combined extension policy: \(bridge.report.summary), \(bridge.chunks.count) compiled lists")
        for identifier in await store.availableIdentifiers() ?? [] {
            try await store.removeContentRuleList(forIdentifier: identifier)
        }
    }
}
