import AppKit
import Darwin
import SwiftUI
import WebKit
import vane

// Installing, updating, turning on and off, and removing extensions: what runs on the
// user's action (or the hourly store check, or the restore at launch), never per frame.
// `vane`'s `ExtensionHost` keeps the state the Extensions page and toolbar read, and the
// controller it loads accepted contexts into; it reaches this through `ExtensionHooks`.
extension ExtensionHost {
    static let integratedCapabilities = ExtensionAccess.vaneProvided.union(["contextMenus", "menus"])

    /// Turning one on from outside the Extensions window, which says so when it fails.
    func enableReporting(path: String) async {
        do { try await setEnabled(true, for: path) }
        catch is CancellationError { }
        catch { warn("Could not turn that extension on.", error.localizedDescription) }
    }

    /// Removal from outside the Extensions window, which says so when it fails.
    func removeReporting(path: String) {
        do { try remove(folder: path) }
        catch { warn("Could not remove that extension.", error.localizedDescription) }
    }
    @discardableResult
    package func setNativeMessagingErrorCompatibility(_ enabled: Bool, for path: String,
        review: @MainActor (ExtensionConsent.NativeMessagingErrorReview) -> Bool = ExtensionConsent.askNativeMessagingErrors) async throws -> Bool {
        guard !invalidated, profileID != Profile.incognito.id else { throw CancellationError() }
        if let metadataFailure { throw Failure(metadataFailure) }
        guard let record = records[path], folders[path] != nil else {
            throw Failure("This accepted extension is unavailable. Install or repair it before reviewing compatibility.")
        }
        guard ExtensionNativeMessagingErrors.isApproved(version: ExtensionNativeMessagingErrors.currentVersion,
            required: record.required, optional: record.optional) else {
            throw Failure("This extension does not declare native messaging.")
        }
        guard operations[path] == nil, restoring[path] == nil else { return false }
        try Task.checkCancellation()
        let approved = ExtensionNativeMessagingErrors.isApproved(version: record.nativeMessagingErrorCompatibilityVersion,
            required: record.required, optional: record.optional, safari: record.safari != nil)
        if enabled == approved { return true }
        let generation = installationGenerations()[path]
        let wasActive = loaded.contains { $0.path == path }
        let shouldActivate = !disabled.contains(path)
        let token = UUID()
        operations[path] = token
        rebuild()
        defer { if operations[path] == token { operations[path] = nil }; rebuild() }
        func checkLifetime() throws {
            try Task.checkCancellation()
            guard !invalidated, operations[path] == token, installationGenerations()[path] == generation else {
                throw CancellationError()
            }
        }
        if enabled {
            let accepted = review(.init(name: record.name))
            try checkLifetime()
            guard accepted else { return false }
        }
        try checkLifetime()
        var revised = record
        revised.nativeMessagingErrorCompatibilityVersion = enabled ? ExtensionNativeMessagingErrors.currentVersion : ExtensionNativeMessagingErrors.disabledVersion
        var replacement: WKWebExtensionContext?
        var replaced = false
        do {
            if shouldActivate {
                try deactivate(path)
                replaced = true
                replacement = try await context(for: revised, path: path, checkLifetime: checkLifetime)
            }
            try checkLifetime()
            var next = records
            next[path] = revised
            // Metadata is the commit point. Until it succeeds the old record is
            // authoritative, and an active candidate is never exposed in loaded.
            try codeStore.save(next)
            records = next
            if let replacement { publish(replacement, at: path) }
            failures[path] = nil
            startPolling()
            SiteChanges.shared.bump()
            return true
        } catch {
            if let replacement {
                if replacement.isLoaded { try? unloadContext(replacement) }
                closePages(for: replacement)
            }
            if !invalidated, operations[path] == token {
                if replaced && wasActive {
                    do {
                        // An unstructured recovery is not cancelled merely
                        // because the mode-changing caller was cancelled.
                        let restored = try await Task { @MainActor in
                            try await self.context(for: record, path: path, recoveringSafariUpdate: true) {
                                guard !self.invalidated, self.operations[path] == token,
                                      self.installationGenerations()[path] == generation else { throw CancellationError() }
                            }
                        }.value
                        guard !invalidated, operations[path] == token else {
                            try? unloadContext(restored); closePages(for: restored); throw CancellationError()
                        }
                        publish(restored, at: path)
                    } catch {
                        if !invalidated, operations[path] == token {
                            failures[path] = "The compatibility change failed and the accepted extension could not restart. Choose Retry. Your settings are retained. " + error.localizedDescription
                        }
                    }
                }
                if !invalidated, operations[path] == token, failures[path] == nil { failures[path] = error.localizedDescription }
            }
            throw error
        }
    }

    /// Nothing is persisted or granted until the user has reviewed WebKit's parsed access.
    package func install(folder: URL) async throws {
        let path = folder.resolvingSymlinksInPath().path
        _ = try await load(folder, installing: true, replacing: folders[path] != nil)
    }

    /// Store downloads reserve the same operation key as activation. Removing or
    /// disabling during any await invalidates that reservation and cannot resurrect it.
    /// `latest` can say which version the store has before anything is downloaded.
    @discardableResult
    package func installStore(_ source: ChromeWebStore, automatic: Bool = false,
        latest: @Sendable (ChromeWebStore) async -> String? = { _ in nil },
        fetch: @Sendable (ChromeWebStore, URL) async throws -> URL = { try await $0.prepare(in: $1) },
        review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws -> Bool {
        guard source.isValid, !invalidated, profileID != Profile.incognito.id else { throw CancellationError() }
        let path = source.key
        guard operations[path] == nil, restoring[path] == nil else { return false }
        let token = UUID()
        operations[path] = token
        rebuild()
        defer { if operations[path] == token { operations[path] = nil }; rebuild() }
        var checkedSource = source
        if let old = records[path], let version = await latest(source), !ChromeWebStore.isNewer(version, than: old.version) {
            guard !invalidated, operations[path] == token else { throw CancellationError() }
            checkedSource.checkedAt = Date()
            try markCurrent(path, checkedSource)
            return false
        }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("vane-store-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = try await fetch(source, workspace)
        try Task.checkCancellation()
        guard !invalidated, operations[path] == token else { throw CancellationError() }
        checkedSource.checkedAt = Date()
        let manifest = try Self.validate(folder)
        if let old = records[path], let version = manifest["version"] as? String,
           !ChromeWebStore.isNewer(version, than: old.version) {
            var repair = false
            // Downgrades remain forbidden. An explicit equivalent-version repair is
            // useful when startup could not load the accepted code or its files vanished.
            if !automatic, !ChromeWebStore.isNewer(old.version, than: version) {
                repair = !disabled.contains(path) && !loaded.contains(where: { $0.path == path })
                do {
                    let accepted = codeStore.code(for: old)
                    let savedManifest = try Self.validate(accepted)
                    try ExtensionDiagnostics.validateResources(savedManifest, in: accepted)
                    repair = repair || savedManifest["version"] as? String != old.version
                } catch { repair = true }
            }
            if !repair {
                try markCurrent(path, checkedSource)
                return false
            }
        }
        let accepted = try await loadCandidate(folder, path: path, installing: folders[path] == nil,
            replacing: folders[path] != nil, enable: !disabled.contains(path), storeSource: checkedSource,
            operationToken: token, automatic: automatic, review: review)
        if accepted { removeUnusedCopy(of: source) }
        return accepted
    }

    /// The copy iCloud sent of an extension that is now here from the store: a second entry for
    /// it, without its updates, which the other Macs would go back to once the store's is
    /// removed. iCloud counts the two as one (`portableRecords`), so nothing is deleted there.
    /// ponytail: a copy that has run here stays, for what it saved, which WebKit keeps under the
    /// copy's own ID. Taking that over means moving WebKit's folder while neither runs.
    private func removeUnusedCopy(of source: ChromeWebStore) {
        for (path, record) in records where record.store == nil && record.iCloudStoreID == source.id {
            guard !loaded.contains(where: { $0.path == path }), operations[path] == nil, restoring[path] == nil,
                  let saved = Self.storageFolder(of: controller, runtimeID: record.identity.lowercased()),
                  !FileManager.default.fileExists(atPath: saved.path) else { continue }
            try? remove(folder: path)
        }
    }

    /// An update nobody asked for: it says nothing when there is none, and never repairs.
    func updateFromStore(_ source: ChromeWebStore) async throws -> Bool {
        try await installStore(source, automatic: true, latest: { await $0.latestVersion() }, review: { _ in false })
    }

    /// The store has nothing newer than what is installed.
    private func markCurrent(_ path: String, _ checked: ChromeWebStore) throws {
        var next = records
        next[path]?.store = checked
        try codeStore.save(next)
        records = next
        if disabled.contains(path) || loaded.contains(where: { $0.path == path }) { failures[path] = nil }
    }

    func scheduleStoreUpdates() {
        guard !invalidated, profileID != Profile.incognito.id, records.values.contains(where: { $0.store != nil }),
              storeUpdateTimer == nil else { return }
        storeUpdateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkStoreUpdates() }
        }
        storeUpdateTimer?.tolerance = 360
        Task { @MainActor [weak self] in
            // Startup restoration owns its keys first; the hourly timer retries any busy installations.
            await Task.yield()
            self?.checkStoreUpdates()
        }
    }

    nonisolated static func isConnectionLoss(_ error: Error) -> Bool {
        let codes: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                                      .dnsLookupFailed, .cannotConnectToHost, .timedOut]
        return (error as? URLError).map { codes.contains($0.code) } ?? false
    }

    /// Whether a page of the extension's own is open: a tab in any Space, a window, a popup,
    /// its side panel.
    func showsPages(at path: String) -> Bool {
        guard let context = loaded.first(where: { $0.path == path })?.context else { return false }
        return extensionContexts(context).contains { !["BACKGROUND", "OFFSCREEN_DOCUMENT"].contains($0["contextType"] as? String ?? "") }
            || pages.contains { $0.context === context && ($0.window.isVisible || $0.window.isMiniaturized) }
            || TabStore.all.contains { $0.profileID == profileID && $0.everyTab.contains { $0.extensionPageContext === context } }
            || WebsitePopupWindow.live.contains { $0.tab.extensionPageContext === context }
    }

    func checkStoreUpdates() {
        guard !invalidated else { return }
        let now = Date()
        for (path, record) in records {
            guard let source = record.store, operations[path] == nil, restoring[path] == nil else { continue }
            let checked = storeCheckDates[path] ?? source.checkedAt ?? .distantPast
            // An update closes the extension's own pages, and with them what is typed there: as
            // in Chrome it waits for them, though not for one that is never closed.
            let interval: TimeInterval = showsPages(at: path) ? 7 * 86_400 : 86_400
            // A check dated ahead of the clock (it was set back) is due, not a wait until then.
            guard now < checked || now.timeIntervalSince(checked) >= interval else { continue }
            storeCheckDates[path] = now
            Task { [weak self] in
                guard let self, !invalidated else { return }
                do { _ = try await updateFromStore(source) }
                catch is CancellationError { }
                // The Mac woke before its network did: nothing is wrong with the extension,
                // and the next hourly tick asks again.
                catch where Self.isConnectionLoss(error) { storeCheckDates[path] = nil }
                catch {
                    if !invalidated, records[path]?.identity == record.identity {
                        failures[path] = "The store update could not be checked. The accepted version is retained. " + error.localizedDescription
                        rebuild()
                    }
                }
            }
        }
    }

    package func remove(_ context: WKWebExtensionContext) {
        guard let path = path(of: context) else { return }
        do { try remove(folder: path) }
        catch { warn("Could not remove that extension.", error.localizedDescription) }
    }

    package func remove(folder path: String) throws {
        let runtimeID = runtimeID(of: path), page = baseURL(of: path)?.host
        cancelOperation(path)
        try deactivate(path)
        if let record = records[path] {
            var next = records
            next[path] = nil
            do { try codeStore.save(next) }
            catch {
                failures[path] = "The extension was stopped, but its installation could not be removed. Check profile storage permissions and retry removal. " + error.localizedDescription
                throw error
            }
            records = next
            codeStore.discard(record)
        }
        ScopedPaths.remove(path: sourceFolder(for: path).path, from: myKey, bookmark: contextBookmarks[path])
        var bookmarks = contextBookmarks
        bookmarks[path] = nil
        contextBookmarks = bookmarks
        ExtensionConsent.remove(for: URL(fileURLWithPath: path), profileID: profileID)
        var identities = contextIdentifiers
        if let id = identities.removeValue(forKey: path) {
            safariSchemeIDs = safariSchemeIDs.filter { $0 != id && !$0.hasPrefix(id + ".") }
        }
        contextIdentifiers = identities
        if let page {
            ExtensionTabGroups.forgetChoices(for: page)
            debugger.used = debugger.used.filter { $0.value.owner != page }
        }
        folders[path] = nil
        failures[path] = nil
        limitations[path] = nil
        metadataIcons[path] = nil
        contextIcons[path] = nil
        listedSources[path] = nil
        legacyMetadata[path] = nil
        disabled.remove(path)
        ExtensionUserScriptsAPI.forget(path: path, profileID: profileID)
        deniedSites[path] = nil
        saveManagement()
        setPins(pins.filter { $0 != path })
        if let runtimeID {
            removePersistentData(runtimeID: runtimeID)
            ExtensionHooks.removed(runtimeID, profileID)
        }
    }

    func disable(_ path: String) throws {
        cancelOperation(path)
        try deactivate(path)
        disabled.insert(path)
        failures[path] = nil
        saveManagement()
    }

    @discardableResult
    func refresh(_ path: String,
                 review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws -> Bool {
        guard folders[path] != nil else { throw Failure("This extension has been removed. Install it again.") }
        if let source = storeSource(for: path) { return try await installStore(source, review: review) }
        if let source = records[path]?.safari {
            guard operations[path] == nil else { return false }
            let token = UUID()
            operations[path] = token
            defer { if operations[path] == token { operations[path] = nil }; rebuild() }
            let candidate = try await source.resolve()
            try Task.checkCancellation()
            guard !invalidated, operations[path] == token else { throw CancellationError() }
            return try await loadSafariCandidate(candidate, path: path, installing: false,
                enable: !disabled.contains(path), operationToken: token, review: review)
        }
        return try await loadCandidate(sourceFolder(for: path), path: path, installing: false,
                                       replacing: true, enable: !disabled.contains(path), review: review)
    }

    package func setEnabled(_ enabled: Bool, for path: String,
                    review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws {
        guard folders[path] != nil else { throw Failure("This extension has been removed.") }
        if !enabled { try disable(path); return }
        guard !loaded.contains(where: { $0.path == path }) else { return }
        if records[path] != nil { try await restoreAccepted(path, enabling: true, review: review) }
        else { _ = try await loadCandidate(sourceFolder(for: path), path: path, installing: false, replacing: true, enable: true, review: review) }
    }

    package func retry(_ path: String) async throws {
        if records[path] != nil, !loaded.contains(where: { $0.path == path }) {
            try await restoreAccepted(path, enabling: !disabled.contains(path))
        } else { _ = try await refresh(path) }
    }

    package func chooseUpdate(for path: String) {
        guard folders[path] != nil, profileID != Profile.incognito.id else { return }
        if storeSource(for: path) != nil {
            Task {
                do { _ = try await refresh(path) }
                catch is CancellationError { }
                catch { warn("Could not update that extension.", error.localizedDescription) }
            }
            return
        }
        if records[path]?.safari != nil || path.hasPrefix("/safari-extension/") { runInstallPanel(updating: path); return }
        let panel = NSOpenPanel()
        panel.title = "Update Extension from Folder"
        panel.message = "Choose the replacement extension folder containing manifest.json. Vane checks a separate copy and reviews added access. Your extension identity and settings are kept."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = sourceFolder(for: path).deletingLastPathComponent()
        guard panel.runModal() == .OK, let source = panel.url else { return }
        Task {
            do { _ = try await loadCandidate(source, path: path, installing: false, replacing: true, enable: !disabled.contains(path)) }
            catch is CancellationError { }
            catch { warn("Could not update that extension.", error.localizedDescription) }
        }
    }

    /// The runtime IDs of the extensions being started, updated or restarted, not turned off.
    var startingIDs: Set<String> {
        guard !invalidated else { return [] }
        return Set(Set(operations.keys).union(restoring.keys).filter { !disabled.contains($0) }.compactMap { runtimeID(of: $0) })
    }

    package func begin(_ path: String) {
        if let owner = runtimeID(of: path) { ExtensionChromeSettings.starting(owner: owner, profileID: profileID) }
        restoring[path] = Task {
            defer { restoring[path] = nil; prunePins(); rebuild() }
            do {
                if records[path] != nil { try await restoreAccepted(path, enabling: true) }
                else { _ = try await loadCandidate(sourceFolder(for: path), path: path, installing: false, replacing: false, enable: true) }
            } catch is CancellationError { }
            catch { if folders[path] != nil { failures[path] = error.localizedDescription }; rebuild() }
        }
    }

    /// All source reads finish before WebKit parsing or consent. WebKit only sees the
    /// private staged copy, never a developer's mutable source after adoption.
    @discardableResult
    package func load(_ folder: URL, installing: Bool, replacing: Bool = false,
              review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws -> Bool {
        if ["app", "appex"].contains(folder.pathExtension.lowercased()) {
            let generations = installationGenerations()
            let candidates = try await Task.detached(priority: .utility) { try SafariExtensionSource.candidates(in: folder) }.value
            #if DEBUG
            if let safariDiscoveryDidVerify { await safariDiscoveryDidVerify() }
            #endif
            try Task.checkCancellation()
            guard candidates.count == 1, let candidate = candidates.first else { throw Failure("This app contains several Safari extensions. Choose its specific .appex bundle, or use Install Extension in the extension manager.") }
            let path = candidate.source.key
            guard !invalidated, installationGenerations()[path] == generations[path] else { throw CancellationError() }
            return try await loadSafariCandidate(candidate, path: path, installing: folders[path] == nil, enable: !disabled.contains(path), review: review)
        }
        let path = folder.resolvingSymlinksInPath().path
        return try await loadCandidate(folder, path: path, installing: installing, replacing: replacing,
                                       enable: !disabled.contains(path), review: review)
    }

    @discardableResult
    func loadCandidate(_ source: URL, path: String, installing: Bool, replacing: Bool,
                               enable: Bool, storeSource: ChromeWebStore? = nil, operationToken: UUID? = nil,
                               automatic: Bool = false, review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws -> Bool {
        guard !invalidated, profileID != Profile.incognito.id else { throw CancellationError() }
        guard records[path]?.safari == nil, !path.hasPrefix("/safari-extension/") else { throw Failure("Use Update from App for this Safari extension.") }
        guard storeSource.map({ $0.isValid && $0.key == path }) ?? (!path.hasPrefix("/chrome-web-store/") && records[path]?.store == nil) else {
            throw Failure("Use Update from Store for this extension.")
        }
        if let metadataFailure, !replacing || installing || folders[path] == nil { throw Failure(metadataFailure) }
        try Task.checkCancellation()
        guard operations[path] == nil || operationToken != nil && operations[path] == operationToken else { return false }
        guard replacing || !loaded.contains(where: { $0.path == path }) else { return false }
        let token = operationToken ?? UUID()
        operations[path] = token
        let oldRecord = records[path]
        let previous = ExtensionConsent.saved(for: URL(fileURLWithPath: path), profileID: profileID)
        var stage: ExtensionCodeStore.Stage?
        var accepted = false
        var replaced = false
        var approvalChanged = false
        var bookmarkAdded = false
        var dropped: (scripts: [[String: Any]], worlds: [[String: Any]])?
        defer {
            if operations[path] == token { operations[path] = nil }
            if !accepted, let stage { codeStore.discard(stage) }
            if !accepted, bookmarkAdded { ScopedPaths.remove(path: source.resolvingSymlinksInPath().path, from: myKey) }
            prunePins()
            rebuild()
        }
        func checkLifetime() throws {
            try Task.checkCancellation()
            guard !invalidated, operations[path] == token else { throw CancellationError() }
        }
        do {
            let store = codeStore
            let frozen = try await Task.detached(priority: .utility) { try store.stage(source) }.value
            stage = frozen
            try checkLifetime()
            let manifestData = try Self.readManifest(frozen.url)
            let manifest = try Self.validate(frozen.url, data: manifestData)
            try ExtensionDiagnostics.validateResources(manifest, in: frozen.url)
            let ext = try await runtimeExtension(in: frozen.url, manifest: manifest,
                                                 userScripts: ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID))
            try checkLifetime()
            let parseErrors = ExtensionDiagnostics.blockingErrors(ext.errors, manifest: manifest)
            guard parseErrors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(parseErrors) + "\nFix the extension folder and retry.") }
            let issues = ExtensionDiagnostics.limitations(manifest, extension: ext)
            let requested = ExtensionAccess(ext)
            let request = ExtensionConsent.Review(name: ext.displayName ?? source.lastPathComponent,
                requested: requested, previous: ExtensionAccess.grandfathered(previous, declared: oldRecord.flatMap { try? Self.validate(codeStore.resources(for: $0)) }
                    .map(ExtensionAccess.vaneProvided(by:)) ?? []), installing: installing, limitations: issues,
                newlySupportedCapabilities: installing ? [] : requested.permissions.intersection(Self.integratedCapabilities)
                    .subtracting(oldRecord?.integratedCapabilities ?? []).subtracting(ExtensionAccess.answeredBeforeReview),
                updating: !automatic && !installing && (replacing || oldRecord == nil), currentVersion: oldRecord?.version, candidateVersion: ext.version)
            if request.needsApproval, !review(request) {
                try checkLifetime()
                if folders[path] != nil { failures[path] = "The update needs permission review. The accepted version and its approval are kept. Choose " + (storeSource == nil ? "Update from Folder" : "Update from Store") + " when you are ready to review it." }
                return false
            }
            try checkLifetime()
            // Preserve the existing warning for an edited manifest, even though the staged
            // copy is safe. Other source resource edits cannot change reviewed bytes.
            guard (try? Self.readManifest(source)) == manifestData else {
                throw Failure("manifest.json changed while Vane was checking it. Retry to review the current extension before enabling it.")
            }
            let identity = oldRecord?.identity ?? contextIdentifiers[path].flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString
            var record = ExtensionCodeStore.Record(identity: identity, revision: frozen.revision,
                sourcePath: storeSource?.listingURL.absoluteString ?? source.resolvingSymlinksInPath().path, name: ext.displayName ?? source.lastPathComponent,
                version: ext.version ?? "Unknown", summary: ext.displayDescription ?? "",
                required: requested,
                optional: ExtensionAccess(permissions: Set(ext.optionalPermissions.map(\.rawValue)), sites: Set(ext.optionalPermissionMatchPatterns.map(\.string))),
                compatibility: issues, integratedCapabilities: requested.permissions.intersection(Self.integratedCapabilities), store: storeSource)
            let fresh = oldRecord == nil && contextIdentifiers[path] == nil && folders[path] == nil
            let recovered = oldRecord == nil ? recoveredStoreSuffix(identity: identity, path: path) : nil
            record.storeHostSuffix = fresh ? storeSource?.id : oldRecord?.storeHostSuffix ?? recovered
            record.usesSafariWebExtensionScheme = oldRecord?.usesSafariWebExtensionScheme
                ?? (fresh || recovered != nil || (oldRecord == nil && safariSchemeIDs.contains(identity)))
            record.installedAt = oldRecord == nil ? Date() : oldRecord?.installedAt
            record.iCloudIdentity = oldRecord?.iCloudIdentity
            record.iCloudStoreID = oldRecord?.iCloudStoreID
            record.nativeMessagingErrorCompatibilityVersion = ExtensionNativeMessagingErrors.retainedVersion(from: oldRecord,
                for: record.required, optional: record.optional)
            // As in Chrome, an update drops the user scripts it registered: it registers them again when
            // told of the update, which the old ones would make fail over an ID already in use.
            if let oldRecord, enable || oldRecord.version != record.version {
                let kept = userScripts.saved(path)
                if !kept.scripts.isEmpty {
                    try userScripts.save(path, scripts: [], worlds: kept.worlds)
                    dropped = kept
                }
            }
            if enable {
                try deactivate(path)
                replaced = true
                let context = try makeContext(ext, path: path, identity: identity, runtimeID: storeSource?.id,
                    safariScheme: record.usesSafariWebExtensionScheme == true, pageHost: record.pageHost,
                    nativeMessagingErrorCompatibilityVersion: record.nativeMessagingErrorCompatibilityVersion)
                candidates[path] = context
                if let storeSource {
                    try await waitForDataPurge(storeSource.id, checkLifetime: checkLifetime)
                    if oldRecord == nil && folders[path] == nil {
                        // Left by a Vane that did not remove it with the extension.
                        Self.removeStorageFolder(of: controller, runtimeID: storeSource.id)
                        // Left by an install that failed after its worker ran, which would not be told it is new.
                        ExtensionHooks.removed(storeSource.id, profileID)
                        let data = await controller.dataRecord(ofTypes: Self.persistentExtensionDataTypes, for: context)
                        try checkLifetime()
                        if let data {
                            await purgeData(data, runtimeID: storeSource.id)
                            try checkLifetime()
                            guard data.errors.isEmpty else { throw Failure("Data from a removed store extension could not be cleared. Retry before reinstalling it.\n" + ExtensionDiagnostics.describe(data.errors)) }
                        }
                    }
                }
                try checkLifetime()
                let key = ObjectIdentifier(context)
                let dnr = manifest["declarative_net_request"] as? [String: Any]
                let resources = dnr?["rule_resources"] as? [[String: Any]]
                let preparesRules = fresh && resources?.contains(where: { $0["enabled"] as? Bool == true }) == true
                    && !requested.permissions.isDisjoint(with: ["declarativeNetRequest", "declarativeNetRequestWithHostAccess"])
                if preparesRules { Self.installingRules[key] = 0 }
                extras.replacedVersions[key] = oldRecord?.version
                defer { Self.installingRules[key] = nil }
                try await loadContext(context, checkLifetime: checkLifetime)
                if ext.hasBackgroundContent { try await ExtensionBackgroundStartup.load(context, checkLifetime: checkLifetime) }
                if preparesRules {
                    let state = Self.initialRuleState(controller: controller, context: context)
                    let settled = try await Self.waitForInitialRules(state, pending: { Self.installingRules[key] != 0 }) {
                        try checkLifetime()
                        guard context.isLoaded else { throw CancellationError() }
                        let errors = ExtensionDiagnostics.blockingErrors(context.errors, manifest: manifest)
                        guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
                    }
                    if !settled {
                        NSLog("[vane] extension network rules not confirmed ready within %ld s; finishing install (pending updates: %ld, state observable: %@)",
                              Int(Self.initialRulesTimeout.components.seconds), Self.installingRules[key] ?? 0, state == nil ? "no" : "yes")
                    }
                }
                try checkLifetime()
                let errors = ExtensionDiagnostics.blockingErrors(context.errors, manifest: manifest)
                guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
            }
            try checkLifetime()
            if storeSource == nil {
                let alreadyBookmarked = ScopedPaths.savedChoices(myKey).contains { $0.url?.resolvingSymlinksInPath().path == record.sourcePath }
                guard ScopedPaths.add(source, to: myKey) else { throw Failure("macOS would not let Vane keep access to the source folder. Choose it again; the accepted version is retained.") }
                bookmarkAdded = !alreadyBookmarked
            }
            try ExtensionConsent.save(requested, for: URL(fileURLWithPath: path), profileID: profileID)
            approvalChanged = true
            var next = records
            next[path] = record
            if metadataFailure != nil { try codeStore.retainUnusableIndex() }
            try codeStore.save(next)
            records = next
            metadataFailure = nil
            var identities = contextIdentifiers
            identities[path] = identity
            if record.usesSafariWebExtensionScheme == true {
                safariSchemeIDs.insert(identity + (record.storeHostSuffix.map { "." + $0 } ?? ""))
            }
            contextIdentifiers = identities
            if let bookmark = ScopedPaths.savedChoices(myKey).first(where: { $0.url?.resolvingSymlinksInPath().path == record.sourcePath })?.data {
                var bookmarks = contextBookmarks
                let oldBookmark = bookmarks[path]
                bookmarks[path] = bookmark
                contextBookmarks = bookmarks
                if let oldBookmark, oldBookmark != bookmark { ScopedPaths.remove(path: oldRecord?.sourcePath ?? path, from: myKey, bookmark: oldBookmark) }
            }
            folders[path] = record.name
            if enable { disabled.remove(path) }
            failures[path] = nil
            limitations[path] = issues
            saveManagement()
            metadataIcons[path] = ext.icon(for: CGSize(width: 40, height: 40))
            if let context = candidates.removeValue(forKey: path) { publish(context, at: path) }
            accepted = true
            if let oldRecord { codeStore.discard(oldRecord) }
            startPolling()
            scheduleStoreUpdates()
            SiteChanges.shared.bump()
            return true
        } catch {
            if let dropped, !invalidated, folders[path] != nil {
                try? userScripts.save(path, scripts: dropped.scripts, worlds: dropped.worlds)
            }
            if operations[path] == token, !invalidated {
                if approvalChanged {
                    if let previous { try? ExtensionConsent.save(previous, for: URL(fileURLWithPath: path), profileID: profileID) }
                    else { ExtensionConsent.remove(for: URL(fileURLWithPath: path), profileID: profileID) }
                }
                if replaced {
                    do {
                        try deactivate(path)
                        if let oldRecord, enable {
                            // A caller may cancel only its update task. Recover independently
                            // of that cancellation, while disable/remove/profile deletion still
                            // invalidate the operation token and prevent resurrection.
                            let recovery = Task { @MainActor in
                                try await self.context(for: oldRecord, path: path) {
                                    guard !self.invalidated, self.operations[path] == token else { throw CancellationError() }
                                }
                            }
                            let restored = try await recovery.value
                            guard !invalidated, operations[path] == token else {
                                try? unloadContext(restored); closePages(for: restored); throw CancellationError()
                            }
                            publish(restored, at: path)
                        }
                    } catch {
                        failures[path] = "The update failed and the accepted version could not be restarted. Choose Retry. Your identity and settings are retained.\n" + error.localizedDescription
                        throw error
                    }
                }
                if folders[path] != nil {
                    failures[path] = ExtensionDiagnostics.describe([error]) + (oldRecord != nil
                        ? "\nThe accepted code, approval, identity, and settings are retained. Choose Update from Folder to repair the source, or Retry to restart the accepted version."
                        : "\nRepair or locate the source folder and choose Update from Folder. Your identity, approval, and settings are retained.")
                }
            }
            throw error
        }
    }

    func removePersistentData(runtimeID: String) {
        let key = DataPurgeKey(profileID: profileID, runtimeID: runtimeID)
        let token = UUID(), controller = controller
        let previous = Self.dataPurges[key]?.task
        let task = Task { @MainActor in
            if let previous { await previous.value }
            let records = await controller.dataRecords(ofTypes: Self.persistentExtensionDataTypes)
                .filter { $0.uniqueIdentifier == runtimeID }
            await controller.removeData(ofTypes: Self.persistentExtensionDataTypes, from: records)
            let errors = records.flatMap(\.errors)
            if !errors.isEmpty {
                warn("Extension data could not be completely erased", ExtensionDiagnostics.describe(errors))
            }
            Self.removeStorageFolder(of: controller, runtimeID: runtimeID)
            if Self.dataPurges[key]?.token == token { Self.dataPurges[key] = nil }
        }
        // Register before yielding: a same-identity reinstall must await this deletion.
        Self.dataPurges[key] = DataPurge(token: token, task: task)
    }

    func waitForDataPurge(_ runtimeID: String, checkLifetime: () throws -> Void) async throws {
        if let purge = Self.dataPurges[DataPurgeKey(profileID: profileID, runtimeID: runtimeID)] {
            await purge.task.value
        }
        try checkLifetime()
    }

    func purgeData(_ data: WKWebExtension.DataRecord, runtimeID: String) async {
        let key = DataPurgeKey(profileID: profileID, runtimeID: runtimeID)
        let token = UUID(), controller = controller
        let task = Task { @MainActor in
            await controller.removeData(ofTypes: Self.persistentExtensionDataTypes, from: [data])
        }
        Self.dataPurges[key] = DataPurge(token: token, task: task)
        await task.value
        if Self.dataPurges[key]?.token == token { Self.dataPurges[key] = nil }
    }

    static func verifySnapshot(_ url: URL, source: SafariExtensionSource) async throws {
        try await Task.detached(priority: .utility) {
            let signature = try SafariExtensionSource.verify(url)
            guard signature.identifier == source.extensionBundleID, signature.team == source.teamID,
                  signature.hash == source.signatureHash else {
                throw Failure("The accepted Safari extension’s verified signing identity or resources changed. Choose Update from App to review a fresh copy.")
            }
        }.value
    }

    /// Run the same consent/transaction lifecycle as unpacked code, but preserve the
    /// signed bundle and derive runtime.id solely from its verified identity.
    @discardableResult
    func loadSafariCandidate(_ candidate: SafariExtensionSource.Candidate, path: String,
                                     installing: Bool, enable: Bool, operationToken: UUID? = nil,
                                     review: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws -> Bool {
        guard !invalidated, profileID != Profile.incognito.id else { throw CancellationError() }
        guard candidate.source.isValid, candidate.source.key == path else { throw Failure("Invalid Safari extension identity.") }
        if let metadataFailure, installing || folders[path] == nil { throw Failure(metadataFailure) }
        try Task.checkCancellation()
        let token: UUID
        if let operationToken {
            guard operations[path] == operationToken else { throw CancellationError() }
            token = operationToken
        } else {
            guard operations[path] == nil else { return false }
            token = UUID()
        }
        let oldRecord = records[path]
        if let saved = oldRecord?.safari, !saved.matches(candidate.source) {
            throw Failure("The app’s verified Safari extension identity changed. The saved installation is retained.")
        }
        guard oldRecord == nil || oldRecord?.safari != nil else { throw Failure("That identity conflicts with a folder installation.") }
        operations[path] = token
        let consentURL = URL(fileURLWithPath: path)
        let previous = ExtensionConsent.saved(for: consentURL, profileID: profileID)
        var stage: ExtensionCodeStore.Stage?
        var accepted = false, replaced = false, approvalChanged = false
        defer {
            if operations[path] == token { operations[path] = nil }
            if !accepted, let stage { codeStore.discard(stage) }
            prunePins(); rebuild()
        }
        func checkLifetime() throws {
            try Task.checkCancellation()
            guard !invalidated, operations[path] == token else { throw CancellationError() }
        }
        do {
            let store = codeStore
            let frozen = try await Task.detached(priority: .utility) { try store.stage(candidate.bundleURL, appExtension: true) }.value
            stage = frozen
            try checkLifetime()
            let bundleURL = frozen.url.appendingPathComponent("extension.appex", isDirectory: true)
            try await Self.verifySnapshot(bundleURL, source: candidate.source)
            let resources = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
            let manifest = try Self.validate(resources)
            try ExtensionDiagnostics.validateResources(manifest, in: resources)
            guard let bundle = Bundle(url: bundleURL) else { throw Failure("The Safari extension bundle is invalid.") }
            let ext = try await runtimeExtension(in: resources, manifest: manifest, appBundle: bundle, signatureHash: candidate.source.signatureHash)
            try checkLifetime()
            let errors = ExtensionDiagnostics.blockingErrors(ext.errors, manifest: manifest)
            guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
            let issues = ExtensionDiagnostics.limitations(manifest, extension: ext)
            let requested = ExtensionAccess(ext)
            let request = ExtensionConsent.Review(name: ext.displayName ?? candidate.source.extensionBundleID,
                requested: requested, previous: ExtensionAccess.grandfathered(previous, declared: oldRecord.flatMap { try? Self.validate(codeStore.resources(for: $0)) }
                    .map(ExtensionAccess.vaneProvided(by:)) ?? []), installing: installing, limitations: issues,
                newlySupportedCapabilities: installing ? [] : requested.permissions.intersection(Self.integratedCapabilities)
                    .subtracting(oldRecord?.integratedCapabilities ?? []).subtracting(ExtensionAccess.answeredBeforeReview),
                updating: !installing, currentVersion: oldRecord?.version, candidateVersion: ext.version,
                verifiedSigner: "Verified Team ID: \(candidate.source.teamID)\nCertificate: \(candidate.certificateCommonName)")
            if request.needsApproval, !review(request) {
                try checkLifetime()
                if folders[path] != nil { failures[path] = "The app update was not approved. Your accepted code, access, identity, and settings are retained. Choose Update from App when ready to review it." }
                return false
            }
            try checkLifetime()
            // Verify both live signed bundles again after the modal review, before any
            // candidate can run. The immutable private snapshot supplies every web file.
            let current = try await Task.detached(priority: .utility) {
                try SafariExtensionSource.candidates(in: URL(fileURLWithPath: candidate.source.appPath))
                    .first { candidate.source.matches($0.source) }
            }.value
            guard current?.source.signatureHash == candidate.source.signatureHash else {
                throw Failure("The app changed while Vane was reviewing it. Retry to review its current Safari extension.")
            }
            try checkLifetime()
            let identity = oldRecord?.identity ?? contextIdentifiers[path].flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString
            var record = ExtensionCodeStore.Record(identity: identity, revision: frozen.revision,
                sourcePath: candidate.source.appPath, name: ext.displayName ?? candidate.source.extensionBundleID,
                version: ext.version ?? "Unknown", summary: ext.displayDescription ?? "", required: requested,
                optional: ExtensionAccess(permissions: Set(ext.optionalPermissions.map(\.rawValue)), sites: Set(ext.optionalPermissionMatchPatterns.map(\.string))),
                compatibility: issues, integratedCapabilities: requested.permissions.intersection(Self.integratedCapabilities), safari: candidate.source)
            record.iCloudIdentity = oldRecord?.iCloudIdentity
            record.iCloudStoreID = oldRecord?.iCloudStoreID
            record.nativeMessagingErrorCompatibilityVersion = ExtensionNativeMessagingErrors.retainedVersion(from: oldRecord,
                for: record.required, optional: record.optional, safari: true)
            if enable {
                try deactivate(path); replaced = true
                let context = try makeContext(ext, path: path, identity: identity, runtimeID: candidate.source.runtimeID,
                    nativeMessagingErrorCompatibilityVersion: record.nativeMessagingErrorCompatibilityVersion, safari: true)
                candidates[path] = context
                try await waitForDataPurge(candidate.source.runtimeID, checkLifetime: checkLifetime)
                if oldRecord == nil && folders[path] == nil {
                    Self.removeStorageFolder(of: controller, runtimeID: candidate.source.runtimeID)
                    let types = Self.persistentExtensionDataTypes
                    let data = await controller.dataRecord(ofTypes: types, for: context)
                    try checkLifetime()
                    if let data {
                        await purgeData(data, runtimeID: candidate.source.runtimeID)
                        try checkLifetime()
                        guard data.errors.isEmpty else { throw Failure("Data from a removed Safari extension could not be cleared. Retry before reinstalling it.\n" + ExtensionDiagnostics.describe(data.errors)) }
                    }
                }
                try checkLifetime()
                try await loadContext(context, checkLifetime: checkLifetime)
                if ext.hasBackgroundContent { try await ExtensionBackgroundStartup.load(context, checkLifetime: checkLifetime) }
                try checkLifetime()
                let errors = ExtensionDiagnostics.blockingErrors(context.errors, manifest: manifest)
                guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
            }
            try checkLifetime()
            try ExtensionConsent.save(requested, for: consentURL, profileID: profileID); approvalChanged = true
            var next = records; next[path] = record
            if metadataFailure != nil { try codeStore.retainUnusableIndex() }
            try codeStore.save(next)
            records = next; metadataFailure = nil
            var identities = contextIdentifiers; identities[path] = identity; contextIdentifiers = identities
            folders[path] = record.name
            if enable { disabled.remove(path) }
            failures[path] = nil; limitations[path] = issues
            saveManagement()
            metadataIcons[path] = ext.icon(for: CGSize(width: 40, height: 40))
            if let context = candidates.removeValue(forKey: path) { publish(context, at: path) }
            accepted = true
            if let oldRecord { codeStore.discard(oldRecord) }
            startPolling(); SiteChanges.shared.bump()
            return true
        } catch {
            if !invalidated, operations[path] == token {
                if approvalChanged {
                    if let previous { try? ExtensionConsent.save(previous, for: consentURL, profileID: profileID) }
                    else { ExtensionConsent.remove(for: consentURL, profileID: profileID) }
                }
                if replaced {
                    try? deactivate(path)
                    if let oldRecord, enable {
                        // Updates retain the prior verified snapshot. The installed app
                        // can already have changed, so recovery checks its signed identity
                        // without requiring the old resource digest still be installed.
                        do {
                            let restored = try await Task { @MainActor in
                                try await self.context(for: oldRecord, path: path, recoveringSafariUpdate: true) {
                                    guard !self.invalidated, self.operations[path] == token else { throw CancellationError() }
                                }
                            }.value
                            guard !invalidated, operations[path] == token else { try? unloadContext(restored); throw CancellationError() }
                            publish(restored, at: path)
                        } catch { failures[path] = "The app update failed and the accepted extension could not restart. Choose Retry. Your settings are retained. " + error.localizedDescription }
                    }
                }
                if folders[path] != nil, failures[path] == nil { failures[path] = error.localizedDescription + "\nChoose Retry or Update from App. Your installation and settings are retained." }
            }
            throw error
        }
    }

    @MainActor struct RuntimeAccess {
        let granted: [WKWebExtension.Permission: Date]
        let denied: [WKWebExtension.Permission: Date]
        let grantedSites: [WKWebExtension.MatchPattern: Date]
        let deniedSites: [WKWebExtension.MatchPattern: Date]
        init(_ context: WKWebExtensionContext) {
            granted = context.grantedPermissions; denied = context.deniedPermissions
            grantedSites = context.grantedPermissionMatchPatterns; deniedSites = context.deniedPermissionMatchPatterns
        }
        func apply(to context: WKWebExtensionContext) {
            context.grantedPermissions = granted; context.deniedPermissions = denied
            context.grantedPermissionMatchPatterns = grantedSites; context.deniedPermissionMatchPatterns = deniedSites
        }
    }

    /// A worker bootstrap is immutable for one native context. Recreate only MV3
    /// workers when the selection changes, retaining their exact access decisions.
    /// One task coalesces changes and lets installation/removal keep their tokens.
    /// Also when the user turned `chrome.userScripts` on or off, which a worker gets in its bootstrap.
    func restartStaleWorkers() {
        func stale(_ path: String, _ ext: WKWebExtension) -> Bool {
            ExtensionHooks.workerIdentity(ext).map {
                $0 != userAgent.effective || ExtensionHooks.workerUserScripts(ext) != ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID)
            } ?? false
        }
        guard !invalidated, workerIdentityUpdate == nil,
              loaded.contains(where: { stale($0.path, $0.context.webExtension) }) else { return }
        workerIdentityUpdate = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { workerIdentityUpdate = nil }
            var failed: Set<String> = []
            while !invalidated && !Task.isCancelled {
                let restarting = loaded.filter { item in !failed.contains(item.path) && stale(item.path, item.context.webExtension) }
                guard !restarting.isEmpty else { return }
                var busy = false
                for item in restarting {
                    // Earlier restarts yield. A later path may already have a new
                    // context and different access decisions when this turn resumes.
                    guard loaded.first(where: { $0.path == item.path })?.context === item.context,
                          stale(item.path, item.context.webExtension) else { continue }
                    guard operations[item.path] == nil, restoring[item.path] == nil else { busy = true; continue }
                    guard let record = records[item.path], !disabled.contains(item.path) else { failed.insert(item.path); continue }
                    let token = UUID(), generation = installationGenerations()[item.path]
                    let access = RuntimeAccess(item.context)
                    operations[item.path] = token
                    defer { if operations[item.path] == token { operations[item.path] = nil }; rebuild() }
                    do {
                        try deactivate(item.path)
                        let replacement = try await context(for: record, path: item.path, inheritingAccess: access) {
                            try Task.checkCancellation()
                            guard !self.invalidated, self.operations[item.path] == token,
                                  self.installationGenerations()[item.path] == generation else { throw CancellationError() }
                        }
                        guard !invalidated, operations[item.path] == token, !Task.isCancelled else {
                            try? unloadContext(replacement); closePages(for: replacement); throw CancellationError()
                        }
                        publish(replacement, at: item.path)
                        failures[item.path] = nil
                        SiteChanges.shared.bump()
                    } catch is CancellationError { failed.insert(item.path) }
                    catch {
                        failed.insert(item.path)
                        if !invalidated, operations[item.path] == token {
                            failures[item.path] = "The extension could not restart with the selected user agent. Choose Retry. Its accepted code and settings are retained. " + error.localizedDescription
                        }
                    }
                }
                if busy {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
            }
        }
    }

    /// `userScripts`: the user allowed `chrome.userScripts`, which its worker then has.
    func runtimeExtension(in folder: URL, manifest: [String: Any], appBundle: Bundle? = nil,
                                  userScripts: Bool = false, signatureHash: String? = nil) async throws -> WKWebExtension {
        let original: WKWebExtension
        if let appBundle { original = try await WKWebExtension(appExtensionBundle: appBundle) }
        else { original = try await WKWebExtension(resourceBaseURL: folder) }
        guard (manifest["manifest_version"] as? Int) == 3 else { return original }
        // Missing runtime introspection must not silently qualify a worker as a page.
        guard original.responds(to: NSSelectorFromString("_hasServiceWorkerBackgroundContent")) else {
            throw Failure("This WebKit version cannot determine the extension background environment.")
        }
        return try await ExtensionHooks.prepareWorker(original, folder, codeStore, appBundle?.bundleURL, signatureHash, manifest,
                                                     userAgent.effective, appBundle != nil, userScripts)
    }

    // A corrupt index must not move an existing installation to a new web origin.
    func recoveredStoreSuffix(identity: String, path: String) -> String? {
        guard let id = storeSource(for: path)?.id, safariSchemeIDs.contains(identity + "." + id) else { return nil }
        return id
    }

    static func extensionBaseURL(identity: String, safariScheme: Bool) -> URL? {
        let scheme = safariScheme ? "safari-web-extension" : "webkit-extension"
        return URL(string: "\(scheme)://\(identity.lowercased())/")
    }

    func makeContext(_ ext: WKWebExtension, path: String, identity: String, runtimeID: String? = nil, safariScheme: Bool = false, pageHost: String? = nil,
                             nativeMessagingErrorCompatibilityVersion: Int? = nil, safari: Bool = false) throws -> WKWebExtensionContext {
        if safari { markSafariPages(host: identity.lowercased()) }
        let context = WKWebExtensionContext(for: ext)
        context.uniqueIdentifier = runtimeID ?? identity.lowercased()
        context.baseURL = Self.extensionBaseURL(identity: pageHost ?? identity, safariScheme: safariScheme)!
        context.isInspectable = Settings.inspectorEnabled
        context.inspectionName = ext.displayName
        context.unsupportedAPIs = ExtensionDiagnostics.unsupportedAPIs
        let native = WKWebExtension.Permission(rawValue: "nativeMessaging")
        let optional = ExtensionAccess(permissions: Set(ext.optionalPermissions.map(\.rawValue)),
            sites: Set(ext.optionalPermissionMatchPatterns.map(\.string)))
        let approved = ExtensionNativeMessagingErrors.isApproved(version: nativeMessagingErrorCompatibilityVersion,
            required: ExtensionAccess(ext), optional: optional, safari: safari)
        if approved {
            // Signed Safari sources otherwise have an automatic NSExtension
            // fallback. Exposing either API requires our permanent denial owner.
            guard controller.delegate === self,
                  responds(to: NSSelectorFromString("webExtensionController:sendMessage:toApplicationWithIdentifier:forExtensionContext:replyHandler:")),
                  responds(to: NSSelectorFromString("webExtensionController:connectUsingMessagePort:forExtensionContext:completionHandler:")) else {
                throw Failure("Native messaging error handling is unavailable. Desktop apps remain blocked.")
            }
            context.unsupportedAPIs.subtract(ExtensionNativeMessagingErrors.apiNames)
            context.setPermissionStatus(.grantedExplicitly, for: native)
        } else {
            context.setPermissionStatus(.deniedExplicitly, for: native)
        }
        for permission in ext.requestedPermissions where !ExtensionDiagnostics.unsupportedPermissions.contains(permission.rawValue) {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in ext.requestedPermissionMatchPatterns.union(ext.allRequestedMatchPatterns) { context.setPermissionStatus(.grantedExplicitly, for: pattern) }
        for site in deniedSites[path] ?? [] {
            if let pattern = try? WKWebExtension.MatchPattern(string: site) { context.setPermissionStatus(.deniedExplicitly, for: pattern) }
        }
        return context
    }

    func context(for record: ExtensionCodeStore.Record, path: String, recoveringSafariUpdate: Bool = false, inheritingAccess access: RuntimeAccess? = nil, checkLifetime: @escaping @MainActor () throws -> Void) async throws -> WKWebExtensionContext {
        let folder: URL
        let appBundle: Bundle?
        if let safari = record.safari {
            let current = try await safari.resolve()
            guard recoveringSafariUpdate || current.source.signatureHash == safari.signatureHash else { throw Failure("The app was updated. Choose Update from App to review its extension before enabling it.") }
            guard let bundleURL = codeStore.bundle(for: record) else { throw Failure("The accepted Safari extension bundle is unavailable.") }
            try await Self.verifySnapshot(bundleURL, source: safari)
            folder = codeStore.resources(for: record)
            guard let bundle = Bundle(url: bundleURL) else { throw Failure("The accepted Safari extension bundle is unavailable.") }
            appBundle = bundle
        } else {
            folder = codeStore.code(for: record)
            appBundle = nil
        }
        let manifest = try Self.validate(folder)
        try ExtensionDiagnostics.validateResources(manifest, in: folder)
        let ext = try await runtimeExtension(in: folder, manifest: manifest, appBundle: appBundle,
                                             userScripts: appBundle == nil && ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID),
                                             signatureHash: record.safari?.signatureHash)
        let errors = ExtensionDiagnostics.blockingErrors(ext.errors, manifest: manifest)
        guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
        // Record access is checked against the actual code before anything can execute.
        guard ExtensionAccess(ext) == record.required else { throw Failure("The accepted extension files changed. Choose " + (record.safari == nil ? "Update from Folder" : "Update from App") + " to validate and review a fresh copy.") }
        try checkLifetime()
        let context = try makeContext(ext, path: path, identity: record.identity, runtimeID: record.safari?.runtimeID ?? record.store?.id,
            safariScheme: record.usesSafariWebExtensionScheme == true, pageHost: record.pageHost,
            nativeMessagingErrorCompatibilityVersion: record.nativeMessagingErrorCompatibilityVersion, safari: record.safari != nil)
        access?.apply(to: context)
        candidates[path] = context
        do {
            if let runtimeID = record.safari?.runtimeID ?? record.store?.id { try await waitForDataPurge(runtimeID, checkLifetime: checkLifetime) }
            try await loadContext(context, checkLifetime: checkLifetime)
            if ext.hasBackgroundContent { try await ExtensionBackgroundStartup.load(context, checkLifetime: checkLifetime) }
            try checkLifetime()
            let errors = ExtensionDiagnostics.blockingErrors(context.errors, manifest: manifest)
            guard errors.isEmpty else { throw Failure(ExtensionDiagnostics.describe(errors)) }
            if candidates[path] === context { candidates[path] = nil }
            return context
        } catch {
            if candidates[path] === context { candidates[path] = nil }
            try? unloadContext(context); closePages(for: context); throw error
        }
    }

    func restoreAccepted(_ path: String, enabling: Bool,
                                 review ask: @MainActor (ExtensionConsent.Review) -> Bool = ExtensionConsent.ask) async throws {
        guard !invalidated, profileID != Profile.incognito.id, let record = records[path] else { throw CancellationError() }
        if let metadataFailure { throw Failure(metadataFailure) }
        guard operations[path] == nil, !loaded.contains(where: { $0.path == path }) else { return }
        let token = UUID()
        operations[path] = token
        defer { if operations[path] == token { operations[path] = nil }; prunePins(); rebuild() }
        do {
            try Task.checkCancellation()
            if let safari = record.safari {
                let current = try await safari.resolve()
                try Task.checkCancellation()
                guard !invalidated, operations[path] == token else { throw CancellationError() }
                if current.source.signatureHash != safari.signatureHash {
                    _ = try await loadSafariCandidate(current, path: path, installing: false,
                        enable: enabling, operationToken: token, review: ask)
                    return
                }
            }
            // A record from before Vane provided a permission (`ExtensionAccess.vaneProvided`) does
            // not list it: WebKit never reported it. The accepted manifest does, so it is reviewed
            // here as new support rather than refused later as code that changed.
            var record = record
            if let manifest = try? Self.validate(codeStore.resources(for: record)) {
                record.required = ExtensionAccess(permissions: record.required.permissions.union(ExtensionAccess.vaneProvided(by: manifest)),
                                                  sites: record.required.sites)
            }
            let previous = ExtensionConsent.saved(for: URL(fileURLWithPath: path), profileID: profileID)
            let review = ExtensionConsent.Review(name: record.name, requested: record.required, previous: ExtensionAccess.grandfathered(previous, declared: record.required.permissions),
                installing: false, limitations: record.compatibility,
                newlySupportedCapabilities: record.required.permissions.intersection(Self.integratedCapabilities)
                    .subtracting(record.integratedCapabilities ?? []).subtracting(ExtensionAccess.answeredBeforeReview))
            if review.needsApproval, !ask(review) {
                guard !invalidated, operations[path] == token, !Task.isCancelled else { throw CancellationError() }
                failures[path] = "Access was not approved. Enable the extension when you are ready to review its access."
                return
            }
            guard !invalidated, operations[path] == token else { throw CancellationError() }
            try Task.checkCancellation()
            try ExtensionConsent.save(record.required, for: URL(fileURLWithPath: path), profileID: profileID)
            if enabling {
                let restored = try await context(for: record, path: path) {
                    try Task.checkCancellation()
                    guard !self.invalidated, self.operations[path] == token else { throw CancellationError() }
                }
                guard !invalidated, operations[path] == token, !Task.isCancelled else {
                    try? unloadContext(restored); closePages(for: restored); throw CancellationError()
                }
                // Refresh cached platform limitations on adoption of new Vane support.
                // Persist before exposing the active context; failed writes unload it.
                var revised = record
                revised.integratedCapabilities = record.required.permissions.intersection(Self.integratedCapabilities)
                revised.compatibility = ExtensionDiagnostics.limitations(restored.webExtension.manifest, extension: restored.webExtension)
                var next = records
                next[path] = revised
                do { try codeStore.save(next) }
                catch { try? unloadContext(restored); closePages(for: restored); throw error }
                records = next
                publish(restored, at: path)
                disabled.remove(path)
            }
            failures[path] = nil
            saveManagement()
            startPolling()
            SiteChanges.shared.bump()
        } catch {
            if operations[path] == token, !invalidated { failures[path] = error.localizedDescription + "\nChoose Retry or " + (record.safari == nil ? "Update from Folder" : "Update from App") + ". Your saved identity and settings are retained." }
            throw error
        }
    }

    func chooseStoreInstallNow() {
        guard profileID != Profile.incognito.id, !invalidated else { return }
        let alert = StyledAlert()
        alert.symbol = "puzzlepiece.extension"
        alert.messageText = "Add a Chrome extension"
        alert.informativeText = "Paste its Chrome Web Store link or extension ID. Vane verifies the download, then asks you to review its access. Compatibility depends on the APIs available in WebKit and Vane."
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 28))
        input.placeholderString = "Chrome Web Store link or extension ID"
        input.setAccessibilityLabel("Chrome Web Store link or extension ID")
        if let clipboard = NSPasteboard.general.string(forType: .string), (try? ChromeWebStore(input: clipboard)) != nil {
            input.stringValue = clipboard.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        alert.accessoryView = input
        alert.addButton(withTitle: "Review Extension")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let source = try ChromeWebStore(input: input.stringValue)
            Task {
                do { _ = try await installStore(source) }
                catch is CancellationError { }
                catch { warn("Could not install that extension.", error.localizedDescription) }
            }
        } catch { warn("Check the extension link", error.localizedDescription) }
    }

    func runInstallPanel(updating path: String? = nil) {
        guard profileID != Profile.incognito.id else { ExtensionHooks.showManagement(self); return }
        let generations = installationGenerations()
        let expectedSource = path.flatMap { records[$0]?.safari }
        let operationToken: UUID?
        if let path {
            guard folders[path] != nil, operations[path] == nil else { return }
            operationToken = UUID()
            operations[path] = operationToken
        } else { operationToken = nil }
        var transferred = false
        defer {
            if !transferred, let path, let operationToken, operations[path] == operationToken {
                operations[path] = nil; rebuild()
            }
        }
        let panel = NSOpenPanel()
        panel.title = path == nil ? "Install Extension" : "Update Extension from App"
        panel.message = path == nil ? "Choose an unpacked extension folder containing manifest.json, or an installed app containing Safari web extensions." : "Choose the installed app containing this Safari extension. Its verified identity must match the saved installation."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        transferred = true
        Task {
            defer {
                if let path, let operationToken, operations[path] == operationToken { operations[path] = nil; rebuild() }
            }
            @MainActor func checkLifetime(_ key: String) throws {
                try Task.checkCancellation()
                guard !invalidated, installationGenerations()[key] == generations[key] else { throw CancellationError() }
                if let operationToken, operations[key] != operationToken { throw CancellationError() }
            }
            do {
                if ["app", "appex"].contains(folder.pathExtension.lowercased()) {
                    var candidates = try await Task.detached(priority: .utility) { try SafariExtensionSource.candidates(in: folder) }.value
                    if let path {
                        try checkLifetime(path)
                        candidates = candidates.filter { candidate in
                            candidate.source.key == path && (expectedSource.map { $0.matches(candidate.source) } ?? true)
                        }
                        guard !candidates.isEmpty else { throw Failure("That app does not contain the saved Safari extension with the same verified signing identity.") }
                    }
                    let candidate: SafariExtensionSource.Candidate
                    if candidates.count == 1 { candidate = candidates[0] }
                    else {
                        let alert = StyledAlert(); alert.messageText = "Choose a Safari extension"
                        alert.symbol = "puzzlepiece.extension"
                        alert.width = 420
                        let choice = StyledAlertPicker.Selection()
                        alert.accessory = AnyView(StyledAlertPicker(
                            rows: candidates.map { .init(title: $0.source.extensionBundleID) }, selection: choice))
                        alert.addButton(withTitle: "Review Extension"); alert.addButton(withTitle: "Cancel")
                        guard alert.runModal() == .alertFirstButtonReturn else { return }
                        candidate = candidates[choice.index]
                    }
                    let key = candidate.source.key
                    try checkLifetime(key)
                    _ = try await loadSafariCandidate(candidate, path: key, installing: folders[key] == nil,
                        enable: !disabled.contains(key), operationToken: operationToken)
                } else {
                    guard path == nil else { throw Failure("Choose the original signed app to update this Safari extension.") }
                    try await install(folder: folder)
                }
            }
            catch is CancellationError { }
            catch { warn("Could not install that extension.", error.localizedDescription) }
        }
    }

    func warn(_ title: String, _ detail: String) {
        let a = StyledAlert()
        a.symbol = "puzzlepiece.extension"
        a.messageText = title
        a.informativeText = detail
        a.runModal()
    }

    /// Deny first, so it is the default button: Return never grants access.
    static func accessAlert(_ name: String?, _ what: [String]) -> StyledAlert {
        let a = StyledAlert()
        a.symbol = "puzzlepiece.extension"
        a.messageText = "“\(name ?? "An extension")” wants more access."
        a.informativeText = "Allowed access lasts until the extension is reloaded, disabled, or Vane quits. Manage Extensions can revoke additional access."
        a.accessory = AnyView(ExtensionReviewList(warning: nil, sections: [
            ExtensionReviewSection(title: "Requested access", rows: accessRows(what))]))
        a.accessoryText = what.sorted().joined(separator: "\n")
        a.addButton(withTitle: "Deny")
        SitePermissionPrompt.hold(a.addButton(withTitle: "Allow"))
        return a
    }

    /// The runtime request's permissions, URLs and match patterns as review rows.
    static func accessRows(_ what: [String]) -> [ExtensionReviewRow] {
        what.sorted().map { item in
            if item == "<all_urls>" || item == "*://*/*" {
                ExtensionReviewRow(symbol: "globe", title: "All websites", detail: item)
            } else if item.contains("://") {
                ExtensionReviewRow(symbol: "link", title: item)
            } else { ExtensionAccess.row(item) }
        }
    }

    /// Export only structured, allowlisted metadata. In-app errors/access can contain
    /// URLs, paths and third-party strings; none of those are copied into this report.
    package func diagnostic(for entry: Entry) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        func version(_ value: String?) -> String {
            guard let value, value.count <= 64,
                  value.range(of: #"^[0-9]+([._+\-][A-Za-z0-9]+)*$"#, options: .regularExpression) != nil else { return "Unavailable" }
            return value
        }
        var sections = ["Vane extension diagnostics",
            "Vane: " + version(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String),
            "macOS: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Extension version: " + version(entry.version),
            "Code: " + (entry.managed ? "Managed accepted copy" : "Legacy source folder"),
            "State: " + (entry.busy ? "Checking" : entry.enabled ? "Enabled" : disabled.contains(entry.path) ? "Disabled" : "Inactive"),
            "Needs attention: " + (entry.failure == nil ? "No" : "Yes")]
        if let identity = records[entry.path]?.identity ?? contextIdentifiers[entry.path], let uuid = UUID(uuidString: identity) {
            sections.append("Installation identity: " + uuid.uuidString.lowercased())
        }
        let known: Set<String> = ["activeTab", "alarms", "clipboardWrite", "contextMenus", "menus", "cookies",
            "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback", "nativeMessaging",
            "scripting", "storage", "tabs", "unlimitedStorage", "webNavigation", "webRequest"]
        if let required = entry.requiredAccess {
            let names = required.permissions.intersection(known).sorted()
            sections.append("Required capabilities: " + (names.isEmpty ? "None recognized" : names.joined(separator: ", ")))
        }
        if let context = entry.context {
            sections.append("Manifest version: " + String(Int(context.webExtension.manifestVersion)))
            let errorCodes = context.errors.map { error in
                let value = error as NSError
                let domain = value.domain == WKWebExtension.errorDomain ? "WebKit extension"
                    : value.domain == WKWebExtensionContext.errorDomain ? "WebKit context"
                    : value.domain == NSCocoaErrorDomain ? "Cocoa" : "Other"
                return domain + ":" + String(value.code)
            }
            if !errorCodes.isEmpty { sections.append("Error codes: " + errorCodes.joined(separator: ", ")) }
        }
        sections.append("Compatibility limitations: " + (entry.compatibility.isEmpty ? "None identified from the manifest" : "Present; inspect in manager"))
        sections.append(entry.nativeMessagingErrorCompatibilityEnabled
            ? "Native messaging: Error-only mode enabled. Desktop apps remain blocked."
            : "Native messaging: desktop apps are blocked. Error-only mode is disabled.")
        sections.append("Source paths, website targets, error messages, credentials, browsing content and extension storage are excluded.")
        return sections.joined(separator: "\n")
    }
}

extension ExtensionHost {
    // WebKit counts enabled lists before compilation. On a first install its
    // persistent context writes LastLoadedDeclarativeNetRequestHash on the main
    // thread immediately before attaching the compiled list. No public completion
    // callback exists. Only observe a recognized layout; never modify WebKit data.
    static func initialRuleState(controller: WKWebExtensionController, context: WKWebExtensionContext) -> URL? {
        let config = controller.configuration
        guard config.isPersistent else { return nil }
        let profile = config.identifier?.uuidString ?? "Default"
        let library = URL.libraryDirectory.appendingPathComponent("WebKit")
        let app = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        for root in [library, library.appendingPathComponent(app)] {
            let state = root.appendingPathComponent("WebExtensions").appendingPathComponent(profile)
                .appendingPathComponent(context.uniqueIdentifier).appendingPathComponent("State.plist")
            if FileManager.default.fileExists(atPath: state.deletingLastPathComponent().path) { return state }
        }
        return nil
    }

    // Key by context, not store ID: simultaneous installs in different profiles
    // must not hold one another open. The install's defer retires the counter.
    static var installingRules: [ObjectIdentifier: Int] = [:]

    static func compiledRuleHash(_ state: URL) -> String? {
        guard let data = try? Data(contentsOf: state),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let hash = plist["LastLoadedDeclarativeNetRequestHash"] as? String, !hash.isEmpty else { return nil }
        return hash
    }

    // A best-effort wait: the hash is private WebKit state and an extension can leave a
    // rules.begin unbalanced, so a timeout finishes the install rather than failing it.
    static let initialRulesTimeout: Duration = .seconds(30)

    /// false when the deadline passed before the rules were seen to settle.
    static func waitForInitialRules(_ state: URL?, timeout: Duration = initialRulesTimeout,
                                    pending: () -> Bool = { false }, check: () throws -> Void) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        var observed: String?
        while true {
            try Task.checkCancellation()
            try check()
            // An update can immediately schedule another. Require two idle samples
            // of the same compilation, not a fixed delay after background startup.
            // On unknown storage layouts we can only observe worker updates.
            let current = pending() ? nil : (state.map { compiledRuleHash($0) } ?? "unobservable")
            if let current, observed == current { return true }
            observed = current
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(150))
        }
    }
}
