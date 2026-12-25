import vane
import VaneCore
import AppKit

extension Blocker {
    // MARK: - Self-check

    /// `vane selfcheck`. The converter is the branchy part and the only part worth
    /// asserting: pure string in, JSON out, no WebKit, no disk, no network.
    package nonisolated static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        let block = rule(for: "||ads.example.com^")
        assert("||domain^ anchors to the host and allows subdomains",
               block?.trigger.urlFilter == "^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/?#:@]+\\.)?ads\\.example\\.com[^a-z0-9_.%-]")
        assert("||domain^ blocks", block?.action.type == "block")
        assert("a plain block rule carries no trigger it does not need",
               block?.trigger.resourceType == nil && block?.trigger.loadType == nil
               && block?.trigger.ifDomain == nil && block?.trigger.unlessDomain == nil)

        let allow = rule(for: "@@||good.example.com^")
        assert("@@ becomes ignore-previous-rules", allow?.action.type == "ignore-previous-rules")
        assert("@@ keeps the same url-filter as the block form",
               allow?.trigger.urlFilter == "^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/?#:@]+\\.)?good\\.example\\.com[^a-z0-9_.%-]")

        assert("$third-party sets load-type",
               rule(for: "||ads.example.com^$third-party")?.trigger.loadType == ["third-party"])
        assert("$~third-party sets first-party",
               rule(for: "||ads.example.com^$~third-party")?.trigger.loadType == ["first-party"])
        assert("$script sets resource-type",
               rule(for: "||ads.example.com^$script")?.trigger.resourceType == ["script"])
        assert("$image,$stylesheet map to WebKit's names",
               rule(for: "||ads.example.com^$image,stylesheet")?.trigger.resourceType
               == ["image", "style-sheet"])
        assert("$document is a resource type, not an option",
               rule(for: "||ads.example.com^$document")?.trigger.resourceType == ["document"])

        let scoped = rule(for: "||track.example.com^$domain=a.com")
        assert("$domain= positives become if-domain with a subdomain wildcard",
               scoped?.trigger.ifDomain == ["*a.com"])
        assert("if-domain and unless-domain never appear together",
               scoped?.trigger.unlessDomain == nil)
        assert("a negated-only $domain= becomes unless-domain",
               rule(for: "||track.example.com^$domain=~b.com")?.trigger.unlessDomain == ["*b.com"])

        let cosmeticRule = rule(for: "example.com##.banner")
        assert("##selector becomes css-display-none",
               cosmeticRule?.action.type == "css-display-none")
        assert("##selector keeps the selector", cosmeticRule?.action.selector == ".banner")
        assert("##selector is scoped by if-domain", cosmeticRule?.trigger.ifDomain == ["*example.com"])
        assert("##selector applies to every url in those domains",
               cosmeticRule?.trigger.urlFilter == ".*")
        assert("a generic ##selector is not domain-scoped",
               rule(for: "##.ad-slot")?.trigger.ifDomain == nil)

        assert("|https://example.com/ads| anchors both ends",
               rule(for: "|https://example.com/ads|")?.trigger.urlFilter
               == "^https://example\\.com/ads$")
        assert("* becomes .*",
               rule(for: "||example.com^*/ads/")?.trigger.urlFilter
               == "^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/?#:@]+\\.)?example\\.com[^a-z0-9_.%-].*/ads/")

        assert("a safe /regex/ rule converts", rule(for: "/ad[0-9]+\\.js/") != nil)
        // Unsupported rules must be skipped, not half-translated: one malformed rule
        // can fail the whole compile, and approximations can block the wrong thing.
        assert("an unknown option is skipped", rule(for: "||ads.example.com^$redirect=noop.js") == nil)
        assert("$important is skipped", rule(for: "||ads.example.com^$important") == nil)
        assert("a negated resource type leaves the others", rule(for: "||ads.example.com^$~script")?.trigger.resourceType
               == BlockRule.allButThePage.filter { $0 != "script" })
        assert("a cosmetic exception is skipped", rule(for: "example.com#@#.banner") == nil)
        assert("a scriptlet is not a WebKit rule", rule(for: "example.com##+js(aopr, ads)") == nil)
        assert("a procedural selector is skipped",
               rule(for: "example.com##.item:has-text(Sponsored)") == nil)
        assert("a non-ASCII pattern is skipped", rule(for: "||рекламa.example^") == nil)
        assert("an empty pattern is skipped", rule(for: "$third-party") == nil)
        assert("a mid-pattern | is skipped", rule(for: "||example.com/a|b") == nil)

        let converted = convert("""
        ! a comment
        [Adblock Plus 2.0]

        ||ads.example.com^
        @@||good.example.com^
        /(regex|alternative)/
        ||more.example.com^
        """)
        assert("comments and blank lines are not counted as rules", converted.rules == 3)
        assert("unsupported lines are counted as skipped", converted.skipped == 1)
        // Hostnames appear dot-escaped in the JSON, so match on the distinctive label.
        let good = converted.json.range(of: "good")?.lowerBound
        let more = converted.json.range(of: "more")?.lowerBound
        assert("exceptions sort after blocks, or they cancel nothing",
               good != nil && more != nil && good! > more!)
        assert("the output is valid JSON",
               (try? JSONSerialization.jsonObject(with: Data(converted.json.utf8))) != nil)

        // A site exception must never add a second condition to a trigger: WebKit
        // rejects the whole list, so the exception and every filter update fail.
        func conditionCounts(_ json: String) -> [Int] {
            let rules = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] ?? []
            return rules.map { rule in
                let trigger = rule["trigger"] as? [String: Any] ?? [:]
                return ["if-domain", "unless-domain", "if-top-url", "unless-top-url"].filter { trigger[$0] != nil }.count
            }
        }
        let scopedSource = "||track.example^$domain=a.com\n||track.example^$domain=~b.com\nsite.example##.ad\n||ads.example^\n@@||ok.example^"
        let excepted = convert(scopedSource, excludingHosts: ["Allowed.example", "other.example"])
        let exceptedRules = (try? JSONDecoder().decode([BlockRule].self, from: Data(excepted.json.utf8))) ?? []
        assert("site exceptions never give a trigger two conditions",
               !conditionCounts(excepted.json).isEmpty && conditionCounts(excepted.json).allSatisfy { $0 <= 1 })
        assert("site exceptions end the list with one ignore-previous-rules for those top URLs",
               exceptedRules.last?.isException == true && exceptedRules.last?.trigger.urlFilter == ".*"
               && exceptedRules.last?.trigger.ifTopURL?.count == 2
               && exceptedRules.dropLast().allSatisfy { $0.trigger.ifTopURL == nil })
        let variant = (try? excluding(["allowed.example"], from: convert(scopedSource).json)) ?? ""
        assert("per-profile exception variants never give a trigger two conditions",
               !conditionCounts(variant).isEmpty && conditionCounts(variant).allSatisfy { $0 <= 1 }
               && conditionCounts(variant).count == conditionCounts(convert(scopedSource).json).count + 1)
        let chunks = (try? ruleChunks(excepted.json, ruleLimit: 3)) ?? []
        assert("every compiled chunk ends with the site exception",
               chunks.count > 1 && chunks.allSatisfy { $0.contains("if-top-url") && conditionCounts($0).allSatisfy { $0 <= 1 } })

        let shipped = convert(builtin)
        assert("the built-in list converts whole", shipped.skipped == 0 && shipped.rules > 30)
        assert("the built-in list is valid JSON",
               (try? JSONSerialization.jsonObject(with: Data(shipped.json.utf8))) != nil)
        assert("the same filters hash the same way", hash(shipped.json) == hash(convert(builtin).json))
        out += BlockerFiles.check()
        out += BlockerRefreshState<String>.check()
        out += BlockerCache.check()
        out += BlockerAsyncGate.check()
        return out
    }
}

extension BlockerCache {
    package static func check() -> [(String, Bool)] {
        let available = ["foreign", "vane-old", "vane-current", "vane-last-good"]
        let protected = Set(["vane-current", "vane-last-good"])
        let swept = stale(available, keeping: protected)
        return [
            ("compiled-list cleanup preserves current and persisted last-good rules",
             swept == ["vane-old"]),
            ("compiled-list cleanup never removes another owner's cache",
             !swept.contains("foreign")),
            ("failed validation compile is retained when it became current",
             stale(["vane-current"], keeping: protected).isEmpty),
            ("failed validation compile is removable when it is unreferenced",
             stale(["vane-validation"], keeping: protected) == ["vane-validation"]),
        ]
    }
}

extension BlockerAsyncGate {
    /// A controlled reproduction of the cleanup race: removal owns the gate and pauses;
    /// promotion starts while it is paused, then must run after removal and restore the id.
    package static func check() -> [(String, Bool)] {
        final class Fixture: @unchecked Sendable {
            let lock = NSLock()
            let removalEntered = DispatchSemaphore(value: 0)
            let promotionStarted = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            var identifiers = Set(["vane-promoted"])
            func remove() { lock.withLock { _ = identifiers.remove("vane-promoted") } }
            func promote() { lock.withLock { _ = identifiers.insert("vane-promoted") } }
            func containsPromoted() -> Bool { lock.withLock { identifiers.contains("vane-promoted") } }
        }

        let gate = BlockerAsyncGate()
        let removalPause = BlockerAsyncGate(held: true)
        let fixture = Fixture()
        Task.detached {
            await gate.acquire()
            fixture.removalEntered.signal()
            await removalPause.acquire()
            removalPause.release()
            fixture.remove()
            gate.release()
        }
        guard fixture.removalEntered.wait(timeout: .now() + 2) == .success else {
            removalPause.release()
            return [("compiled-list operations serialize across WebKit suspension", false)]
        }
        Task.detached {
            fixture.promotionStarted.signal()
            await gate.acquire()
            fixture.promote()
            gate.release()
            fixture.finished.signal()
        }
        guard fixture.promotionStarted.wait(timeout: .now() + 2) == .success else {
            removalPause.release()
            return [("compiled-list operations serialize across WebKit suspension", false)]
        }
        removalPause.release()
        let completed = fixture.finished.wait(timeout: .now() + 2) == .success
        return [("a newly promoted compiled identifier cannot be left removed",
                 completed && fixture.containsPromoted())]
    }
}

extension BlockerRefreshState where Value == String {
    static func check() -> [(String, Bool)] {
        var state = Self()
        let first = state.begin()
        state.finish(.success("working"), generation: first)
        let failed = state.begin()
        state.finish(.failure(BlockerFiles.Failure("compiler failure")), generation: failed)
        let retained = state.current == "working"
        let obsolete = state.begin()
        let newest = state.begin()
        state.finish(.success("newest"), generation: newest)
        let rejected = !state.finish(.success("obsolete"), generation: obsolete)
        _ = state.finish(.failure(BlockerFiles.Failure("late failure")), generation: obsolete)
        return [("failed filter compilation retains working rules", retained),
                ("out-of-order filter refresh cannot replace current rules", rejected && state.current == "newest")]
    }
}
