import AppKit
import WebKit
import Combine

// MARK: - The rule shape WebKit compiles

/// One content-blocker rule, in WebKit's own vocabulary. Encodable so the JSON is
/// generated rather than string-built — a hand-built rule with a stray comma fails the
/// whole compile, and a failed compile means no blocking at all.
///
/// Declaration order is the encoding order, so the same filter text always produces the
/// same bytes. That matters: the JSON's hash is the compile-cache identifier.
private struct BlockRule: Codable, Equatable {
    struct Trigger: Codable, Equatable {
        var urlFilter: String
        var urlFilterIsCaseSensitive: Bool?
        var ifDomain: [String]?
        var unlessDomain: [String]?
        var resourceType: [String]?
        var loadType: [String]?
        var unlessTopURL: [String]?

        enum CodingKeys: String, CodingKey {
            case urlFilter     = "url-filter"
            case urlFilterIsCaseSensitive = "url-filter-is-case-sensitive"
            case ifDomain      = "if-domain"
            case unlessDomain  = "unless-domain"
            case resourceType  = "resource-type"
            case loadType      = "load-type"
            case unlessTopURL = "unless-top-url"
        }
    }

    struct Action: Codable, Equatable {
        var type: String
        var selector: String?
    }

    var trigger: Trigger
    var action: Action

    var isException: Bool { action.type == "ignore-previous-rules" }
}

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
@MainActor enum Blocker {
    private static var incognitoEnabled = true

    // MARK: - Public API

    /// Off is a real choice (some sites break, some users pay for the ads), so it persists.
    /// Defaults on — a browser that ships a blocker and leaves it off ships nothing.
    static var enabled: Bool {
        get { enabled(for: ProfileManager.shared.active.id) }
        set { setEnabled(newValue, for: ProfileManager.shared.active.id) }
    }

    /// Per profile: one profile can browse with the blocker off without turning it off for
    /// the others. The default profile keeps the un-suffixed key, so an existing preference
    /// carries over.
    static func enabled(for profileID: UUID) -> Bool {
        if profileID == Profile.incognito.id { return incognitoEnabled }
        return UserDefaults.vane.object(forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) as? Bool ?? true
    }

    static func setEnabled(_ on: Bool, for profileID: UUID) {
        if profileID == Profile.incognito.id { incognitoEnabled = on }
        else { UserDefaults.vane.set(on, forKey: ProfileManager.defaultsKey("blockerEnabled", profileID)) }
        refresh()
    }

    private static var privateSiteExceptions: [String] = []

    static func siteExceptions(for profileID: UUID) -> [String] {
        if profileID == Profile.incognito.id { return privateSiteExceptions }
        return UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey("blockerSiteExceptions", profileID)) ?? []
    }

    static func enabled(for profileID: UUID, url: URL?) -> Bool {
        enabled(for: profileID) && !siteExceptions(for: profileID).contains(url?.host?.lowercased() ?? "")
    }

    static func setSiteException(_ host: String, allowed: Bool, profileID: UUID, recompile: Bool = true) {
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

    private static func exceptionKey(_ profileID: UUID, hosts: [String]) -> String {
        profileID.uuidString + ":" + hash(hosts.sorted().joined(separator: "\n"))
    }

    private static func list(for profileID: UUID) -> WKContentRuleList? {
        let hosts = siteExceptions(for: profileID)
        if hosts.isEmpty { return compiled }
        return profileLists[exceptionKey(profileID, hosts: hosts)]
            ?? profileLists.first { $0.key.hasPrefix(profileID.uuidString + ":") }?.value ?? compiled
    }

    /// Attach the compiled list to a web view that is about to be created. Synchronous and
    /// cheap; if the first compile has not finished yet this does nothing and `refresh()`
    /// picks the tab up when it lands.
    static func apply(to configuration: WKWebViewConfiguration,
                      profileID: UUID = ProfileManager.shared.active.id) {
        apply(to: configuration.userContentController, profileID: profileID)
    }

    /// The same, for a caller that is building the controller rather than the configuration
    /// around it — a popup's, which arrives sharing the opener's and is given one of its own.
    /// See `Tab.contentController`.
    static func apply(to controller: WKUserContentController,
                      profileID: UUID = ProfileManager.shared.active.id) {
        if let attached = controllers.object(forKey: controller)?.list { controller.remove(attached) }
        let previous = controllers.object(forKey: controller)
        let on = enabled(for: profileID)
        let next = on ? list(for: profileID) : nil
        if let next { controller.add(next) }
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
    /// filter set is a store lookup rather than a compile. Call it at startup.
    private static var pendingReloads: [() -> Void] = []

    static func refresh(completion: (() -> Void)? = nil) {
        if let completion { pendingReloads.append(completion) }
        let generation = refreshState.begin()
        BlockerStatus.shared.updating = true
        Task {
            let wanted = enabled(for: Profile.incognito.id)
                || ProfileManager.shared.profiles.contains { enabled(for: $0.id) }
            if wanted {
                do {
                    let fresh = try await build()
                    guard refreshState.isCurrent(generation) else { return }
                    // Keep accepted base rules available for site troubleshooting even
                    // when a legacy source disappears. No private host is in this snapshot.
                    let snapshot = Snapshot(json: fresh.json, report: fresh.report, scriptlets: fresh.scriptlets)
                    try await writeSnapshot(snapshot, generation: generation)
                    guard refreshState.finish(.success(fresh.base), generation: generation) else { return }
                    profileLists = fresh.profiles
                    setScriptletTable(fresh.scriptlets)
                    UserDefaults.vane.set(fresh.base.identifier, forKey: "blockerLastGoodList")
                    let saved = fresh.profiles.filter { !$0.key.hasPrefix(Profile.incognito.id.uuidString + ":") }
                    UserDefaults.vane.set(saved.mapValues { $0.identifier! }, forKey: "blockerLastGoodProfiles")
                    BlockerStatus.shared.report = fresh.report
                    BlockerStatus.shared.message = fresh.sourceFailure.map { "Previous working rules active. " + $0 }
                        ?? "Working rules active · " + fresh.report.summary
                    lastFailure = nil
                    // Publish first: recovery must always name a list that still exists.
                    // Only then can prior Vane-owned compile results be swept.
                    await sweepCompiledLists(keeping: fresh.base.identifier, generation: generation)
                } catch {
                    // On relaunch, recover the last successful WebKit list even if an
                    // imported source has since gone missing or become unreadable.
                    if compiled == nil,
                       let id = UserDefaults.vane.string(forKey: "blockerLastGoodList"),
                       let store = WKContentRuleListStore.default(),
                       let previous = try? await store.contentRuleList(forIdentifier: id) {
                        var recovered: [String: WKContentRuleList] = [:]
                        for (key, identifier) in UserDefaults.vane.dictionary(forKey: "blockerLastGoodProfiles") as? [String: String] ?? [:] {
                            if let list = try? await store.contentRuleList(forIdentifier: identifier) { recovered[key] = list }
                        }
                        let snapshot = try? await Task.detached(priority: .utility, operation: {
                            try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: snapshotURL))
                        }).value
                        guard refreshState.finish(.success(previous), generation: generation) else { return }
                        profileLists = recovered
                        setScriptletTable(snapshot?.scriptlets ?? "")
                    }
                    guard refreshState.finish(.failure(error), generation: generation) else { return }
                    let detail = error.localizedDescription
                    BlockerStatus.shared.message = (compiled == nil ? "Content blocking unavailable. " : "Previous working rules active. ") + detail
                    if lastFailure != detail {
                        lastFailure = detail
                        NSLog("[vane] content blocker update failed: %@", detail)
                        Toasts.show(compiled == nil
                            ? "Content blocking couldn’t start. " + detail
                            : "Filter update failed; previous blocking rules remain active. " + detail)
                    }
                }
            }
            guard refreshState.isCurrent(generation) else { return }
            BlockerStatus.shared.updating = false
            SiteChanges.shared.bump()
            // Include hover previews and Easel live views, which are not browser tabs.
            // Weak keys do not keep those temporary renderers alive.
            for controller in controllers.keyEnumerator().allObjects.compactMap({ $0 as? WKUserContentController }) {
                guard let attachment = controllers.object(forKey: controller) else { continue }
                apply(to: controller, profileID: attachment.profileID)
            }
            let reloads = pendingReloads
            pendingReloads.removeAll()
            reloads.forEach { $0() }
        }
    }

    /// Add a filter list from disk. Anything in EasyList syntax works — uBlock/AdGuard
    /// subscription files, a hand-written list, whatever the user already has.
    static func chooseAndAddList() {
        let panel = NSOpenPanel()
        panel.title = "Add Filter List"
        panel.message = "Choose a filter list in EasyList syntax (.txt) — an EasyList, "
            + "EasyPrivacy or uBlock Origin subscription file, or your own rules."
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let file = panel.url else { return }

        let alert = StyledAlert()
        alert.symbol = "shield.lefthalf.filled"
        Task {
            await compileGate.acquire()
            defer { compileGate.release() }
            var validationID: String?
            var importReport: BlockerReport?
            do {
                guard let ruleStore = WKContentRuleListStore.default() else {
                    throw BlockerFiles.Failure("WebKit’s content-blocking store is unavailable.")
                }
                let currentSources = try await Task.detached(priority: .utility) { try sources() }.value
                let prepared = try await prepareImportedFile(file, sources: currentSources)
                let (text, report, candidate, candidateID) = prepared
                importReport = report
                validationID = candidateID
                guard try await ruleStore.compileContentRuleList(forIdentifier: candidateID,
                                                                 encodedContentRuleList: candidate) != nil else {
                    throw BlockerFiles.Failure("WebKit could not compile that filter list.")
                }
                let name = try await Task.detached(priority: .utility) {
                    try BlockerFiles.importList(text, into: importedDirectory)
                }.value
                var names = UserDefaults.vane.stringArray(forKey: "blockerImportedLists") ?? []
                if !names.contains(name) { names.append(name) }
                UserDefaults.vane.set(names, forKey: "blockerImportedLists")
                var titles = UserDefaults.vane.dictionary(forKey: "blockerImportedNames") as? [String: String] ?? [:]
                titles[name] = file.lastPathComponent
                UserDefaults.vane.set(titles, forKey: "blockerImportedNames")
            } catch {
                if let validationID { await removeValidationCompileIfUnreferenced(validationID) }
                alert.alertStyle = .warning
                alert.messageText = "Couldn’t add that filter list."
                alert.informativeText = error.localizedDescription
                alert.runModal()
                return
            }
            refresh()

            guard let report = importReport else { return }
            let success = makeImportSuccessAlert(report)
            if success.runModal() == .alertSecondButtonReturn {
                BlockerSettingsSection.showReport(report, title: file.lastPathComponent)
            }
        }
    }

    /// Kept separate from presentation so the file read/converter worker is exercised
    /// without opening a panel, granting a real file, or invoking WebKit.
    static func prepareImportedFile(_ file: URL, sources: [String]) async throws -> (String, BlockerReport, String, String) {
        try await Task.detached(priority: .utility) {
            let accessed = file.startAccessingSecurityScopedResource()
            defer { if accessed { file.stopAccessingSecurityScopedResource() } }
            let text = try BlockerFiles.readText(file)
            let result = try convertBoundedSources([text])
            guard result.rules > 0 else { throw BlockerFiles.Failure("That file contains no usable EasyList rules. " + result.report.summary) }
            let candidate = try convertBoundedSources(sources + [text]).json
            return (text, result.report, candidate, "vane-\(hash(candidate))")
        }.value
    }

    static func makeImportSuccessAlert(_ report: BlockerReport) -> StyledAlert {
        let alert = StyledAlert()
        alert.symbol = "shield.lefthalf.filled"
        alert.messageText = "Added \(report.rules) rule\(report.rules == 1 ? "" : "s")."
        alert.informativeText = report.summary
        alert.addButton(withTitle: "Done")
        if report.skipped > 0 { alert.addButton(withTitle: "Unsupported Rules…") }
        return alert
    }

    // MARK: - Compilation

    private static var refreshState = BlockerRefreshState<WKContentRuleList>()
    private static let compileGate = BlockerAsyncGate()
    private static var compiled: WKContentRuleList? { refreshState.current }
    private static var lastFailure: String?
    private static var profileLists: [String: WKContentRuleList] = [:]
    private static var privateCache: BlockerPrivateCache?
    static func closePrivateRules() { privateCache?.close(); privateCache = nil }
    static func hasCurrentExceptionVariant(for profile: UUID) -> Bool {
        profileLists[exceptionKey(profile, hosts: siteExceptions(for: profile))] != nil
    }
    private final class Attachment {
        let profileID: UUID
        let list: WKContentRuleList?
        let script: WKUserScript?
        init(profileID: UUID, list: WKContentRuleList?, script: WKUserScript?) {
            self.profileID = profileID; self.list = list; self.script = script
        }
    }

    /// Scriptlet table from the last good compile, and one script per site-exception set.
    private static var scriptletTable = ""
    private static var scriptletScripts: [[String]: WKUserScript] = [:]
    private static func setScriptletTable(_ table: String) {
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

    private struct Compilation {
        var base: WKContentRuleList
        var profiles: [String: WKContentRuleList]
        var report: BlockerReport
        var json: String
        var scriptlets: String
        var sourceFailure: String?
    }
    private static let snapshotGate = BlockerAsyncGate()
    private static func writeSnapshot(_ snapshot: Snapshot, generation: UInt64) async throws {
        await snapshotGate.acquire()
        defer { snapshotGate.release() }
        guard refreshState.isCurrent(generation) else { return }
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: snapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
        }.value
    }
    private struct Snapshot: Codable, Sendable {
        var json: String
        var report: BlockerReport
        var scriptlets: String? // Absent in snapshots written before scriptlet support.
    }
    private nonisolated static var snapshotURL: URL { Store.directory.appendingPathComponent("FilterLists/last-good-rules.json") }
    private static var protectedIdentifiers: Set<String> {
        Set(([compiled?.identifier, UserDefaults.vane.string(forKey: "blockerLastGoodList")].compactMap { $0 })
            + profileLists.values.compactMap { $0.identifier }
            + Array((UserDefaults.vane.dictionary(forKey: "blockerLastGoodProfiles") as? [String: String] ?? [:]).values))
    }
    nonisolated static var importedDirectory: URL { Store.directory.appendingPathComponent("FilterLists", isDirectory: true) }

    /// Sweep only after the caller has persisted `identifier` as last-good. Re-read both
    /// protected identifiers after WebKit answers so a newer refresh that ran while this
    /// task was suspended cannot lose its current or recovery entry.
    private static func sweepCompiledLists(keeping identifier: String, generation: UInt64) async {
        await compileGate.acquire()
        defer { compileGate.release() }
        guard refreshState.isCurrent(generation) else { return }
        guard let store = WKContentRuleListStore.default(),
              let available = await store.availableIdentifiers() else { return }
        let protected = protectedIdentifiers.union([identifier])
        for stale in BlockerCache.stale(available, keeping: protected) {
            guard refreshState.isCurrent(generation) else { return }
            try? await store.removeContentRuleList(forIdentifier: stale)
        }
    }

    /// A prospective import compile is disposable when persistence fails, unless another
    /// refresh has meanwhile published that same identifier as current or last-good.
    private static func removeValidationCompileIfUnreferenced(_ identifier: String) async {
        let protected = protectedIdentifiers
        guard BlockerCache.stale([identifier], keeping: protected) == [identifier],
              let store = WKContentRuleListStore.default() else { return }
        try? await store.removeContentRuleList(forIdentifier: identifier)
    }

    /// nonisolated, and called from `build`'s detached task: resolving a dozen bookmarks
    /// and reading the filter lists off disk is file work, not UI work, and it used to
    /// happen on the main actor at launch with the first page already loading.
    private nonisolated static func sources(includeSubscriptions: Bool = true, includeLinked: Bool = true) throws -> [String] {
        var files: [URL] = []
        // Resolve legacy selections without ScopedPaths.urls: that helper drops failed
        // bookmarks, which would silently discard part of the user's blocking rules.
        var accessed: [URL] = []
        defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
        for entry in UserDefaults.vane.array(forKey: "blockerLists") ?? [] {
            let url: URL
            if let data = entry as? Data {
                var stale = false
                guard let resolved = (try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale))
                    ?? (try? URL(resolvingBookmarkData: data, options: [], bookmarkDataIsStale: &stale)) else {
                    throw BlockerFiles.Failure("A previously added filter file is unavailable. Reconnect its drive or restore the file.")
                }
                url = resolved
            } else if let path = entry as? String {
                url = URL(fileURLWithPath: path)
            } else {
                throw BlockerFiles.Failure("A saved filter file reference is unreadable. Restore your filter-list settings.")
            }
            if url.startAccessingSecurityScopedResource() { accessed.append(url) }
            files.append(url)
        }
        for name in UserDefaults.vane.stringArray(forKey: "blockerImportedLists") ?? [] {
            guard name == URL(fileURLWithPath: name).lastPathComponent, name.hasSuffix(".txt") else {
                throw BlockerFiles.Failure("A saved filter-list filename is invalid.")
            }
            files.append(importedDirectory.appendingPathComponent(name))
        }
        var text = try BlockerFiles.sourceTexts(builtin: builtin, files: files)
        if includeSubscriptions {
            for item in try FilterSubscriptions.read(directory: FilterSubscriptions.directory) {
                text.append(item.text)
            }
        }
        if includeLinked {
            text += try LocalFilterSources.read(defaults: .vane).filter(\.enabled).map(\.text)
        }
        return text
    }

    /// Compile the full candidate before touching any installed rules. A failed source
    /// read or compiler response is an error, never an empty replacement list.
    private static func build() async throws -> Compilation {
        await compileGate.acquire()
        defer { compileGate.release() }
        do {
            let text = try await Task.detached(priority: .utility) { try sources() }.value
            return try await compile(text)
        } catch {
            let failure = error.localizedDescription
            guard let snapshot = try? await Task.detached(priority: .utility, operation: {
                try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: snapshotURL))
            }).value else { throw error }
            var recovered = try await compile(base: BlockerConversion(json: snapshot.json, report: snapshot.report,
                                                                           scriptlets: snapshot.scriptlets ?? ""))
            recovered.sourceFailure = failure
            return recovered
        }
    }

    /// Keep validation and the manifest write under the same source gate as disk imports.
    /// An import cannot commit a different source set between validation and acceptance.
    static func commitSubscriptions(_ subscriptionText: String, items: [FilterSubscription]) async throws {
        let admission = ICloudApplyContext.admission
        try admission?.check()
        await compileGate.acquire()
        defer { compileGate.release() }
        try admission?.check()
        let text = try await Task.detached(priority: .utility) {
            try sources(includeSubscriptions: false) + items.map(\.text)
        }.value
        _ = try await compile(text)
        try admission?.check()
        try await Task.detached(priority: .utility) {
            try admission?.check()
            try FilterSubscriptions.write(items, directory: FilterSubscriptions.directory, admission: admission)
        }.value
    }

    /// Linked snapshots share the import/subscription gate. Compile every source and
    /// profile exception before publishing the single portable snapshot document.
    static func commitLinkedSources(_ items: [LocalFilterSource]) async throws {
        await compileGate.acquire()
        defer { compileGate.release() }
        let text = try await Task.detached(priority: .utility) {
            try sources(includeLinked: false) + items.filter(\.enabled).map(\.text)
        }.value
        _ = try await compile(text)
        try await Task.detached(priority: .utility) {
            try LocalFilterSources.write(items, defaults: .vane)
        }.value
    }

    private static func compile(_ texts: [String]) async throws -> Compilation {
        let base = try await Task.detached(priority: .utility) { try convertBoundedSources(texts) }.value
        return try await compile(base: base)
    }

    private static func compile(base: BlockerConversion) async throws -> Compilation {
        guard let store = WKContentRuleListStore.default() else {
            throw BlockerFiles.Failure("WebKit’s content-blocking store is unavailable. Try restarting Vane.")
        }
        let profileIDs = ProfileManager.shared.profiles.map(\.id) + [Profile.incognito.id]
        let exceptions = profileIDs.map { ($0, siteExceptions(for: $0)) }.filter { !$0.1.isEmpty }
        guard base.rules > 0 else { throw BlockerFiles.Failure("The filter lists contain no usable rules.") }
        func compiledList(_ json: String, store: WKContentRuleListStore) async throws -> WKContentRuleList {
            let id = "vane-\(hash(json))"
            if let hit = try? await store.contentRuleList(forIdentifier: id) { return hit }
            do {
                guard let fresh = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) else {
                    throw BlockerFiles.Failure("WebKit did not return compiled rules.")
                }
                return fresh
            } catch {
                throw BlockerFiles.Failure("WebKit couldn’t compile the filter lists. Previous working rules remain active. " + error.localizedDescription)
            }
        }
        let compiledBase = try await compiledList(base.json, store: store)
        var variants: [String: WKContentRuleList] = [:]
        for (profile, hosts) in exceptions {
            let json = try await Task.detached(priority: .utility) { try excluding(hosts, from: base.json) }.value
            let variantStore: WKContentRuleListStore
            if profile == Profile.incognito.id {
                if privateCache == nil { privateCache = try await BlockerPrivateCache.create() }
                guard let privateCache else { throw BlockerFiles.Failure("The private filter store is unavailable.") }
                variantStore = privateCache.store
            } else { variantStore = store }
            variants[exceptionKey(profile, hosts: hosts)] = try await compiledList(json, store: variantStore)
        }
        return Compilation(base: compiledBase, profiles: variants, report: base.report, json: base.json, scriptlets: base.scriptlets)
    }

    private nonisolated static func excluding(_ hosts: [String], from json: String) throws -> String {
        var rules = try JSONDecoder().decode([BlockRule].self, from: Data(json.utf8))
        let patterns = hosts.sorted().map { "^https?://" + NSRegularExpression.escapedPattern(for: $0.lowercased()) + "(:[0-9]+)?/" }
        for index in rules.indices where !rules[index].isException { rules[index].trigger.unlessTopURL = patterns }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return String(decoding: try encoder.encode(rules), as: UTF8.self)
    }

    /// FNV-1a. `hashValue` is seeded per process, which would miss the cache every launch.
    private nonisolated static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 36)
    }

    // MARK: - EasyList → content-rule-list JSON

    /// Supported: `||domain^` host anchors, `|` start/end anchors, `*` wildcards,
    /// `@@` exceptions, `$third-party` / `$~third-party`, the resource-type options
    /// (`script`, `image`, `stylesheet`, `document`, `subdocument`, `font`, `media`,
    /// `xmlhttprequest`, `websocket`, `ping`, `popup`), positive-only or negative-only `$domain` restrictions, and
    /// `domains##selector` cosmetic rules, `$match-case`, and exact resource exclusions
    /// within an explicit positive resource set.
    ///
    /// Also supports a conservative ASCII regex subset and exact network `$badfilter`.
    /// `##+js(…)` scriptlets go to `Scriptlets` (a page script, not a WebKit rule) and count
    /// as rules when the library has them.
    /// Skipped and counted: other regex constructs, `#@#` / `#?#` / `#$#` cosmetic variants,
    /// unknown scriptlets, procedural selectors, negative-only or aggregated resource exclusions, `$important`,
    /// `$redirect`, `$csp`, `$removeparam`, non-ASCII patterns, and anything with an
    /// option this does not know — an unknown option can invert a rule's meaning, so an
    /// unrecognised one drops the whole line.
    nonisolated static func convert(_ text: String, excludingHosts: [String] = []) -> BlockerConversion {
        convertSources([text], excludingHosts: excludingHosts)
    }

    /// Admission before allocating line arrays/rules. Reject the whole candidate so a
    /// limit never silently drops part of an installed blocking policy.
    nonisolated static func convertBoundedSources(_ texts: [String]) throws -> BlockerConversion {
        try validateSourceBounds(texts)
        return convertSources(texts)
    }

    nonisolated static func validateSourceBounds(_ texts: [String]) throws {
        var bytes = 0
        var lines = 0
        for text in texts {
            bytes += text.utf8.count
            guard bytes <= 64 * 1024 * 1024 else { throw BlockerFiles.Failure("Combined filter lists exceed the 64 MB limit. Previous rules remain active.") }
            var lineLength = 0
            var previousWasCR = false
            for byte in text.utf8 {
                if byte == 10 || byte == 13 {
                    if byte != 10 || !previousWasCR { lines += 1 }
                    previousWasCR = byte == 13
                    lineLength = 0
                    guard lines <= 1_000_000 else { throw BlockerFiles.Failure("Combined filter lists exceed the one million line limit. Previous rules remain active.") }
                } else {
                    previousWasCR = false
                    lineLength += 1
                    guard lineLength <= 64 * 1024 else { throw BlockerFiles.Failure("A filter rule exceeds the 64 KB line limit. Previous rules remain active.") }
                }
            }
            lines += 1
        }
        guard lines <= 1_000_000 else { throw BlockerFiles.Failure("Combined filter lists exceed the one million line limit. Previous rules remain active.") }
    }

    nonisolated static func convertSources(_ texts: [String], excludingHosts: [String] = []) -> BlockerConversion {
        // Preprocess across all sources, but never execute unsupported conditional
        // branches. A badfilter removes one filter identity, not every rule matching
        // that URL (which an ignore-previous-rules action would incorrectly do).
        var disabled = Set<String>()
        for text in texts {
            var depth = 0
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("!#if") { depth += 1; continue }
                if line.hasPrefix("!#endif") { depth = max(0, depth - 1); continue }
                if depth == 0, let target = badfilterTarget(line) { disabled.insert(networkIdentity(target)) }
            }
        }
        var rules: [BlockRule] = []
        var report = BlockerReport()
        var scriptlets = Scriptlets.Table()
        for (source, text) in texts.enumerated() {
            var conditionalDepth = 0
            for (index, raw) in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("!#if") { conditionalDepth += 1; continue }
                if line.hasPrefix("!#endif") { conditionalDepth = max(0, conditionalDepth - 1); continue }
                if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
                if conditionalDepth == 0, badfilterTarget(line) != nil { continue }
                if conditionalDepth == 0, disabled.contains(networkIdentity(line)), !line.contains("#") { continue }
                var scriptlet = conditionalDepth == 0 ? Scriptlets.parse(line) : nil
                if case .rule(let parsed) = scriptlet {
                    if scriptlets.add(parsed) { continue }
                    scriptlet = .unsupported("Scriptlet table full")
                }
                if conditionalDepth == 0, scriptlet == nil, var rule = rule(for: line) {
                    if !excludingHosts.isEmpty, !rule.isException {
                        rule.trigger.unlessTopURL = excludingHosts.sorted().map {
                            "^https?://" + NSRegularExpression.escapedPattern(for: $0.lowercased()) + "(:[0-9]+)?/"
                        }
                    }
                    rules.append(rule)
                } else {
                    var reason = conditionalDepth > 0 ? "Conditional rule" : unsupportedReason(line)
                    if case .unsupported(let why) = scriptlet { reason = why }
                    report.skipped += 1
                    report.reasonCounts[reason, default: 0] += 1
                    if report.diagnostics.count < 20 {
                        report.diagnostics.append(.init(line: index + 1, reason: reason, sample: String(line.prefix(240)), source: source + 1))
                    }
                }
            }
        }
        // Exceptions must follow blocks across all sources.
        let ordered = rules.filter { !$0.isException } + rules.filter { $0.isException }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let data = (try? encoder.encode(ordered)) ?? Data("[]".utf8)
        report.rules = ordered.count + scriptlets.count
        return BlockerConversion(json: String(decoding: data, as: UTF8.self), report: report, scriptlets: scriptlets.text)
    }

    private nonisolated static func unsupportedReason(_ line: String) -> String {
        if [":has-text(", ":-abp-", ":style(", ":remove(", ":matches-css", ":upward(", ":xpath(", ":nth-ancestor(", ":watch-attr("].contains(where: line.contains) {
            return "Procedural selector"
        }
        if line.contains("#@#") || line.contains("#?#") || line.contains("#$#") { return "Cosmetic variant or exception" }
        if !line.allSatisfy({ $0.isASCII }) { return "Non-ASCII rule" }
        let body = line.hasPrefix("@@") ? String(line.dropFirst(2)) : line
        if body.hasPrefix("/"), networkParts(body).pattern.hasSuffix("/") { return "Regular expression" }
        if line.contains("domain=") || line.contains("##") { return "Invalid or mixed domain restriction / selector" }
        if line.contains("$") { return "Unsupported or invalid option" }
        return "Unsupported pattern"
    }

    /// One filter line to one rule, or nil if WebKit cannot express it.
    fileprivate nonisolated static func rule(for line: String) -> BlockRule? {
        // Cosmetic first: `##` lines start with `#`, which is also a comment marker.
        if let hash = line.range(of: "##") { return cosmetic(line, at: hash) }
        // Everything else with a `#` is either a hosts-file comment or one of the cosmetic
        // variants this cannot express (`#@#` exceptions, `#?#`/`#$#` procedural rules).
        // A network pattern never legitimately contains one — fragments are not sent.
        if line.contains("#") { return nil }

        var body = line
        var exception = false
        if body.hasPrefix("@@") {
            exception = true
            body = String(body.dropFirst(2))
        }

        var trigger = BlockRule.Trigger(urlFilter: "")
        let parts = networkParts(body)
        body = parts.pattern
        if let options = parts.options {
            guard applyOptions(options, to: &trigger) else { return nil }
        }
        guard let filter = urlFilter(body, matchCase: trigger.urlFilterIsCaseSensitive == true) else { return nil }
        trigger.urlFilter = filter
        return BlockRule(trigger: trigger,
                         action: .init(type: exception ? "ignore-previous-rules" : "block"))
    }

    /// A terminal regex `$` is an anchor, not the start of filter options.
    nonisolated static func networkParts(_ body: String) -> (pattern: String, options: String?) {
        if body.hasPrefix("/"), let slash = body.lastIndex(of: "/"), slash != body.startIndex {
            let suffix = body[body.index(after: slash)...]
            if suffix.isEmpty { return (body, nil) }
            if suffix.hasPrefix("$") { return (String(body[...slash]), String(suffix.dropFirst())) }
        }
        if let dollar = body.firstIndex(of: "$") {
            return (String(body[..<dollar]), String(body[body.index(after: dollar)...]))
        }
        return (body, nil)
    }

    nonisolated static func networkOptions(_ options: String) -> [String] {
        options.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    private nonisolated static func networkIdentity(_ line: String) -> String {
        let parts = networkParts(line.hasPrefix("@@") ? String(line.dropFirst(2)) : line)
        let options = parts.options.map { $0.split(separator: ",", omittingEmptySubsequences: false)
            .map { value -> String in
                let option = value.trimmingCharacters(in: .whitespaces).lowercased()
                switch option {
                case "3p", "third-party": return "third-party"
                case "1p", "first-party", "~third-party": return "first-party"
                default:
                    if option.hasPrefix("domain=") {
                        return "domain=" + Set(option.dropFirst(7).split(separator: "|").map(String.init)).sorted().joined(separator: "|")
                    }
                    return option
                }
            }.sorted().joined(separator: ",") }
        let matchCase = options?.split(separator: ",").contains("match-case") == true
        let pattern = matchCase ? parts.pattern : parts.pattern.lowercased()
        return (line.hasPrefix("@@") ? "@@" : "") + pattern + (options.map { "$" + $0 } ?? "")
    }

    private nonisolated static func badfilterTarget(_ line: String) -> String? {
        guard !line.contains("#"), !line.hasPrefix("!"), !line.hasPrefix("[") else { return nil }
        let parts = networkParts(line.hasPrefix("@@") ? String(line.dropFirst(2)) : line)
        guard let options = parts.options else { return nil }
        let values = options.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard values.filter({ $0.lowercased() == "badfilter" }).count == 1 else { return nil }
        let kept = values.filter { $0.lowercased() != "badfilter" }
        // Repeated domain/party options are order-sensitive in the legacy parser.
        // Sorting them would conflate different targets and remove the wrong rule.
        let keys = kept.map { value -> String in
            let option = value.lowercased()
            if option.hasPrefix("domain=") { return "domain" }
            if ["third-party", "3p", "~third-party", "first-party", "1p"].contains(option) { return "party" }
            return option
        }
        guard Set(keys).count == keys.count else { return nil }
        let target = (line.hasPrefix("@@") ? "@@" : "") + parts.pattern + (kept.isEmpty ? "" : "$" + kept.joined(separator: ","))
        // uBlock decomposes these particular domain-scoped patterns. Until that
        // decomposition is supported, report the modifier rather than accept a
        // partial-domain disable that would have no effect here.
        if ["*", "|http://", "|https://"].contains(parts.pattern),
           kept.contains(where: { $0.lowercased().hasPrefix("domain=") }) { return nil }
        guard rule(for: target) != nil else { return nil }
        return target
    }

    /// Deliberately smaller than WebKit's grammar: no groups/alternation, special
    /// escapes, counted/lazy quantifiers or assertions. Passing through an unknown
    /// regex construct could change its meaning even if WebKit accepted it.
    private nonisolated static func safeRegex(_ pattern: String, matchCase: Bool) -> String? {
        let chars = Array(pattern)
        guard !chars.isEmpty, chars.count <= 4096,
              chars.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
        var i = 0
        var atom = false
        func category(_ c: Character) -> Int {
            if c >= "0" && c <= "9" { return 1 }
            if c >= "a" && c <= "z" { return 2 }
            if c >= "A" && c <= "Z" { return 3 }
            return 0
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                i += 1
                guard i < chars.count, "\\.^$+?*[]{}()|/-".contains(chars[i]) else { return nil }
                atom = true
            case "[":
                i += 1
                if i < chars.count, chars[i] == "^" { i += 1 }
                let start = i
                while i < chars.count, chars[i] != "]" {
                    guard category(chars[i]) != 0 || chars[i] == "_" || chars[i] == "-" else { return nil }
                    if chars[i] == "-", i > start, i + 1 < chars.count, chars[i + 1] != "]" {
                        guard category(chars[i - 1]) != 0,
                              category(chars[i - 1]) == category(chars[i + 1]),
                              chars[i - 1] <= chars[i + 1] else { return nil }
                    }
                    i += 1
                }
                guard i < chars.count, i > start else { return nil }
                atom = true
            case "*", "+", "?":
                guard atom else { return nil }
                atom = false // Reject repeated and lazy quantifiers.
            case "^":
                guard i == 0 else { return nil }
                atom = false
            case "$":
                guard i == chars.count - 1 else { return nil }
                atom = false
            case "(", ")", "|", "{", "}", "]": return nil
            default: atom = true
            }
            i += 1
        }
        return matchCase ? pattern : pattern.lowercased()
    }

    /// `example.com,~shop.example.com##.banner` → css-display-none.
    private nonisolated static func cosmetic(_ line: String,
                                             at hash: Range<String.Index>) -> BlockRule? {
        let selector = line[hash.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !selector.isEmpty, selector.allSatisfy({ $0.isASCII }) else { return nil }
        // Scriptlets and uBlock/AdGuard procedural selectors are not CSS; WebKit's
        // stylesheet cannot host them and a truncated version would hide the wrong nodes.
        for unsupported in ["+js(", ":has-text(", ":-abp-", ":style(", ":remove(",
                            ":matches-css", ":upward(", ":xpath(", ":nth-ancestor(", ":watch-attr("] {
            if selector.contains(unsupported) { return nil }
        }
        guard let domains = domainLists(line[..<hash.lowerBound].split(separator: ",", omittingEmptySubsequences: false)) else { return nil }
        // `.*` because a cosmetic rule applies to every URL its domains allow.
        return BlockRule(trigger: .init(urlFilter: ".*",
                                        ifDomain: domains.yes,
                                        unlessDomain: domains.no),
                         action: .init(type: "css-display-none", selector: selector))
    }

    /// EasyList resource options → WebKit resource types. `subdocument` folds into
    /// `document` because WebKit has no separate frame type; `xmlhttprequest`, `websocket`
    /// and `ping` all fold into `raw`, which is what WebKit calls "not one of the above".
    private nonisolated static let resourceTypes: [String: String] = [
        "document": "document", "subdocument": "document",
        "script": "script", "image": "image", "stylesheet": "style-sheet",
        "font": "font", "media": "media", "popup": "popup",
        "xmlhttprequest": "raw", "websocket": "raw", "ping": "raw", "other": "raw",
    ]

    /// Returns false when an option cannot be represented — the caller then drops the rule.
    private nonisolated static func applyOptions(_ options: String,
                                                 to trigger: inout BlockRule.Trigger) -> Bool {
        var types: [String] = []
        var excluded = Set<String>()
        for option in networkOptions(options) {
            switch option {
            case "match-case":
                trigger.urlFilterIsCaseSensitive = true
            case "third-party", "3p":
                trigger.loadType = ["third-party"]
            case "~third-party", "first-party", "1p":
                trigger.loadType = ["first-party"]
            default:
                if let type = resourceTypes[option] {
                    if !types.contains(type) { types.append(type) }
                } else if option.hasPrefix("~"),
                          ["script", "image", "stylesheet", "font", "media", "popup"].contains(String(option.dropFirst())),
                          let type = resourceTypes[String(option.dropFirst())] {
                    excluded.insert(type)
                } else if option.hasPrefix("domain=") {
                    guard let list = domainLists(option.dropFirst(7).split(separator: "|", omittingEmptySubsequences: false)) else { return false }
                    guard list.yes != nil || list.no != nil else { return false }
                    trigger.ifDomain = list.yes
                    trigger.unlessDomain = list.no
                } else {
                    return false
                }
            }
        }
        if !excluded.isEmpty {
            // Narrow an explicit set only. WebKit's raw/document buckets combine
            // several EasyList types; subtracting one of those would lose meaning.
            guard !types.isEmpty else { return false }
            types.removeAll { excluded.contains($0) }
            guard !types.isEmpty else { return false }
        }
        if !types.isEmpty { trigger.resourceType = types }
        return true
    }

    /// Mixed positive/negative restrictions cannot be represented with WebKit's domain
    /// triggers. Reject the whole rule rather than silently discard an exclusion.
    private nonisolated static func domainLists(_ parts: [Substring]) -> (yes: [String]?, no: [String]?)? {
        if parts.isEmpty || parts == [""] { return (nil, nil) }
        var yes: [String] = [], no: [String] = []
        for part in parts {
            let negated = part.hasPrefix("~")
            let domain = String(negated ? part.dropFirst() : part).lowercased()
            guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix("."),
                  domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                    !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { return nil }
            if negated { no.append("*" + domain) } else { yes.append("*" + domain) }
        }
        guard yes.isEmpty || no.isEmpty else { return nil }
        return (yes.isEmpty ? nil : yes, no.isEmpty ? nil : no)
    }

    /// Translate an EasyList pattern into WebKit's url-filter regex, or nil if it uses
    /// something the regex subset has no answer for.
    private nonisolated static func urlFilter(_ pattern: String, matchCase: Bool = false) -> String? {
        // WebKit requires lowercase filter literals in its default insensitive mode;
        // match-case opts into sensitive matching and keeps the original pattern.
        var p = matchCase ? pattern : pattern.lowercased()
        guard !p.isEmpty, p.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
        if p.hasPrefix("/") && p.hasSuffix("/") && p.count > 2 {
            return safeRegex(String(pattern.dropFirst().dropLast()), matchCase: matchCase)
        }

        var out = ""
        if p.hasPrefix("||") {
            p = String(p.dropFirst(2))
            guard let first = p.first, first != "*", first != "|" else { return nil }
            // Host anchors apply across URL schemes (including ws/wss). Keep optional
            // userinfo separate from subdomains, and neither may cross the authority.
            out = "^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/?#:@]+\\.)?"
        } else if p.hasPrefix("|") {
            p = String(p.dropFirst())
            out = "^"
        }
        var tail = ""
        if p.hasSuffix("|") { p = String(p.dropLast()); tail = "$" }
        // ponytail: `^` stays the cheap separator class. A stricter authority-end tail
        // (`(:[0-9]+)?[/?#]`) made WebKit compile ~80x slower; its only gain was not
        // over-blocking `host@other` userinfo URLs, which is not a bypass.
        // A `|` left in the middle is alternation-ish syntax this does not handle.
        guard !p.isEmpty, !p.contains("|") else { return nil }

        for c in p {
            switch c {
            case "*": out += ".*"
            // The separator `^`: anything that cannot appear in a hostname or path atom.
            // A trailing one still matches because WebKit canonicalises URLs to have a
            // path, so there is always at least a `/` to consume.
            case "^": out += matchCase ? "[^a-zA-Z0-9_.%-]" : "[^a-z0-9_.%-]"
            case ".", "?", "+", "$", "(", ")", "[", "]", "{", "}", "\\":
                out += "\\" + String(c)
            default: out.append(c)
            }
        }
        return out + tail
    }

    // MARK: - Built-in list

    /// A starter list, so blocking works on first launch with no subscription and no
    /// network fetch. High-value ad exchanges, tag managers and session recorders only —
    /// nothing that breaks logins or payments, and no generic cosmetic rules (those are
    /// what break layouts, and they are the reason people turn blockers off).
    /// ponytail: a static constant, not a downloaded-and-updated subscription. There is no
    /// network dependency; URL subscriptions are separate opt-in sources.
    private nonisolated static let builtin = """
    ! Vane built-in starter list
    ||doubleclick.net^
    ||googlesyndication.com^
    ||googleadservices.com^
    ||googletagservices.com^
    ||googletagmanager.com^
    ||google-analytics.com^
    ||analytics.google.com^
    ||adservice.google.com^
    ||2mdn.net^
    ||adnxs.com^
    ||adsrvr.org^
    ||amazon-adsystem.com^
    ||criteo.com^
    ||criteo.net^
    ||taboola.com^
    ||outbrain.com^
    ||scorecardresearch.com^
    ||quantserve.com^
    ||quantcount.com^
    ||moatads.com^
    ||rubiconproject.com^
    ||pubmatic.com^
    ||openx.net^
    ||casalemedia.com^
    ||indexww.com^
    ||sharethrough.com^
    ||smartadserver.com^
    ||adform.net^
    ||teads.tv^
    ||zedo.com^
    ||bidswitch.net^
    ||mathtag.com^
    ||yieldmo.com^
    ||serving-sys.com^
    ||flashtalking.com^
    ||adsafeprotected.com^
    ||doubleverify.com^
    ||ads-twitter.com^
    ||advertising.com^
    ||adcolony.com^
    ||applovin.com^
    ||inmobi.com^
    ||media.net^$third-party
    ||hotjar.com^
    ||hotjar.io^
    ||mouseflow.com^
    ||fullstory.com^
    ||crazyegg.com^
    ||mixpanel.com^
    ||segment.io^
    ||segment.com^$third-party
    ||chartbeat.com^
    ||chartbeat.net^
    ||optimizely.com^
    ||clarity.ms^
    ||branch.io^$third-party
    ||appsflyer.com^
    ||adjust.com^
    ||kissmetrics.com^
    ||connect.facebook.net^$script,third-party
    ||facebook.com/tr^$image,third-party
    ||bat.bing.com^
    ||static.ads-twitter.com^
    """

    // MARK: - Self-check

    /// `vane selfcheck`. The converter is the branchy part and the only part worth
    /// asserting: pure string in, JSON out, no WebKit, no disk, no network.
    nonisolated static func check() -> [(String, Bool)] {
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
enum BlockerCache {
    static func stale(_ available: [String], keeping protected: Set<String>) -> [String] {
        available.filter { $0.hasPrefix("vane-") && !protected.contains($0) }
    }

    static func check() -> [(String, Bool)] {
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
final class BlockerAsyncGate: @unchecked Sendable {
    private let stateLock = NSLock()
    private var held: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(held: Bool = false) { self.held = held }

    func acquire() async {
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

    func release() {
        stateLock.lock()
        let next = waiters.isEmpty ? nil : waiters.removeFirst()
        if next == nil { held = false }
        stateLock.unlock()
        next?.resume()
    }

    /// A controlled reproduction of the cleanup race: removal owns the gate and pauses;
    /// promotion starts while it is paused, then must run after removal and restore the id.
    static func check() -> [(String, Bool)] {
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
struct BlockerRefreshState<Value> {
    private(set) var current: Value?
    private var generation: UInt64 = 0
    mutating func begin() -> UInt64 { generation &+= 1; return generation }
    func isCurrent(_ candidate: UInt64) -> Bool { candidate == generation }
    @discardableResult
    mutating func finish(_ result: Result<Value, Error>, generation candidate: UInt64) -> Bool {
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

/// Files imported into Vane are owned snapshots, so moving the original cannot silently
/// change protection. Source loading fails as a whole if any requested list is unreadable.
enum BlockerFiles {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let sourceByteLimit = 8 * 1024 * 1024

    static func readText(_ file: URL) throws -> String {
        // Read at most limit+1, even if the file grows after opening or its metadata lies.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= sourceByteLimit {
            let chunk = try handle.read(upToCount: min(64 * 1024, sourceByteLimit + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= sourceByteLimit else { throw Failure("Filter list exceeds the 8 MB limit.") }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure("Filter list is not UTF-8 text.") }
        return text
    }

    static func importList(_ text: String, into directory: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".txt"
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        return name
    }

    static func sources(builtin: String, files: [URL]) throws -> String {
        try sourceTexts(builtin: builtin, files: files).joined(separator: "\n")
    }

    static func sourceTexts(builtin: String, files: [URL]) throws -> [String] {
        var result = [builtin]
        var bytes = builtin.utf8.count
        for file in files {
            do {
                let text = try readText(file)
                bytes += text.utf8.count
                guard bytes <= 64 * 1024 * 1024 else { throw Failure("Combined filter lists exceed the 64 MB limit. Previous rules remain active.") }
                result.append(text)
            }
            catch let failure as Failure { throw Failure("Couldn’t use filter list “\(file.lastPathComponent)”. " + failure.localizedDescription) }
            catch { throw Failure("Couldn’t read filter list “\(file.lastPathComponent)”. Restore that file or reconnect its drive, then retry.") }
        }
        return result
    }

    static func check() -> [(String, Bool)] {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Vane-filter-check-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let original = root.appendingPathComponent("original.txt")
            let text = "||fixture.example^"
            try text.write(to: original, atomically: true, encoding: .utf8)
            let folder = root.appendingPathComponent("owned")
            let name = try importList(try String(contentsOf: original, encoding: .utf8), into: folder)
            try fm.removeItem(at: original)
            let owned = folder.appendingPathComponent(name)
            let loaded = try sources(builtin: "builtin", files: [owned])
            var out = [("imported filter list survives removal of original", loaded == "builtin\n" + text)]
            do {
                _ = try sources(builtin: "builtin", files: [owned, original])
                out.append(("missing filter input fails whole candidate instead of dropping protection", false))
            } catch {
                out.append(("missing filter input fails whole candidate instead of dropping protection", true))
            }
            let file = root.appendingPathComponent("not-a-directory")
            try Data().write(to: file)
            do {
                _ = try importList(text, into: file)
                out.append(("failed filter import reports persistence failure", false))
            } catch {
                out.append(("failed filter import reports persistence failure", true))
            }
            return out
        } catch { return [("filter filesystem fixtures: \(error.localizedDescription)", false)] }
    }
}
