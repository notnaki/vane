import AppKit
import WebKit
import Combine
import VaneCore

/// Ad and tracker blocking through `WKContentRuleListStore` — WebKit's own declarative
/// blocker. The rules are compiled to bytecode once and evaluated inside the network
/// process, so there is no injected JavaScript, nothing to run per page, and a blocked
/// request never leaves the machine.
///
/// ponytail: this converts a documented *subset* of EasyList syntax, not all of it.
/// WebKit's trigger vocabulary genuinely cannot express the rest (no `$important`, no
/// `$redirect`, or procedural selectors), so anything outside
/// the subset is counted and dropped rather than half-translated into a rule that quietly
/// blocks the wrong thing. Upgrade path the day that stops being enough: vendor AdGuard's
/// SafariConverter instead of growing this file.
@MainActor package enum Blocker: BlockerRuleConverting {
    private static var incognitoEnabled = true

    // MARK: - Public API

    /// Per profile: one profile can browse with the blocker off without turning it off for
    /// the others. The default profile keeps the un-suffixed key, so an existing preference
    /// carries over.
    package static func enabled(for profileID: UUID) -> Bool {
        if profileID == Profile.incognito.id { return incognitoEnabled }
        return UserDefaults.vane.object(forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) as? Bool ?? true
    }

    package static func setEnabled(_ on: Bool, for profileID: UUID) {
        if profileID == Profile.incognito.id { incognitoEnabled = on }
        else { UserDefaults.vane.set(on, forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) }
        refresh()
    }

    private static var privateSiteExceptions: [String] = []

    package static func siteExceptions(for profileID: UUID) -> [String] {
        if profileID == Profile.incognito.id { return privateSiteExceptions }
        return UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey("blockerSiteExceptions", profileID)) ?? []
    }

    package static func enabled(for profileID: UUID, url: URL?) -> Bool {
        enabled(for: profileID) && !siteExceptions(for: profileID).contains(url?.host?.lowercased() ?? "")
    }

    package static func setSiteException(_ host: String, allowed: Bool, profileID: UUID, recompile: Bool = true) {
        let host = host.lowercased()
        guard !host.isEmpty else { return }
        var hosts = Set(siteExceptions(for: profileID))
        if allowed { hosts.insert(host) } else { hosts.remove(host) }
        if profileID == Profile.incognito.id { privateSiteExceptions = hosts.sorted() }
        else { UserDefaults.vane.set(hosts.sorted(), forKey: ProfileManager.defaultsKey("blockerSiteExceptions", profileID)) }
        SiteChanges.shared.bump()
        BlockerStatus.shared.revision &+= 1
        if recompile { refresh() }
    }

    package static func exceptionKey(_ profileID: UUID, hosts: [String]) -> String {
        profileID.uuidString + ":" + hash(hosts.sorted().joined(separator: "\n"))
    }

    private static func list(for profileID: UUID) -> [WKContentRuleList]? {
        let hosts = siteExceptions(for: profileID)
        if hosts.isEmpty { return compiled }
        return profileLists[exceptionKey(profileID, hosts: hosts)]
            ?? profileLists.first { $0.key.hasPrefix(profileID.uuidString + ":") }?.value ?? compiled
    }

    /// Attach the compiled list to a web view that is about to be created. Synchronous and
    /// cheap; if the first compile has not finished yet this does nothing and `refresh()`
    /// picks the tab up when it lands.
    package static func apply(to configuration: WKWebViewConfiguration,
                      profileID: UUID = ProfileManager.shared.active.id) {
        apply(to: configuration.userContentController, profileID: profileID)
    }

    /// The same, for a caller that is building the controller rather than the configuration
    /// around it — a popup's, which arrives sharing the opener's and is given one of its own.
    /// See `Tab.contentController`.
    static func apply(to controller: WKUserContentController,
                      profileID: UUID = ProfileManager.shared.active.id) {
        controllers.object(forKey: controller)?.list?.forEach(controller.remove)
        let previous = controllers.object(forKey: controller)
        let on = enabled(for: profileID)
        let next = on ? list(for: profileID) : nil
        next?.forEach(controller.add)
        let script = on ? scriptletScript(for: profileID) : nil
        if script !== previous?.script {
            // No public API removes one user script. Keep the others and their order, and put
            // the scriptlets last so Vane's own page-world scripts start with unpatched globals.
            let others = controller.userScripts.filter { $0 !== previous?.script }
            controller.removeAllUserScripts()
            others.forEach(controller.addUserScript)
            if let script { controller.addUserScript(script) }
        }
        controllers.setObject(Attachment(profileID: profileID, list: next, script: script), forKey: controller)
        ExtensionFilterBridge.apply(to: controller, profileID: profileID)
    }

    /// Recompile from the current sources and reattach to every live web view. Cheap after
    /// the first run — the identifier is a hash of the generated JSON, so an unchanged
    /// filter set is a store lookup rather than a compile. Call it at startup. The work is
    /// VaneBlocker's (`BlockerHooks.refresh`).
    package static func refresh(completion: (() -> Void)? = nil) {
        BlockerHooks.refresh(completion)
    }

    /// Add a filter list from disk. Anything in EasyList syntax works — uBlock/AdGuard
    /// subscription files, a hand-written list, whatever the user already has.
    package static func chooseAndAddList() {
        BlockerHooks.chooseAndAddList()
    }

    /// Reattach the current lists to every live web view after a refresh. Includes hover
    /// previews and Easel live views, which are not browser tabs. Weak keys do not keep
    /// those temporary renderers alive.
    package static func reattachAll() {
        for controller in controllers.keyEnumerator().allObjects.compactMap({ $0 as? WKUserContentController }) {
            guard let attachment = controllers.object(forKey: controller) else { continue }
            apply(to: controller, profileID: attachment.profileID)
        }
    }

    // MARK: - Compiled state

    /// Written by VaneBlocker's compile; read here by the synchronous `apply`.
    package static var refreshState = BlockerRefreshState<[WKContentRuleList]>()
    package static var compiled: [WKContentRuleList]? { refreshState.current }
    package static var profileLists: [String: [WKContentRuleList]] = [:]
    static func closePrivateRules() { BlockerHooks.closePrivateRules() }
    /// Private per-site and on/off choices end with the session, and so does the compiled
    /// list that names those sites on disk.
    static func endPrivateSession() {
        guard !privateSiteExceptions.isEmpty || !incognitoEnabled || BlockerHooks.hasPrivateRules() else { return }
        privateSiteExceptions = []
        incognitoEnabled = true
        // A new private window may have made choices of its own by the time this lands.
        refresh { if privateSiteExceptions.isEmpty { closePrivateRules() } }
    }
    package static func hasCurrentExceptionVariant(for profile: UUID) -> Bool {
        profileLists[exceptionKey(profile, hosts: siteExceptions(for: profile))] != nil
    }
    private final class Attachment {
        let profileID: UUID
        let list: [WKContentRuleList]?
        let script: WKUserScript?
        init(profileID: UUID, list: [WKContentRuleList]?, script: WKUserScript?) {
            self.profileID = profileID; self.list = list; self.script = script
        }
    }

    /// Scriptlet table from the last good compile, and one script per site-exception set.
    private static var scriptletTable = ""
    private static var scriptletScripts: [[String]: WKUserScript] = [:]
    package static func setScriptletTable(_ table: String) {
        if scriptletTable != table { scriptletTable = table; scriptletScripts = [:] }
    }
    private static func scriptletScript(for profileID: UUID) -> WKUserScript? {
        let hosts = siteExceptions(for: profileID).sorted()
        if let cached = scriptletScripts[hosts] { return cached }
        // Drop sets no profile has any more, such as before a site exception was added.
        let inUse = Set((ProfileManager.shared.profiles.map(\.id) + [Profile.incognito.id]).map { siteExceptions(for: $0).sorted() })
        scriptletScripts = scriptletScripts.filter { inUse.contains($0.key) }
        guard let source = Scriptlets.source(table: scriptletTable, siteExceptions: hosts) else { return nil }
        // Page world, every frame, document start: before the page's own first script.
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        scriptletScripts[hosts] = script
        return script
    }
    private static let controllers = NSMapTable<WKUserContentController, Attachment>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    package nonisolated static var importedDirectory: URL { Store.directory.appendingPathComponent("FilterLists", isDirectory: true) }

    package nonisolated static func excluding(_ hosts: [String], from json: String) throws -> String {
        let rules = try JSONDecoder().decode([BlockRule].self, from: Data(json.utf8)) + siteExceptionRules(hosts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return String(decoding: try encoder.encode(rules), as: UTF8.self)
    }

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
        assert("a negated resource type is skipped", rule(for: "||ads.example.com^$~script") == nil)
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

/// Vane owns only identifiers with its prefix. The protected set is captured after a new
/// last-good identifier is published, so cleanup can never remove the recovery target.
package enum BlockerCache {
    package static func stale(_ available: [String], keeping protected: Set<String>) -> [String] {
        available.filter { $0.hasPrefix("vane-") && !protected.contains($0) }
    }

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

/// Serializes WebKit list-store operations across their suspension points. A refresh may
/// begin while an old cleanup is awaiting WebKit, but it cannot publish its identifier until
/// that cleanup releases the gate; if the old task removed the wanted identifier, the newer
/// build recompiles it before publishing.
package final class BlockerAsyncGate: @unchecked Sendable {
    private let stateLock = NSLock()
    private var held: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    package init(held: Bool = false) { self.held = held }

    package func acquire() async {
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if held {
                waiters.append(continuation)
                stateLock.unlock()
            } else {
                held = true
                stateLock.unlock()
                continuation.resume()
            }
        }
    }

    package func release() {
        stateLock.lock()
        let next = waiters.isEmpty ? nil : waiters.removeFirst()
        if next == nil { held = false }
        stateLock.unlock()
        next?.resume()
    }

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

/// Only the newest refresh may publish. Failed candidates leave the current value intact.
package struct BlockerRefreshState<Value> {
    package private(set) var current: Value?
    private var generation: UInt64 = 0
    package init() {}
    package mutating func begin() -> UInt64 { generation &+= 1; return generation }
    package func isCurrent(_ candidate: UInt64) -> Bool { candidate == generation }
    @discardableResult
    package mutating func finish(_ result: Result<Value, Error>, generation candidate: UInt64) -> Bool {
        guard isCurrent(candidate) else { return false }
        if case let .success(value) = result { current = value }
        return true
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
