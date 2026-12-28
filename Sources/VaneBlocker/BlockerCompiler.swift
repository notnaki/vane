import AppKit
import WebKit
import Combine
import VaneCore
import vane

/// The cold half of `Blocker`: rule compilation, the last-good snapshot, list import and
/// the private exception cache. `vane` keeps the on/off and site-exception state and the
/// synchronous `apply` that tab creation calls; it reaches this through `BlockerHooks`.
@MainActor extension Blocker {
    /// Recompile from the current sources and reattach to every live web view. Cheap after
    /// the first run — the identifier is a hash of the generated JSON, so an unchanged
    /// filter set is a store lookup rather than a compile. Call it at startup.
    private static var pendingReloads: [() -> Void] = []

    static func refreshRules(completion: (() -> Void)? = nil) {
        if let completion { pendingReloads.append(completion) }
        let generation = refreshState.begin()
        BlockerStatus.shared.updating = true
        Task {
            let wanted = enabled(for: Profile.incognito.id)
                || ProfileManager.shared.profiles.contains { enabled(for: $0.id) }
            if wanted {
                if compiled == nil { await restoreLastGood(generation: generation) }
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
                    guard refreshState.finish(.failure(error), generation: generation) else { return }
                    let detail = error.localizedDescription
                    BlockerStatus.shared.message = (compiled == nil ? "Content blocking unavailable. " : "Previous working rules active. ") + detail
                    if lastFailure != detail {
                        lastFailure = detail
                        NSLog("[vane] content blocker update failed: %@", detail)
                        Toasts.show(compiled == nil ? "Content blocking couldn’t start" : "Filter update failed",
                                    kind: .error,
                                    detail: compiled == nil ? detail : "Previous blocking rules still apply.")
                    }
                }
            }
            guard refreshState.isCurrent(generation) else { return }
            BlockerStatus.shared.updating = false
            SiteChanges.shared.bump()
            // Include hover previews and Easel live views, which are not browser tabs.
            // Weak keys do not keep those temporary renderers alive.
            reattachAll()
            let reloads = pendingReloads
            pendingReloads.removeAll()
            reloads.forEach { $0() }
        }
    }


    /// The rules the last launch ended with, from WebKit's store. Reading and converting every list
    /// again takes seconds, and the first pages would load without any until then. They also stay
    /// when an imported source has since gone missing or become unreadable.
    private static func restoreLastGood(generation: UInt64) async {
        guard let store = WKContentRuleListStore.default(),
              let previous = await restoreLists(savedIdentifiers(UserDefaults.vane.object(forKey: "blockerLastGoodList")), store: store) else { return }
        var recovered: [String: [WKContentRuleList]] = [:]
        for (key, identifiers) in savedProfileIdentifiers {
            if let lists = await restoreLists(identifiers, store: store) { recovered[key] = lists }
        }
        guard refreshState.finish(.success(previous), generation: generation) else { return }
        profileLists = recovered
        reattachAll()
        // After the lists: the file holds every rule as well, so it takes longer to read than they do.
        let snapshot = try? await Task.detached(priority: .utility, operation: {
            try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: snapshotURL))
        }).value
        guard refreshState.isCurrent(generation), let scriptlets = snapshot?.scriptlets, !scriptlets.isEmpty else { return }
        setScriptletTable(scriptlets)
        reattachAll()
    }

    /// Settings' Remove on an imported list. The saved name goes before the file, so a
    /// compile that starts in between never looks for a missing one.
    package static func removeImportedList(_ name: String) {
        guard name == URL(fileURLWithPath: name).lastPathComponent, name.hasSuffix(".txt") else { return }
        let defaults = UserDefaults.vane
        let lists = defaults.stringArray(forKey: "blockerImportedLists") ?? []
        guard lists.contains(name) else { return }
        defaults.set(lists.filter { $0 != name }, forKey: "blockerImportedLists")
        var titles = defaults.dictionary(forKey: "blockerImportedNames") as? [String: String] ?? [:]
        titles[name] = nil
        defaults.set(titles, forKey: "blockerImportedNames")
        try? FileManager.default.removeItem(at: importedDirectory.appendingPathComponent(name))
        refresh()
    }

    /// Add a filter list from disk. Anything in EasyList syntax works — uBlock/AdGuard
    /// subscription files, a hand-written list, whatever the user already has.
    static func addListFromDisk() {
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

    private static let compileGate = BlockerAsyncGate()
    private static var lastFailure: String?
    private static var privateCache: BlockerPrivateCache?
    static func closePrivateCache() { privateCache?.close(); privateCache = nil }
    static var hasPrivateCache: Bool { privateCache != nil }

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

}
