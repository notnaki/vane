import XCTest
import WebKit
@testable import vane
@testable import VaneBlocker
import VaneCore

@MainActor final class BlockerTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare() }

    func testHostAnchorsMatchSchemesAndUserinfoAtStrictHostnameBoundaries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        for source in ["||blocked.example^", "@@||blocked.example^",
                       "||blocked.example^$websocket", "||blocked.example^$match-case"] {
            let converted = Blocker.convert(source)
            XCTAssertEqual(converted.rules, 1, source)
            XCTAssertEqual(converted.skipped, 0, source)
            let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(converted.json.utf8)) as? [[String: Any]])
            let trigger = try XCTUnwrap(rules.first?["trigger"] as? [String: Any])
            let regex = try NSRegularExpression(pattern: XCTUnwrap(trigger["url-filter"] as? String))
            for scheme in ["http", "https", "ws", "wss"] {
                for authority in ["blocked.example", "sub.blocked.example", "a.b.blocked.example:8443",
                                  "u@blocked.example", "u:p@blocked.example:8443",
                                  "u:p@a.b.blocked.example", "u%40name:p%2Fword@blocked.example"] {
                    let url = "\(scheme)://\(authority)/ads?x=1"
                    XCTAssertNotNil(regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)), "\(source): \(url)")
                }
                for suffix in ["blocked.example.evil.com/", "sub.blocked.example.evil.com/",
                               "evilblocked.example/", "blocked.example-evil.com/", "blocked.example%2eevil.com/",
                               "u@blocked.example.evil.com/",
                               "evil.com/?u@blocked.example/", "evil.com/#u@blocked.example/",
                               "evil.com/u@blocked.example/", "evil.com/?u@sub.blocked.example/",
                               "evil.com/#u@sub.blocked.example/"] {
                    let url = "\(scheme)://\(suffix)"
                    XCTAssertNil(regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)), "\(source): \(url)")
                }
            }
            let id = "vane-host-anchor-test-\(UUID())"
            let compiled = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: converted.json)
            XCTAssertNotNil(compiled, source)
            try await store.removeContentRuleList(forIdentifier: id)
        }
    }

    /// A rule without `$third-party` stops the company's own page from opening too.
    func testBuiltInListLeavesTheCompaniesOwnSitesOpen() throws {
        let rules = try JSONDecoder().decode([BlockRule].self, from: Data(Blocker.convert(Blocker.builtin).json.utf8))
        for site in ["mixpanel", "hotjar", "analytics\\.google", "optimizely"] {
            let rule = try XCTUnwrap(rules.first { $0.trigger.urlFilter.contains(site) }, site)
            XCTAssertEqual(rule.trigger.loadType, ["third-party"], site)
        }
    }

    func testDiagnosticsKeepLineNumbersAndCountReasons() {
        let result = Blocker.convert("! comment\n\n||ads.example^\n/(regex|alternative)/\nexample.com##+js(foo)\n||x.example^$redirect=noop\n")
        XCTAssertEqual(result.rules, 1)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(result.diagnostics.map(\.line), [4, 5, 6])
        XCTAssertEqual(result.reasonCounts["Regular expression"], 1)
        XCTAssertEqual(result.reasonCounts["Unsupported scriptlet"], 1)
    }

    func testCaseSensitiveRulesPreservePatternCase() throws {
        let converted = Blocker.convert("/BannerAd.gif$match-case\n/BannerAd.gif")
        XCTAssertEqual(converted.rules, 2)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(converted.json.utf8)) as? [[String: Any]])
        guard rules.count == 2 else { return }
        let sensitive = try XCTUnwrap(rules[0]["trigger"] as? [String: Any])
        let insensitive = try XCTUnwrap(rules[1]["trigger"] as? [String: Any])
        XCTAssertEqual(sensitive["url-filter-is-case-sensitive"] as? Bool, true)
        XCTAssertEqual(sensitive["url-filter"] as? String, #"/BannerAd\.gif"#)
        XCTAssertEqual(insensitive["url-filter"] as? String, #"/bannerad\.gif"#)
    }

    func testNegatedTypesNarrowExplicitPositiveTypes() throws {
        let converted = Blocker.convert("||ads.example^$script,image,~image\n||ads.example^$image,~image")
        XCTAssertEqual(converted.rules, 1)
        XCTAssertEqual(converted.skipped, 1)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(converted.json.utf8)) as? [[String: Any]])
        let trigger = try XCTUnwrap(rules.first?["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["resource-type"] as? [String], ["script"])
    }

    func testUnsupportedNegationsCannotBroadenOrInvertRules() {
        for options in ["script,~script", "xmlhttprequest,~ping", "image,~other", "script,~document", "~xmlhttprequest", "~image,~subdocument"] {
            let converted = Blocker.convert("||ads.example^$" + options)
            XCTAssertEqual(converted.rules, 0, options)
            XCTAssertEqual(converted.skipped, 1, options)
        }
    }

    func testCaseSensitiveSeparatorStillTreatsUppercaseLettersAsWordCharacters() throws {
        let converted = Blocker.convert("Banner^$match-case")
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(converted.json.utf8)) as? [[String: Any]])
        let trigger = try XCTUnwrap(rules.first?["trigger"] as? [String: Any])
        let pattern = try XCTUnwrap(trigger["url-filter"] as? String)
        XCTAssertNil("https://example.invalid/BannerAd".range(of: pattern, options: .regularExpression))
        XCTAssertNotNil("https://example.invalid/Banner/Ad".range(of: pattern, options: .regularExpression))
    }

    func testMixedAndMalformedDomainsNeverBecomeBroaderRules() {
        for text in ["||ads.example^$domain=a.com|~b.a.com", "invalid##.ad", "||ads.example^$domain=valid.com|bad/path", "a.com,~b.a.com##.ad"] {
            XCTAssertEqual(Blocker.convert(text).rules, 0, text)
            XCTAssertEqual(Blocker.convert(text).skipped, 1, text)
        }
    }

    /// One `name.*` among the sites used to drop the rule for all of them.
    func testNamesWithAnyEndingLeaveTheRuleToTheOtherSites() {
        XCTAssertEqual(Blocker.rule(for: "a.com,shop.*,b.com##.ad")?.trigger.ifDomain, ["*a.com", "*b.com"])
        XCTAssertEqual(Blocker.rule(for: "||ads.example^$domain=shop.*|a.com")?.trigger.ifDomain, ["*a.com"])
        for text in ["shop.*##.ad", "~shop.*##.ad", "shop.*,~a.com##.ad", "||ads.example^$domain=shop.*", "||ads.example^$domain=~shop.*|~a.com"] {
            XCTAssertEqual(Blocker.convert(text).rules, 0, text)
        }
    }

    func testConditionalBranchesAreNotUnconditionallyInstalled() {
        let result = Blocker.convert("!#if env_chromium\n||conditional.example^\n!#else\n||other.example^\n!#endif\n||always.example^")
        XCTAssertEqual(result.rules, 1)
        XCTAssertEqual(result.skipped, 2)
    }

    func testDiagnosticSamplesAreBoundedButCountsAreComplete() {
        let result = Blocker.convert(Array(repeating: "/(regex|alternative)/", count: 100).joined(separator: "\n"))
        XCTAssertEqual(result.skipped, 100)
        XCTAssertEqual(result.diagnostics.count, 20)
        XCTAssertEqual(result.reasonCounts["Regular expression"], 100)
    }
}

extension BlockerTests {
    func testSiteExceptionsPersistPerProfileAndPrivateExceptionsStayInMemory() {
        let profile = UUID(), other = UUID()
        let key = ProfileManager.defaultsKey("blockerSiteExceptions", profile)
        defer { UserDefaults.vane.removeObject(forKey: key) }
        Blocker.setSiteException("example.com", allowed: true, profileID: profile, recompile: false)
        XCTAssertEqual(Blocker.siteExceptions(for: profile), ["example.com"])
        XCTAssertTrue(Blocker.siteExceptions(for: other).isEmpty)
        XCTAssertFalse(Blocker.enabled(for: profile, url: URL(string: "https://example.com/path")))
        XCTAssertTrue(Blocker.enabled(for: profile, url: URL(string: "https://sub.example.com")))
        Blocker.setSiteException("private.example", allowed: true, profileID: Profile.incognito.id, recompile: false)
        XCTAssertNil(UserDefaults.vane.object(forKey: ProfileManager.defaultsKey("blockerSiteExceptions", Profile.incognito.id)))
        Blocker.setSiteException("private.example", allowed: false, profileID: Profile.incognito.id, recompile: false)
    }

    func testSiteExceptionIsOneTrailingTopURLExceptionThatWebKitCompiles() async throws {
        // `$domain=` and `site##selector` rules already carry a domain condition; a
        // second condition on the same trigger makes WebKit reject the whole list.
        let source = "||ads.example^\n##.ad\n||track.example^$domain=a.com\n||track.example^$domain=~b.com\nsite.example##.ad\n@@||ok.example^"
        let converted = Blocker.convert(source, excludingHosts: ["example.com"])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(converted.json.utf8)) as? [[String: Any]])
        let conditions = ["if-domain", "unless-domain", "if-top-url", "unless-top-url"]
        for rule in rules {
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            XCTAssertLessThanOrEqual(conditions.filter { trigger[$0] != nil }.count, 1, "\(rule)")
        }
        let last = try XCTUnwrap(rules.last)
        XCTAssertEqual((last["action"] as? [String: Any])?["type"] as? String, "ignore-previous-rules")
        let trigger = try XCTUnwrap(last["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["url-filter"] as? String, ".*")
        let patterns = try XCTUnwrap(trigger["if-top-url"] as? [String])
        let regex = try NSRegularExpression(pattern: patterns[0])
        for (url, match) in [("https://example.com/path", true), ("http://example.com:8080/", true), ("https://sub.example.com/", false), ("https://evil-example.com/", false)] {
            XCTAssertEqual(regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil, match)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        _ = try await store.compileContentRuleList(forIdentifier: "vane-test-\(UUID())", encodedContentRuleList: converted.json)
        let lists = try await Blocker.compileRuleLists(converted.json, store: store, ruleLimit: 3)
        XCTAssertGreaterThan(lists.count, 1)
    }
}

extension BlockerTests {
    func testCRLFReportsOriginalLineNumbers() {
        let result = Blocker.convert("! heading\r\n||ads.example^\r\n/(regex|alternative)/\r\n")
        XCTAssertEqual(result.diagnostics.first?.line, 3)
    }
}

extension BlockerTests {
    func testConditionalStateCannotSuppressAnotherSourceOrItsExceptions() {
        let result = Blocker.convertSources(["||first.example^\n!#if env_chromium", "||second.example^\n@@||allowed.example^"])
        XCTAssertEqual(result.rules, 3)
        XCTAssertTrue(result.json.contains("second"))
        XCTAssertTrue(result.json.contains("ignore-previous-rules"))
    }

    func testAcceptedSnapshotStillRecompilesSiteExceptionsAfterSourceFailure() async throws {
        let profile = ProfileManager.shared.active.id
        let saved = UserDefaults.vane.object(forKey: "blockerLists")
        let exceptionKey = ProfileManager.defaultsKey("blockerSiteExceptions", profile)
        let savedExceptions = UserDefaults.vane.object(forKey: exceptionKey)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("legacy.txt")
        try "||fixture.example^".write(to: file, atomically: true, encoding: .utf8)
        UserDefaults.vane.set([file.path], forKey: "blockerLists")
        defer {
            UserDefaults.vane.set(saved, forKey: "blockerLists")
            UserDefaults.vane.set(savedExceptions, forKey: exceptionKey)
            try? FileManager.default.removeItem(at: root)
        }
        await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
        try FileManager.default.removeItem(at: file)
        Blocker.setSiteException("fixture.example", allowed: true, profileID: profile, recompile: false)
        await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
        XCTAssertTrue(Blocker.hasCurrentExceptionVariant(for: profile))
        XCTAssertTrue(BlockerStatus.shared.message.contains("Previous working rules"))
    }

    /// Reading and converting every list again takes seconds: the first pages of a launch have the last rules until then.
    func testALaunchUsesTheLastRulesUntilTheListsAreReadAgain() async throws {
        let defaults = UserDefaults.vane, saved = defaults.object(forKey: "blockerLists")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer {
            defaults.set(saved, forKey: "blockerLists")
            try? FileManager.default.removeItem(at: file)
        }
        try "||before.example^".write(to: file, atomically: true, encoding: .utf8)
        defaults.set([file.path], forKey: "blockerLists")
        await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
        let before: [String] = try XCTUnwrap(Blocker.compiled).map { $0.identifier! }
        try "||after.example^".write(to: file, atomically: true, encoding: .utf8)
        Blocker.refreshState = BlockerRefreshState() // As a launch starts.
        Blocker.refresh()
        let deadline = Date().addingTimeInterval(10)
        while Blocker.compiled == nil, Date() < deadline { await Task.yield() }
        XCTAssertEqual(Blocker.compiled?.map { $0.identifier! }, before)
        await withCheckedContinuation { continuation in Blocker.refresh(completion: { continuation.resume() }) }
        XCTAssertNotEqual(Blocker.compiled?.map { $0.identifier! }, before)
    }

    func testPrivateRuleCacheIsSeparateAndSweepingPreservesLiveOwners() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var cache: BlockerPrivateCache? = try BlockerPrivateCache(root: root)
        let directory = try XCTUnwrap(cache?.directory)
        let store = try XCTUnwrap(cache?.store)
        let id = "vane-private-test-\(UUID())"
        let json = Blocker.convert("||ads.example^", excludingHosts: ["private.example"]).json
        _ = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        let defaultIDs = await WKContentRuleListStore.default()?.availableIdentifiers() ?? []
        XCTAssertFalse(defaultIDs.contains(id))
        try BlockerPrivateCache.sweep(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        cache?.close(removeFiles: false) // Simulate a crashed process releasing its owner lock.
        cache = nil
        try BlockerPrivateCache.sweep(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}

extension BlockerTests {
    func testSafeRegularExpressionsPreserveAnchorsClassesEscapesAndOptions() throws {
        for source in [#"/\/ad[0-9]+\.js$/$script,match-case"#, #"/^https?:\/\/ads\.example\//"#, #"@@/ad[abc]?.js/$image"#] {
            XCTAssertEqual(Blocker.convert(source).rules, 1, source)
            XCTAssertEqual(Blocker.convert(source).skipped, 0, source)
        }
        for source in [#"/(ad|tracker)/"#, #"/ad\d+/"#, #"/ad{2}/"#, #"/(?=ad)/"#, #"/ad^x/"#, #"/ad[Z-a]/"#, #"/ad.*?/"#, #"/ad/$unknown"#] {
            XCTAssertEqual(Blocker.convert(source).rules, 0, source)
            XCTAssertEqual(Blocker.convert(source).skipped, 1, source)
        }
    }

    func testBadfilterDisablesOnlyMatchingSupportedNetworkRuleAcrossSources() {
        let result = Blocker.convertSources(["/ad.js$script\n/ad.js$image\n@@/allowed.js$script", "/ad.js$badfilter,script\n@@/allowed.js$script,badfilter"])
        XCTAssertEqual(result.rules, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(result.json.contains("image"))
        XCTAssertFalse(result.json.contains("ignore-previous-rules"))
        let conditional = Blocker.convert("/ad.js\n!#if unknown\n/ad.js$badfilter\n!#endif")
        XCTAssertEqual(conditional.rules, 1)
        XCTAssertEqual(conditional.skipped, 1)
        for source in ["/ad.js$redirect=noop,badfilter", "example.com#@#.ad$badfilter", "/ad.js$badfilter,badfilter"] {
            XCTAssertEqual(Blocker.convert(source).skipped, 1)
        }
    }

    func testBadfilterCanonicalizesSupportedPartyAliasesDomainsAndInsensitivePatterns() {
        for (rule, modifier) in [
            ("/ad.js$3p", "/ad.js$third-party,badfilter"),
            ("/ad.js$first-party", "/ad.js$1p,badfilter"),
            ("@@/ad.js$1p", "@@/ad.js$~third-party,badfilter"),
            ("/Ad.js$domain=a.example|b.example", "/ad.js$domain=B.EXAMPLE|a.example,badfilter"),
            ("/ad.js$domain=~a.example|~b.example", "/ad.js$domain=~b.example|~a.example,badfilter")
        ] {
            let result = Blocker.convertSources([rule, modifier])
            XCTAssertEqual(result.rules, 0, rule)
            XCTAssertEqual(result.skipped, 0, modifier)
        }
        let sensitive = Blocker.convertSources(["/Ad.js$match-case", "/ad.js$match-case,badfilter"])
        XCTAssertEqual(sensitive.rules, 1, "A case-sensitive pattern is a different filter")
        let distinctTypes = Blocker.convertSources(["/ad.js$xmlhttprequest", "/ad.js$websocket,badfilter"])
        XCTAssertEqual(distinctTypes.rules, 1, "WebKit's shared raw bucket does not make these EasyList types equivalent")
    }
}

extension BlockerTests {
    func testBadfilterDomainDecompositionIsReportedInsteadOfPretendingToDisableSubset() {
        let conversion = Blocker.convert("*$domain=a.example|b.example\n*$domain=b.example,badfilter")
        XCTAssertEqual(conversion.rules, 1)
        XCTAssertEqual(conversion.skipped, 1)
    }
}

extension BlockerTests {
    func testLinkedSourcePublicationValidatesAllOtherSourcesBeforeSaving() async throws {
        let defaults = UserDefaults.vane
        let savedSnapshots = defaults.object(forKey: LocalFilterSources.snapshotsKey)
        let savedLegacy = defaults.object(forKey: "blockerLists")
        defer {
            if let savedSnapshots { defaults.set(savedSnapshots, forKey: LocalFilterSources.snapshotsKey) }
            else { defaults.removeObject(forKey: LocalFilterSources.snapshotsKey) }
            if let savedLegacy { defaults.set(savedLegacy, forKey: "blockerLists") }
            else { defaults.removeObject(forKey: "blockerLists") }
        }
        let source = LocalFilterSource(name: "synthetic.txt", text: "||linked.example^", report: Blocker.convert("||linked.example^").report)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defaults.set([missing.path], forKey: "blockerLists")
        do { try await Blocker.commitLinkedSources([source]); XCTFail("Must include unavailable legacy sources in candidate admission") } catch { }
        XCTAssertEqual(defaults.data(forKey: LocalFilterSources.snapshotsKey), savedSnapshots as? Data)
        defaults.set([], forKey: "blockerLists")
        try await Blocker.commitLinkedSources([source])
        XCTAssertEqual(try LocalFilterSources.read(defaults: defaults), [source])
        defaults.set([missing.path], forKey: "blockerLists")
        do { try await Blocker.commitLinkedSources([]); XCTFail("Removal must validate remaining sources") } catch { }
        XCTAssertEqual(try LocalFilterSources.read(defaults: defaults), [source])
    }
}

extension BlockerTests {
    /// A site a `#@#` names keeps the element, in whichever list the hiding rule is.
    func testHidingExceptionsLeaveTheirSitesOutOfTheRules() async throws {
        let result = Blocker.convertSources(["##.notice\na.example,www.b.example,c.example##.bar\n##.gone\nd.example##.only",
                                             "keep.example,b.example#@#.notice\nb.example#@#.bar\n#@#.gone\nd.example#@#.only\nsub.c.example#@#.bar"])
        let rules = try JSONDecoder().decode([BlockRule].self, from: Data(result.json.utf8))
        XCTAssertEqual(rules.map(\.action.selector), [".notice", ".bar"])
        XCTAssertEqual(rules[0].trigger.unlessDomain, ["*keep.example", "*b.example"])
        XCTAssertNil(rules[0].trigger.ifDomain)
        XCTAssertEqual(rules[1].trigger.ifDomain, ["*a.example", "*c.example"])
        XCTAssertEqual(result.rules, 6, "two rules and the four exceptions that apply")
        // WebKit has no "c.example, but not sub.c.example": said, not approximated.
        XCTAssertEqual(result.diagnostics.map(\.sample), ["sub.c.example#@#.bar"])
        XCTAssertEqual(result.diagnostics.map(\.source), [2])
        XCTAssertEqual(result.diagnostics.map(\.line), [5])
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let id = "vane-hiding-exception-test-\(UUID())"
        let compiled = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: result.json)
        XCTAssertNotNil(compiled)
        try await store.removeContentRuleList(forIdentifier: id)
    }

    /// Each exception cancels what comes before it, so the order says what a site keeps.
    func testPageExceptionsAndImportantRulesTakeTheirPlaceInTheList() throws {
        let result = Blocker.convertSources(["||ads.example^\n##.generic\na.example##.own\n||strong.example^$third-party,important",
                                             "@@||shop.example^$generichide\n@@||b.example^$ghide\n@@||c.example^$elemhide\n@@||d.example^$document\n@@||strong.example^$domain=needs.example"])
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.rules, 9)
        let rules = try JSONDecoder().decode([BlockRule].self, from: Data(result.json.utf8))
        XCTAssertEqual(rules.map { $0.action.selector ?? $0.trigger.ifDomain?.joined(separator: " ") ?? $0.action.type },
                       [".generic", "*shop.example *b.example", ".own", "*c.example", "block", "block", "*needs.example", "*d.example"])
        XCTAssertEqual(rules[5].trigger.loadType, ["third-party"])
        XCTAssertEqual(Blocker.convert("@@||shop.example^$generichide\n@@||shop.example^$generichide,badfilter").rules, 0)
        XCTAssertEqual(Blocker.convert("@@||shop.example/page^$generichide\n@@||shop.example^$important").skipped, 2)
    }

    func testBadfilterRejectsRepeatedOrderSensitiveOptionsWithoutRemovingDifferentRule() {
        for source in [
            "/ad.js$domain=a.example,domain=b.example\n/ad.js$domain=b.example,domain=a.example,badfilter",
            "/ad.js$third-party,~third-party\n/ad.js$~third-party,third-party,badfilter"
        ] {
            let conversion = Blocker.convert(source)
            XCTAssertEqual(conversion.rules, 1)
            XCTAssertEqual(conversion.skipped, 1)
        }
    }
}
