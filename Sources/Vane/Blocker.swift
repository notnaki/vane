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

    private static func exceptionKey(_ profileID: UUID, hosts: [String]) -> String {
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
    /// filter set is a store lookup rather than a compile. Call it at startup.
    private static var pendingReloads: [() -> Void] = []

    package static func refresh(completion: (() -> Void)? = nil) {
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
                    try await writeSnapshot(snapshot, identifier: fresh.base.map { $0.identifier! }.joined(separator: "\n"), generation: generation)
                    guard refreshState.finish(.success(fresh.base), generation: generation) else { return }
                    profileLists = fresh.profiles
                    setScriptletTable(fresh.scriptlets)
                    UserDefaults.vane.set(fresh.base.map { $0.identifier! }, forKey: "blockerLastGoodList")
                    let saved = fresh.profiles.filter { !$0.key.hasPrefix(Profile.incognito.id.uuidString + ":") }
                    UserDefaults.vane.set(saved.mapValues { $0.map { $0.identifier! } }, forKey: "blockerLastGoodProfiles")
                    BlockerStatus.shared.report = fresh.report
                    BlockerStatus.shared.message = fresh.sourceFailure.map { "Previous working rules active. " + $0 }
                        ?? "Working rules active · " + fresh.report.summary
                    lastFailure = nil
                    // Publish first: recovery must always name a list that still exists.
                    // Only then can prior Vane-owned compile results be swept.
                    await sweepCompiledLists(keeping: fresh.base.map { $0.identifier! }, generation: generation)
                } catch {
                    // On relaunch, recover the last successful WebKit list even if an
                    // imported source has since gone missing or become unreadable.
                    if compiled == nil,
                       let store = WKContentRuleListStore.default(),
                       let previous = await restoreLists(savedIdentifiers(UserDefaults.vane.object(forKey: "blockerLastGoodList")), store: store) {
                        var recovered: [String: [WKContentRuleList]] = [:]
                        for (key, identifiers) in savedProfileIdentifiers {
                            if let lists = await restoreLists(identifiers, store: store) { recovered[key] = lists }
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
    package static func chooseAndAddList() {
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
            var validationIDs: [String] = []
            var importReport: BlockerReport?
            do {
                guard let ruleStore = WKContentRuleListStore.default() else {
                    throw BlockerFiles.Failure("WebKit’s content-blocking store is unavailable.")
                }
                let currentSources = try await Task.detached(priority: .utility) { try sources() }.value
                let prepared = try await prepareImportedFile(file, sources: currentSources)
                let (text, report, candidate) = prepared
                importReport = report
                validationIDs = try await compileRuleLists(candidate, store: ruleStore).map { $0.identifier! }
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
                for identifier in validationIDs { await removeValidationCompileIfUnreferenced(identifier) }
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
                SettingsHooks.showBlockerReport(report, file.lastPathComponent)
            }
        }
    }

    /// Kept separate from presentation so the file read/converter worker is exercised
    /// without opening a panel, granting a real file, or invoking WebKit.
    static func prepareImportedFile(_ file: URL, sources: [String]) async throws -> (String, BlockerReport, String) {
        try await Task.detached(priority: .utility) {
            let accessed = file.startAccessingSecurityScopedResource()
            defer { if accessed { file.stopAccessingSecurityScopedResource() } }
            let text = try BlockerFiles.readText(file)
            let result = try convertBoundedSources([text])
            guard result.rules > 0 else { throw BlockerFiles.Failure("That file contains no usable EasyList rules. " + result.report.summary) }
            let candidate = try convertBoundedSources(sources + [text]).json
            return (text, result.report, candidate)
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

    private static var refreshState = BlockerRefreshState<[WKContentRuleList]>()
    private static let compileGate = BlockerAsyncGate()
    private static var compiled: [WKContentRuleList]? { refreshState.current }
    private static var lastFailure: String?
    private static var profileLists: [String: [WKContentRuleList]] = [:]
    private static var privateCache: BlockerPrivateCache?
    static func closePrivateRules() { privateCache?.close(); privateCache = nil }
    /// Private per-site and on/off choices end with the session, and so does the compiled
    /// list that names those sites on disk.
    static func endPrivateSession() {
        guard !privateSiteExceptions.isEmpty || !incognitoEnabled || privateCache != nil else { return }
        privateSiteExceptions = []
        incognitoEnabled = true
        // A new private window may have made choices of its own by the time this lands.
        refresh { if privateSiteExceptions.isEmpty { closePrivateRules() } }
    }
    static func hasCurrentExceptionVariant(for profile: UUID) -> Bool {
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
        var base: [WKContentRuleList]
        var profiles: [String: [WKContentRuleList]]
        var report: BlockerReport
        var json: String
        var scriptlets: String
        var sourceFailure: String?
    }
    private static let snapshotGate = BlockerAsyncGate()
    /// Skips the rewrite when the file already holds these rules, scriptlets and report.
    private static func writeSnapshot(_ snapshot: Snapshot, identifier: String, generation: UInt64) async throws {
        await snapshotGate.acquire()
        defer { snapshotGate.release() }
        guard refreshState.isCurrent(generation) else { return }
        let written = UserDefaults.vane.string(forKey: "blockerLastGoodSnapshot")
        let key = try await Task.detached(priority: .utility) { () throws -> String? in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let key = identifier + "-" + hash(snapshot.scriptlets ?? "") + "-"
                + hash(String(decoding: try encoder.encode(snapshot.report), as: UTF8.self))
            if key == written, FileManager.default.fileExists(atPath: snapshotURL.path) { return nil }
            try FileManager.default.createDirectory(at: snapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
            return key
        }.value
        if let key { UserDefaults.vane.set(key, forKey: "blockerLastGoodSnapshot") }
    }
    private struct Snapshot: Codable, Sendable {
        var json: String
        var report: BlockerReport
        var scriptlets: String? // Absent in snapshots written before scriptlet support.
    }
    private nonisolated static var snapshotURL: URL { Store.directory.appendingPathComponent("FilterLists/last-good-rules.json") }
    /// Accept the single identifier saved by older builds as a one-chunk policy.
    nonisolated static func savedIdentifiers(_ value: Any?) -> [String] {
        if let identifier = value as? String { return [identifier] }
        return value as? [String] ?? []
    }
    private static var savedProfileIdentifiers: [String: [String]] {
        (UserDefaults.vane.dictionary(forKey: "blockerLastGoodProfiles") ?? [:]).mapValues(savedIdentifiers)
    }
    static func restoreLists(_ identifiers: [String], store: WKContentRuleListStore) async -> [WKContentRuleList]? {
        guard !identifiers.isEmpty else { return nil }
        var lists: [WKContentRuleList] = []
        for identifier in identifiers {
            guard let list = try? await store.contentRuleList(forIdentifier: identifier) else { return nil }
            lists.append(list)
        }
        return lists
    }
    private static var protectedIdentifiers: Set<String> {
        Set((compiled ?? []).map { $0.identifier! }
            + savedIdentifiers(UserDefaults.vane.object(forKey: "blockerLastGoodList"))
            + profileLists.values.flatMap { $0.map { $0.identifier! } }
            + savedProfileIdentifiers.values.flatMap { $0 })
    }
    package nonisolated static var importedDirectory: URL { Store.directory.appendingPathComponent("FilterLists", isDirectory: true) }

    /// Sweep only after the caller has persisted `identifier` as last-good. Re-read both
    /// protected identifiers after WebKit answers so a newer refresh that ran while this
    /// task was suspended cannot lose its current or recovery entry.
    private static func sweepCompiledLists(keeping identifiers: [String], generation: UInt64) async {
        await compileGate.acquire()
        defer { compileGate.release() }
        guard refreshState.isCurrent(generation) else { return }
        guard let store = WKContentRuleListStore.default(),
              let available = await store.availableIdentifiers() else { return }
        let protected = protectedIdentifiers.union(identifiers)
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
        let compiledBase = try await compileRuleLists(base.json, store: store)
        var variants: [String: [WKContentRuleList]] = [:]
        for (profile, hosts) in exceptions {
            let json = try await Task.detached(priority: .utility) { try excluding(hosts, from: base.json) }.value
            let variantStore: WKContentRuleListStore
            if profile == Profile.incognito.id {
                if privateCache == nil { privateCache = try await BlockerPrivateCache.create() }
                guard let privateCache else { throw BlockerFiles.Failure("The private filter store is unavailable.") }
                variantStore = privateCache.store
            } else { variantStore = store }
            variants[exceptionKey(profile, hosts: hosts)] = try await compileRuleLists(json, store: variantStore)
        }
        return Compilation(base: compiledBase, profiles: variants, report: base.report, json: base.json, scriptlets: base.scriptlets)
    }

    /// Build every chunk before the caller can publish or persist the candidate.
    static func compileRuleLists(_ json: String, store: WKContentRuleListStore,
                                 ruleLimit: Int = 150_000) async throws -> [WKContentRuleList] {
        let chunks = try await Task.detached(priority: .utility) { try ruleChunks(json, ruleLimit: ruleLimit) }.value
        var lists: [WKContentRuleList] = [], created: [String] = []
        do {
            for chunk in chunks {
                let id = "vane-" + (await Task.detached(priority: .utility) { hash(chunk) }.value)
                if let hit = try? await store.contentRuleList(forIdentifier: id) { lists.append(hit); continue }
                guard let fresh = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: chunk) else {
                    throw BlockerFiles.Failure("WebKit did not return compiled rules.")
                }
                created.append(id); lists.append(fresh)
            }
            return lists
        } catch {
            for id in created where !protectedIdentifiers.contains(id) { try? await store.removeContentRuleList(forIdentifier: id) }
            throw BlockerFiles.Failure("WebKit couldn’t compile the filter lists. Previous working rules remain active. " + error.localizedDescription)
        }
    }

    private nonisolated static func excluding(_ hosts: [String], from json: String) throws -> String {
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
enum BlockerCache {
    static func stale(_ available: [String], keeping protected: Set<String>) -> [String] {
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
