import AppKit
import ExtensionResourceBridge
import Combine
import Darwin
import SwiftUI
import WebKit
import NaturalLanguage
import VaneCore

// MARK: - Wiring (read this before touching Engine.swift)
//
// A WKWebView only participates in the extension system if the *configuration it was
// created with* names the controller. There is no way to attach one afterwards, so this
// has to happen inside `Tab.configuration(isPrivate:)`:
//
//     cfg.webExtensionController = ExtensionHost.host(for: profileID).controller
//
// One line, and it must run before `WKWebView(frame:configuration:)`. There is one host per
// *profile*, so an extension loaded in one profile never sees another profile's tabs.
// Incognito has an empty, non-persistent controller of its own, plus a non-persistent
// website data store and a fresh WKUserContentController per Tab.
//
// Menu, Settings, and the command palette present ExtensionManagement for a profile.

/// Host for Apple's WebExtension API. Owns the one controller, the loaded contexts, and
/// the adapters that let an extension see Vane's tabs and windows.
///
/// ponytail: one controller per profile, not per window — WKWebExtension is modelled that
/// way (windows are things the controller asks *you* about). Profiles are exactly the level
/// where a separate persistent store identifier is warranted. Incognito's host uses
/// `.nonPersistent()` and loads none of the saved profiles' extensions.
@MainActor package final class ExtensionHost: NSObject, ObservableObject {
    /// The active profile's host. One host — one controller, one extension set, one set of
    /// background pages — per profile, so an extension in one profile cannot see another
    /// profile's tabs or storage.
    package static var shared: ExtensionHost { host(for: ProfileManager.shared.active.id) }

    private static var hosts: [UUID: ExtensionHost] = [:]
    private var iCloudStorageLeases: [String: [ICloudExtensionStorageLease]] = [:]

    /// Inspect existing active, locally approved owners only. Sync never constructs a
    /// host, enables an installation, or copies a runtime permission onto this Mac.
    package static func existingICloudStorageLease(for installation: ICloudExtensionInstallation) throws -> ICloudExtensionStorageLease? {
        try ICloudApplyContext.check()
        let ns = installation.namespace
        try ns.validate()
        guard ProfileManager.shared.profiles.contains(where: { $0.id == ns.profileID }),
              let host = hosts[ns.profileID], !host.invalidated, host.metadataFailure == nil,
              let entry = host.records.first(where: {
                  $0.value.identity.lowercased() == installation.installationID.lowercased()
                      && ICloudExtensionIdentity.portableID($0.value, profile: ns.profileID) == ns.extensionID
              }), !host.disabled.contains(entry.key), host.operations[entry.key] == nil, host.restoring[entry.key] == nil,
              let context = host.loaded.first(where: { $0.path == entry.key })?.context,
              context.isLoaded, context.webExtensionController === host.controller,
              context.hasPermission(WKWebExtension.Permission(rawValue: "storage")),
              ExtensionConsent.saved(for: URL(fileURLWithPath: entry.key), profileID: ns.profileID) == entry.value.required else { return nil }
        let generation = host.installationGenerations()[entry.key]
        let runtimeID = context.uniqueIdentifier, origin = context.baseURL
        let lease = ICloudExtensionStorageLease(namespace: ns, installationID: installation.installationID,
            context: context, check: { [weak host, weak context] in
                guard let host, let context, !host.invalidated, host.metadataFailure == nil,
                      ProfileManager.shared.profiles.contains(where: { $0.id == ns.profileID }),
                      host.installationGenerations()[entry.key] == generation,
                      host.operations[entry.key] == nil, host.restoring[entry.key] == nil,
                      !host.disabled.contains(entry.key),
                      host.loaded.first(where: { $0.path == entry.key })?.context === context,
                      context.webExtensionController === host.controller,
                      context.uniqueIdentifier == runtimeID, context.baseURL == origin,
                      ExtensionConsent.saved(for: URL(fileURLWithPath: entry.key), profileID: ns.profileID) == entry.value.required else {
                    throw CancellationError()
                }
            })
        host.iCloudStorageLeases[entry.key, default: []].removeAll(where: \.isRevoked)
        host.iCloudStorageLeases[entry.key, default: []].append(lease)
        return lease
    }

    private func revokeICloudStorageLeases(_ path: String? = nil) {
        let paths = path.map { [$0] } ?? Array(iCloudStorageLeases.keys)
        for key in paths {
            let leases = iCloudStorageLeases.removeValue(forKey: key) ?? []
            for lease in leases { lease.revoke() }
        }
        SyncHooks.requestSync()
    }

    package struct DataPurgeKey: Hashable {
        let profileID: UUID
        let runtimeID: String
        package init(profileID: UUID, runtimeID: String) { self.profileID = profileID; self.runtimeID = runtimeID }
    }
    package struct DataPurge {
        package let token: UUID
        package let task: Task<Void, Never>
        package init(token: UUID, task: Task<Void, Never>) { self.token = token; self.task = task }
    }
    // A WebKit deletion already submitted cannot be cancelled. Keep it visible across
    // host replacement so no successor loads that identity before deletion finishes.
    package static var dataPurges: [DataPurgeKey: DataPurge] = [:]

    /// The host a window has already started, without starting one.
    package static func running(for profileID: UUID) -> ExtensionHost? { hosts[profileID] }

    package static func host(for profileID: UUID) -> ExtensionHost {
        if let hit = hosts[profileID] { return hit }
        let fresh = ExtensionHost(profileID: profileID)
        hosts[profileID] = fresh
        return fresh
    }

    /// Unload everything and forget the host. Called when a profile is deleted.
    package static func forget(_ profileID: UUID) {
        guard let host = hosts[profileID] else { return }
        host.invalidated = true
        for bridge in host.filterBridges.values { bridge.invalidate() }
        host.filterBridges.removeAll()
        host.backgroundViews.removeAllObjects()
        host.revokeICloudStorageLeases()
        host.nativeMessagingDenial.cancelAll()
        host.workerIdentityUpdate?.cancel()
        host.storeUpdateTimer?.invalidate()
        ExtensionHooks.closeManagement(profileID)
        for task in host.restoring.values { task.cancel() }
        host.restoring.removeAll()
        host.operations.removeAll()
        for context in host.installed + Array(host.candidates.values) {
            host.closePages(for: context)
            try? host.unloadContext(context)
        }
        host.candidates.removeAll()
        host.icons.removeAll()
        host.anchors.removeAll()
        host.loaded.removeAll()
        SiteChanges.shared.bump()
        hosts[profileID] = nil
    }

    /// Cloud transfers publish only inactive revisions. Existing hosts stop the old
    /// runtime before any accepted bytes or approval metadata can change.
    package static func prepareICloudImport(profileID: UUID, identity: String) throws {
        guard profileID != Profile.incognito.id, let host = hosts[profileID] else { return }
        guard let entry = host.records.first(where: { $0.value.identity.lowercased() == identity.lowercased() }) else { return }
        host.cancelOperation(entry.key)
        try host.deactivate(entry.key)
        host.disabled.insert(entry.key)
        host.saveManagement()
    }

    /// Update recovery metadata only after committing the inactive package index.
    /// A leftover identifier alone would recreate the old installation on startup.
    package static func retireICloudPath(_ old: String, replacingWith path: String?, identity: String,
                                         profile: UUID, defaults: UserDefaults) {
        let idsKey = ProfileManager.defaultsKey(identifiersKey, profile)
        var ids = defaults.dictionary(forKey: idsKey) as? [String: String] ?? [:]
        if ids.removeValue(forKey: old) != nil {
            if let path { ids[path] = identity }
            defaults.set(ids, forKey: idsKey)
        }
        let labelsKey = ProfileManager.defaultsKey(namesKey, profile)
        var names = defaults.dictionary(forKey: labelsKey) ?? [:]
        names.removeValue(forKey: old)
        defaults.set(names, forKey: labelsKey)
        let deniedKey = ProfileManager.defaultsKey(deniedSitesKey, profile)
        var denied = defaults.dictionary(forKey: deniedKey) ?? [:]
        if let sites = denied.removeValue(forKey: old) {
            if let path { denied[path] = sites }
            defaults.set(denied, forKey: deniedKey)
        }
        if path == nil {
            let key = ProfileManager.defaultsKey(schemeIDsKey, profile)
            let hosts = defaults.stringArray(forKey: key) ?? []
            defaults.set(hosts.filter { $0 != identity && !$0.hasPrefix(identity + ".") }, forKey: key)
        }
    }

    /// Do not create a host here: import must never start an extension or initialize
    /// WebKit for an otherwise unopened profile. Normal startup observes disabled keys.
    package static func reloadICloudInstallations(profileID: UUID) throws {
        guard profileID != Profile.incognito.id, let host = hosts[profileID] else { return }
        let updated = try host.codeStore.records()
        for (path, _) in host.records where updated[path] == nil {
            host.folders[path] = nil; host.failures[path] = nil
        }
        host.records = updated
        for (path, record) in updated { host.folders[path] = record.name }
        host.disabled = Set(UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(Self.disabledKey, profileID)) ?? [])
        host.metadataFailure = nil
        host.saveManagement()
        rebuild()
        SiteChanges.shared.bump()
    }

    /// Normal launches retain the controller identifiers shipped before data-directory
    /// isolation. A VANE_DATA_DIR launch gets the same stable, directory-scoped identity as
    /// its website data store, so extension storage and background pages cannot cross into
    /// the installed app even for the fixed default profile.
    package nonisolated static func controllerIdentifier(for profileID: UUID, dataDirectory: String?) -> UUID? {
        ProfileManager.dataStoreIdentifier(for: profileID, dataDirectory: dataDirectory)
    }

    package let profileID: UUID
    package let controller: WKWebExtensionController
    /// Shared by every extension page (WebKit copies the configuration, not this controller).
    private let pageScripts: WKUserContentController
    private var safariHosts: Set<String> = []
    private var safariFlag: WKUserScript?
    package let userAgent = ExtensionUserAgent()
    private let backgroundViews = NSMapTable<WKWebExtensionContext, WKWebView>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private var filterBridges: [ObjectIdentifier: ExtensionFilterBridge] = [:]
    /// The static filter bridge's state, for the Extensions page.
    package func filterStatus(of context: WKWebExtensionContext) -> String? { filterBridges[ObjectIdentifier(context)]?.status }

    #if DEBUG
    // DEBUG assertions inspect only an already-created background page.
    var backgroundCreationObserver: ((WKWebView, WKWebExtensionContext) -> Void)?
    // Test-only suspension after genuine signed discovery, before adoption.
    package var safariDiscoveryDidVerify: (() async -> Void)?
    #endif

    static func applyUserAgent() {
        for host in hosts.values { host.userAgent.apply(); host.scheduleWorkerIdentityUpdate() }
    }

    /// Folder path alongside the context, because WKWebExtension does not report the
    /// resource base URL it was built from and uninstall has to erase the stored path.
    @Published package private(set) var loaded: [(path: String, context: WKWebExtensionContext)] = []

    package var installed: [WKWebExtensionContext] { loaded.map(\.context) }

    package static func ownsPage(_ url: URL, context: WKWebExtensionContext) -> Bool {
        let base = context.baseURL
        return url.scheme == base.scheme && url.host == base.host && url.port == base.port
            && url.user == nil && url.password == nil
    }

    /// The running extension `url` is a page of.
    package func owner(of url: URL?) -> WKWebExtensionContext? {
        guard let url, !["http", "https"].contains(url.scheme) else { return nil }
        return installed.first { Self.ownsPage(url, context: $0) }
    }

    /// Whether `web` was made from `context`: its pages load there, and in the windows they open.
    package static func isMade(_ web: WKWebView, from context: WKWebExtensionContext) -> Bool {
        let base = "_requiredWebExtensionBaseURL", configuration = web.configuration
        guard configuration.responds(to: NSSelectorFromString(base)) else { return false }
        return (configuration.value(forKey: base) as? URL)?.host == context.baseURL.host
    }

    /// An installed extension that is not running: turned off, or waiting on a fix.
    package struct Inactive: Identifiable {
        package let path: String
        package let name: String
        package let icon: NSImage?
        package let needsAttention: Bool
        package let busy: Bool
        package var id: String { path }
    }

    /// `entries` minus the expensive part — no manifests read, no files checked — so a
    /// popover can draw it on every redraw.
    package var inactive: [Inactive] {
        let running = Set(loaded.map(\.path))
        return folders.keys.filter { !running.contains($0) }
            .sorted { (folders[$0] ?? "").localizedStandardCompare(folders[$1] ?? "") == .orderedAscending }
            .map { path in
                Inactive(path: path, name: records[path]?.name ?? folders[path] ?? URL(fileURLWithPath: path).lastPathComponent,
                         icon: metadataIcons[path], needsAttention: failures[path] != nil,
                         busy: operations[path] != nil || restoring[path] != nil)
            }
    }

    /// Turning one on from outside the Extensions window, which says so when it fails.
    package func enable(path: String) async { await ExtensionHooks.enablePath(self, path) }

    /// Removal from outside the Extensions window, which says so when it fails.
    package func remove(path: String) { ExtensionHooks.removePath(self, path) }
    /// The icon of the extension whose base URL's host is `owner`: what its folders wear.
    func icon(owner: String) -> NSImage? {
        loaded.first { $0.context.baseURL.host == owner }?.context.webExtension.icon(for: CGSize(width: 16, height: 16))
    }

    @Published package var folders: [String: String] = [:]
    @Published package var failures: [String: String] = [:]
    @Published package var operations: [String: UUID] = [:] {
        didSet { if operations.count < oldValue.count { ExtensionHooks.settled(self) } }
    }
    @Published package var disabled: Set<String> = []
    package var candidates: [String: WKWebExtensionContext] = [:]
    package var limitations: [String: [String]] = [:]
    package let codeStore: ExtensionCodeStore
    package let nativeMessagingDenial = ExtensionNativeMessagingDenial()
    package var workerIdentityUpdate: Task<Void, Never>?
    package var records: [String: ExtensionCodeStore.Record] = [:]
    package var acceptedManifests: [String: (revision: String, manifest: [String: Any])] = [:]
    package var metadataFailure: String?
    package var metadataIcons: [String: NSImage] = [:]
    /// A running extension's own 40pt icon, kept per context: `icon(for:)` decodes a new
    /// image on every call, which made every `entries` differ from the last.
    package struct ContextIcon {
        package weak var context: WKWebExtensionContext?; package let icon: NSImage?
        package init(context: WKWebExtensionContext?, icon: NSImage?) { self.context = context; self.icon = icon }
    }
    package var contextIcons: [String: ContextIcon] = [:]

    package struct LegacyMetadata {
        package var version: String
        package var summary: String
        package var optional: ExtensionAccess
    }
    package var legacyMetadata: [String: LegacyMetadata] = [:]
    private var metadataObservations = Set<AnyCancellable>()

    package var isBusy: Bool { !operations.isEmpty || !restoring.isEmpty }

    package struct InstallationGeneration: Equatable {
        let identity: String?
        let revision: String?
        let contextID: String?
        let disabled: Bool
        let nativeMessagingErrorCompatibilityVersion: Int?
    }

    /// Discovery initially has no trusted extension key. Once verification supplies
    /// one, compare its installation against this snapshot before adopting anything.
    package func installationGenerations() -> [String: InstallationGeneration] {
        let identities = contextIdentifiers
        return Dictionary(uniqueKeysWithValues: folders.keys.map { path in
            (path, InstallationGeneration(identity: records[path]?.identity, revision: records[path]?.revision,
                contextID: identities[path], disabled: disabled.contains(path),
                nativeMessagingErrorCompatibilityVersion: records[path]?.nativeMessagingErrorCompatibilityVersion))
        })
    }

    private init(profileID: UUID) {
        self.profileID = profileID
        self.codeStore = ExtensionCodeStore(profileID: profileID)
        // Existing controller identities and context origins remain unchanged.
        let configuration = profileID == Profile.incognito.id
            ? WKWebExtensionController.Configuration.nonPersistent()
            : Self.controllerIdentifier(for: profileID, dataDirectory: Store.overrideDirectory)
                .map(WKWebExtensionController.Configuration.init(identifier:))
                ?? WKWebExtensionController.Configuration.default()
        configuration.defaultWebsiteDataStore = ProfileManager.dataStore(for: profileID)
        if profileID != Profile.incognito.id { ExtensionHooks.restoreSettings(profileID) }
        let webConfiguration: WKWebViewConfiguration = configuration.webViewConfiguration
        // Older WebKit keeps the page seed separate from the controller's cookie/API
        // store. Bind both to this profile before WebKit copies the configuration.
        webConfiguration.websiteDataStore = configuration.defaultWebsiteDataStore
        WebKitStartup.configureExtensionPages(webConfiguration)
        // MV2 compatibility, `identity`, `debugger` and `tabGroups` (ahead of the stand-ins,
        // which leave a namespace that is already there alone), then the stand-ins.
        ExtensionHooks.configure(webConfiguration)
        pageScripts = webConfiguration.userContentController
        ExtensionSidePanelAPI.configure(webConfiguration)
        userAgent.configure(webConfiguration)
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        _ = Self.watchesPageGestures
        ExtensionHooks.adoptDelegate(self)
        for name in [WKWebExtensionContext.errorsDidUpdateNotification,
                     WKWebExtensionContext.permissionsWereGrantedNotification,
                     WKWebExtensionContext.permissionsWereDeniedNotification,
                     WKWebExtensionContext.grantedPermissionsWereRemovedNotification,
                     WKWebExtensionContext.deniedPermissionsWereRemovedNotification,
                     WKWebExtensionContext.permissionMatchPatternsWereGrantedNotification,
                     WKWebExtensionContext.permissionMatchPatternsWereDeniedNotification,
                     WKWebExtensionContext.grantedPermissionMatchPatternsWereRemovedNotification,
                     WKWebExtensionContext.deniedPermissionMatchPatternsWereRemovedNotification] {
            NotificationCenter.default.publisher(for: name).receive(on: RunLoop.main)
                .sink { [weak self] note in
                    guard let self, let context = note.object as? WKWebExtensionContext,
                          self.installed.contains(where: { $0 === context }) else { return }
                    self.saveDeniedSites(of: context)
                    self.filterBridges[ObjectIdentifier(context)]?.permissionsChanged()
                    // User scripts run only where the extension may: the granted sites changed.
                    self.userScripts.apply()
                    self.objectWillChange.send()
                }.store(in: &metadataObservations)
        }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.listedSources.removeAll() } }
            .store(in: &metadataObservations)
        guard profileID != Profile.incognito.id else { return }
        do {
            records = try codeStore.records()
            try? codeStore.sweepUnreferencedRevisions(keeping: Set(records.values.map { $0.revision.lowercased() }))
        }
        catch { metadataFailure = "Saved extension metadata could not be read. Choose Update from Store, Update from Folder or Update from App to review and repair each installation. Existing code files and settings are retained. " + error.localizedDescription }
        folders = UserDefaults.vane.dictionary(forKey: ProfileManager.defaultsKey(Self.namesKey, profileID)) as? [String: String] ?? [:]
        disabled = Set(UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(Self.disabledKey, profileID)) ?? [])
        for (path, record) in records { folders[path] = record.name }
        for choice in ScopedPaths.savedChoices(myKey) {
            let old = contextBookmarks.first(where: { $0.value == choice.data })?.key ?? choice.originalPath
            if let old, folders[old] != nil || contextIdentifiers[old] != nil {
                var bookmarks = contextBookmarks
                bookmarks[old] = choice.data
                contextBookmarks = bookmarks
            }
            if let old, records[old] == nil, let folder = choice.url,
               folder.resolvingSymlinksInPath().path != old,
               folders[old] != nil || contextIdentifiers[old] != nil {
                do { try relocate(old, to: folder, bookmark: choice.data) }
                catch { failures[old] = error.localizedDescription }
            }
        }
        for folder in ScopedPaths.urls(myKey, preservingUnavailable: true) {
            let path = folder.resolvingSymlinksInPath().path
            // Managed installations retain their original key when a source bookmark moves.
            if records.values.contains(where: { $0.sourcePath == path }) || contextBookmarks.contains(where: { key, data in
                records[key] != nil && ScopedPaths.savedChoices(myKey).contains { $0.data == data && $0.url?.resolvingSymlinksInPath().path == path }
            }) { continue }
            if folders[path] == nil { folders[path] = folder.lastPathComponent }
        }
        for path in contextIdentifiers.keys where folders[path] == nil { folders[path] = URL(fileURLWithPath: path).lastPathComponent }
        for path in Array(folders.keys) {
            if let metadataFailure { failures[path] = metadataFailure; continue }
            if let record = records[path] { cacheIcon(for: path, in: codeStore.resources(for: record)) }
            else if let manifest = try? Self.validate(sourceFolder(for: path)) {
                func optional(_ key: String) -> [String] { manifest[key] as? [String] ?? [] }
                let declarations = optional("optional_permissions")
                legacyMetadata[path] = LegacyMetadata(version: manifest["version"] as? String ?? "Unknown",
                    summary: manifest["description"] as? String ?? "",
                    optional: ExtensionAccess(permissions: Set(declarations.filter { !$0.contains("://") && $0 != "<all_urls>" }),
                        sites: Set(declarations.filter { $0.contains("://") || $0 == "<all_urls>" } + optional("optional_host_permissions"))))
                cacheIcon(for: path, in: sourceFolder(for: path))
            }
            if !disabled.contains(path), failures[path] == nil { ExtensionHooks.begin(self, path) }
        }
        ExtensionHooks.scheduleStoreUpdates(self)
    }

    package func sourceFolder(for path: String) -> URL {
        if let source = records[path]?.safari { return URL(fileURLWithPath: source.appPath, isDirectory: true) }
        if let bookmark = contextBookmarks[path],
           let resolved = ScopedPaths.bookmarkedURL(bookmark) {
            return resolved.resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: records[path]?.sourcePath ?? path, isDirectory: true)
    }

    /// `entries` is read on every host change the Extensions page hears of, and resolving a
    /// bookmark is file I/O for each extension, most of what that read cost. Where one led
    /// is kept until the app is next activated (a folder is moved in another app), the
    /// saved bookmark changes, or nothing is there any more.
    package var listedSources: [String: (bookmark: Data, url: URL)] = [:]

    private func cacheIcon(for path: String, in folder: URL) {
        guard let manifest = try? Self.validate(folder), let icons = manifest["icons"] as? [String: String] else { return }
        let choices = icons.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }
        guard let icon = (choices.first { (Int($0.key) ?? 0) >= 40 } ?? choices.last)?.value else { return }
        let url = folder.appendingPathComponent(icon).standardizedFileURL
        guard url.path.hasPrefix(folder.standardizedFileURL.path + "/") else { return }
        metadataIcons[path] = NSImage(contentsOf: url)
    }

    // MARK: Install / remove

    package struct Failure: LocalizedError {
        package let errorDescription: String?
        package init(_ m: String) { errorDescription = m }
    }

    package var storeUpdateTimer: Timer?
    package var storeCheckDates: [String: Date] = [:]

    package var myKey: String { Self.key(for: profileID) }

    package func cancelOperation(_ path: String) {
        operations[path] = nil
        restoring[path]?.cancel()
        restoring[path] = nil
    }

    /// The runtime IDs unloaded since launch: open pages still hold their old `browser`
    /// (`releasePages`).
    package var retiredIDs: Set<String> = []

    /// Extensions the user refused sites in `requestSites`, since launch.
    package var refusedSites: Set<ObjectIdentifier> = []

    /// What an extension is asking for right now, and the one dialog that asks it.
    package var asking: [ObjectIdentifier: (what: [String], answer: Task<Bool, Never>)] = [:]

    package func unloadContext(_ context: WKWebExtensionContext) throws {
        if context.isLoaded { retiredIDs.insert(context.uniqueIdentifier) }
        if let path = loaded.first(where: { $0.context === context })?.path { revokeICloudStorageLeases(path) }
        nativeMessagingDenial.cancel(contextID: ObjectIdentifier(context))
        ExtensionNotifications.forget(owner: notificationOwner(context))
        // Its web sockets close, its settings give way to the user's; its keep-awake and speech end.
        ExtensionHooks.unloaded(self, context)
        try controller.unload(context)
        filterBridges.removeValue(forKey: ObjectIdentifier(context))?.invalidate()
        backgroundViews.removeObject(forKey: context)
    }

    package func deactivate(_ path: String) throws {
        revokeICloudStorageLeases(path)
        if let context = candidates[path] {
            if context.isLoaded { try unloadContext(context) }
            closePages(for: context)
            candidates[path] = nil
        }
        guard let context = loaded.first(where: { $0.path == path })?.context else { return }
        try unloadContext(context)
        closePages(for: context)
        forget(context, tab: nil)
        loaded.removeAll { $0.path == path }
        userScripts.apply()
        SiteChanges.shared.bump()
    }

    package func saveManagement() {
        UserDefaults.vane.set(folders, forKey: ProfileManager.defaultsKey(Self.namesKey, profileID))
        UserDefaults.vane.set(disabled.sorted(), forKey: ProfileManager.defaultsKey(Self.disabledKey, profileID))
    }

    /// Match patterns, by installation. Setting an installation's to `[]` forgets it.
    package var deniedSites: [String: [String]] {
        get { UserDefaults.vane.dictionary(forKey: ProfileManager.defaultsKey(Self.deniedSitesKey, profileID)) as? [String: [String]] ?? [:] }
        set { UserDefaults.vane.set(newValue.filter { !$0.value.isEmpty }, forKey: ProfileManager.defaultsKey(Self.deniedSitesKey, profileID)) }
    }

    private func saveDeniedSites(of context: WKWebExtensionContext) {
        guard profileID != Profile.incognito.id, let path = loaded.first(where: { $0.context === context })?.path else { return }
        // One with an end date is WebKit's own, for a request it won't repeat for a while.
        let sites = context.deniedPermissionMatchPatterns.filter { $0.value == .distantFuture }.map(\.key.string).sorted()
        if deniedSites[path, default: []] != sites { deniedSites[path] = sites }
    }

    package var invalidated = false
    package var restoring: [String: Task<Void, Never>] = [:] {
        didSet { if restoring.count < oldValue.count { ExtensionHooks.settled(self) } }
    }

    /// Profile deletion: `storage.local`/`.sync` live in the controller's own store, which
    /// neither the code store nor website data removal reaches.
    package static func removePersistentData(for profileID: UUID) async {
        guard profileID != Profile.incognito.id else { return }
        let controller = hosts[profileID]?.controller ?? WKWebExtensionController(configuration:
            controllerIdentifier(for: profileID, dataDirectory: Store.overrideDirectory)
                .map(WKWebExtensionController.Configuration.init(identifier:)) ?? .default())
        // Stop installs and unload contexts first, so nothing writes after enumeration.
        forget(profileID)
        let records = await controller.dataRecords(ofTypes: persistentExtensionDataTypes)
        await controller.removeData(ofTypes: persistentExtensionDataTypes, from: records)
        removeStorageFolder(of: controller)
    }

    /// The folder WebKit keeps for one unloaded extension, or for all of a controller's. Beside
    /// the storage its API erases, it holds the blocking rules and page scripts the extension
    /// registered by itself, which would be back, and at work, once it is installed again.
    package static func removeStorageFolder(of controller: WKWebExtensionController, runtimeID: String? = nil) {
        guard let folder = storageFolder(of: controller, runtimeID: runtimeID) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Where that folder is, there or not: WebKit makes an extension's when it first runs. Nil when it does not say.
    package static func storageFolder(of controller: WKWebExtensionController, runtimeID: String? = nil) -> URL? {
        let configuration = controller.configuration, key = "_storageDirectoryPath"
        guard configuration.isPersistent, configuration.responds(to: Selector((key))),
              let path = configuration.value(forKey: key) as? String, !path.isEmpty else { return nil }
        var folder = URL(fileURLWithPath: path, isDirectory: true)
        if let runtimeID {
            guard !runtimeID.isEmpty, !runtimeID.hasPrefix("."), !runtimeID.contains("/") else { return nil }
            folder.appendPathComponent(runtimeID, isDirectory: true)
        }
        return folder
    }

    // Session storage belongs to the old context in memory. WebKit cannot query
    // or delete it after unload; a fresh context receives a fresh session store.
    // Only local/synchronized storage survives a removed Safari installation.
    package static let persistentExtensionDataTypes: Set<WKWebExtension.DataType> = [.local, .synchronized]

    package func publish(_ context: WKWebExtensionContext, at path: String) {
        revokeICloudStorageLeases(path)
        loaded.append((path, context))
        for store in TabStore.all where store.profileID == profileID { store.everyTab.forEach { $0.returnToStoppedPage(of: context) } }
        markUserScriptPages(context.baseURL.host ?? "", allowed: ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID))
        userScripts.apply()
        if ExtensionFilterBridge.recognizes(context.webExtension) {
            filterBridges[ObjectIdentifier(context)] = ExtensionFilterBridge(profileID: profileID, context: context,
                background: backgroundViews.object(forKey: context), changed: { [weak self] in self?.objectWillChange.send() })
        }
        SyncHooks.requestSync()
        scheduleWorkerIdentityUpdate()
    }

    /// A worker bootstrap is immutable for one native context. Recreate only MV3
    /// workers when the selection changes; see VaneExtensions' `restartStaleWorkers`.
    package func scheduleWorkerIdentityUpdate() { ExtensionHooks.restartStaleWorkers(self) }

    private var userScriptHosts: Set<String> = []
    private var userScriptsFlag: WKUserScript?

    /// Pages of an extension the user let run user scripts get `chrome.userScripts`; others do not.
    /// The flag goes by host, as `markSafariPages`' does, and runs ahead of the stand-ins.
    package func markUserScriptPages(_ host: String, allowed: Bool) {
        guard !host.isEmpty, allowed != userScriptHosts.contains(host) else { return }
        if allowed { userScriptHosts.insert(host) } else { userScriptHosts.remove(host) }
        let others = pageScripts.userScripts.filter { $0 !== userScriptsFlag }
        let flag = WKUserScript(source: ExtensionUserScriptsAPI.pageFlag(hosts: userScriptHosts), injectionTime: .atDocumentStart,
                                forMainFrameOnly: true, in: .page)
        pageScripts.removeAllUserScripts()
        pageScripts.addUserScript(flag)
        others.forEach(pageScripts.addUserScript)
        userScriptsFlag = flag
    }

    /// A Safari app extension's pages get Safari's APIs, not Vane's Chromium ones. Set before
    /// its context exists, so its first page already has the flag; a host is never reused.
    package func markSafariPages(host: String) {
        guard safariHosts.insert(host).inserted else { return }
        let others = pageScripts.userScripts.filter { $0 !== safariFlag }
        let flag = WKUserScript(source: ExtensionHooks.safariPageFlag(safariHosts), injectionTime: .atDocumentStart,
                                forMainFrameOnly: true, in: .page)
        pageScripts.removeAllUserScripts()
        pageScripts.addUserScript(flag)
        others.forEach(pageScripts.addUserScript)
        safariFlag = flag
    }

    // MARK: Manifest validation (pure — this is what `check()` exercises)

    /// The cheap half of what WebKit will do, done synchronously so a wrong folder is
    /// rejected before anything is written down. Returns the parsed manifest.
    package static func readManifest(_ folder: URL) throws -> Data {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("\(folder.lastPathComponent) is not a folder.")
        }
        let manifestURL = folder.appendingPathComponent("manifest.json")
        let descriptor = open(manifestURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw Failure("No manifest.json in \(folder.lastPathComponent) — pick the folder that "
                + "contains the manifest, not the one above it.")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        let limit = 4 * 1024 * 1024
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= limit else {
            throw Failure("manifest.json must be a regular readable file no larger than 4 MB.")
        }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure("manifest.json exceeds the 4 MB limit.") }
        return data
    }

    package static func validate(_ folder: URL, data: Data? = nil) throws -> [String: Any] {
        let data = try data ?? readManifest(folder)
        guard let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure("manifest.json is not valid JSON.")
        }
        guard let name = manifest["name"] as? String, !name.isEmpty else {
            throw Failure("manifest.json has no \"name\".")
        }
        // WebKit implements MV2 and MV3. Anything else is not going to load.
        let version = (manifest["manifest_version"] as? NSNumber)?.doubleValue ?? 0
        guard version == 2 || version == 3 else {
            throw Failure("manifest_version must be 2 or 3 (found \(manifest["manifest_version"] ?? "nothing")).")
        }
        // Vane's own names; an extension's manifest has no say in them.
        if let key = manifest.keys.first(where: { $0.lowercased().hasPrefix("__vane") }) {
            throw Failure("manifest.json uses \"\(key)\", a name Vane reserves.")
        }
        return manifest
    }

    // MARK: Persistence

    /// Security-scoped bookmarks, isolated by profile.
    static let baseKey = "extensionFolders"
    static let schemeIDsKey = "extensionSafariSchemeIDs"
    static let identifiersKey = "extensionIdentifiers"
    package static let namesKey = "extensionNames"
    package nonisolated static let disabledKey = "extensionDisabled"
    /// By installation, the sites the user turned an extension off on. WebKit keeps them only
    /// as long as the context, and a new one starts out allowed everywhere the manifest asks.
    package nonisolated static let deniedSitesKey = "extensionDeniedSites"
    static let bookmarksKey = "extensionBookmarks"

    /// Per profile, so an extension installed in one profile is not loaded into another.
    static func key(for profileID: UUID) -> String {
        ProfileManager.defaultsKey(baseKey, profileID)
    }

    package var contextIdentifiers: [String: String] {
        get { UserDefaults.vane.dictionary(forKey: ProfileManager.defaultsKey(Self.identifiersKey, profileID)) as? [String: String] ?? [:] }
        set { UserDefaults.vane.set(newValue, forKey: ProfileManager.defaultsKey(Self.identifiersKey, profileID)) }
    }

    // Recover the origin alongside contextIdentifiers if the installation index is damaged.
    package var safariSchemeIDs: Set<String> {
        get { Set(UserDefaults.vane.stringArray(forKey: ProfileManager.defaultsKey(Self.schemeIDsKey, profileID)) ?? []) }
        set { UserDefaults.vane.set(newValue.sorted(), forKey: ProfileManager.defaultsKey(Self.schemeIDsKey, profileID)) }
    }

    package var contextBookmarks: [String: Data] {
        get { UserDefaults.vane.dictionary(forKey: ProfileManager.defaultsKey(Self.bookmarksKey, profileID)) as? [String: Data] ?? [:] }
        set { UserDefaults.vane.set(newValue, forKey: ProfileManager.defaultsKey(Self.bookmarksKey, profileID)) }
    }

    /// A bookmark follows a folder moved in Finder. Carry the installation, including
    /// its disabled state, to that resolved location rather than making a second install.
    private func relocate(_ old: String, to folder: URL, bookmark: Data) throws {
        let path = folder.resolvingSymlinksInPath().path
        guard path != old else { return }
        guard folders[path] == nil, contextIdentifiers[path] == nil else {
            throw Failure("The moved folder conflicts with another saved extension. Remove the obsolete installation in Manage Extensions before retrying.")
        }
        if let consent = ExtensionConsent.saved(for: URL(fileURLWithPath: old), profileID: profileID) {
            try ExtensionConsent.save(consent, for: folder, profileID: profileID)
            ExtensionConsent.remove(for: URL(fileURLWithPath: old), profileID: profileID)
        }
        var identities = contextIdentifiers
        identities[path] = identities.removeValue(forKey: old)
        contextIdentifiers = identities
        folders[path] = folders.removeValue(forKey: old) ?? folder.lastPathComponent
        if disabled.remove(old) != nil { disabled.insert(path) }
        if let sites = deniedSites.removeValue(forKey: old) { deniedSites[path] = sites }
        var bookmarks = contextBookmarks
        bookmarks[old] = nil
        bookmarks[path] = bookmark
        contextBookmarks = bookmarks
        setPins(pins.map { $0 == old ? path : $0 })
        saveManagement()
    }

    // MARK: Actions
    //
    // An extension's *action* is its button: the icon, the badge and the enabled flag it
    // sets with `browser.action.*`, all of them per tab. Vane draws it in two places — a
    // row in the Site Control Center, and a glyph in the address pill once pinned — and
    // both go through here so the anchoring, the caching and the private-window rule are
    // decided once.

    /// The extensions a window may show. A private window offers only the ones that have
    /// been let into private browsing: WebKit gates every other extension API on the same
    /// flag, so a button for one of them would be a button that does nothing.
    func visible(private isPrivate: Bool) -> [WKWebExtensionContext] {
        installed.filter { !isPrivate || $0.hasAccessToPrivateData }
    }

    package func visible(in tab: Tab?) -> [WKWebExtensionContext] {
        guard let tab else { return [] }
        return visible(private: tab.isPrivate)
    }

    /// The action as *this tab* sees it. With a tab, the default action (`for: nil`) is the
    /// wrong one to draw — the badge a page's content script just set lives on the tab's.
    /// With no tab, the default action is exactly right: it is what an empty pill shows.
    package func action(_ context: WKWebExtensionContext, for tab: Tab?) -> WKWebExtension.Action? {
        context.action(for: shim(tab))
    }

    /// The action's icon in a `Look.rowIcon` box, cached. `icon(for:)` re-decodes the
    /// extension's PNG on every call and the pill asks on every redraw; an entry is dropped
    /// the moment WebKit says that action changed, so nothing here can go stale.
    func icon(_ context: WKWebExtensionContext, for tab: Tab?) -> NSImage? {
        let key = ActionKey(context, tab)
        if let hit = icons[key] { return hit }
        let box = CGSize(width: Look.rowIcon, height: Look.rowIcon)
        // WebKit already falls back to the extension's own icon; this is the second fall,
        // for an extension whose icons will not load at all.
        guard let image = action(context, for: tab)?.icon(for: box)
            ?? context.webExtension.icon(for: box) else { return nil }
        icons[key] = image
        return image
    }

    /// Run an action the way a click on its button does — fire its event, or present its
    /// popup hanging off `view`. `performAction` also marks the tab as having had a user
    /// gesture, which is what `activeTab` extensions actually wait for.
    package func run(_ context: WKWebExtensionContext, for tab: Tab?, from view: NSView?) {
        guard installed.contains(where: { $0 === context }) else { return }
        noteSidePanelGesture(context)
        // Only an extension that asked for `openPanelOnActionClick` has its button toggle
        // its panel. Any other click reaches the popup or `onClicked`, as in Chrome.
        if sidePanelsOnAction.contains(ObjectIdentifier(context)), let tab, let store = store(holding: tab) {
            // In a window too narrow for both, the dock hides the panel and leaves it open.
            // The press still closes it, and the next opens it hidden: nothing shows until
            // the window widens, exactly as for a panel the extension opened itself.
            if let panel = sidePanel(in: store), panel.context === context { closeSidePanel(panel); return }
            if (try? openSidePanel(context, tab: tab, in: store)) != nil { return }
        }
        let key = ActionKey(context, tab)
        let parent = tab.flatMap { store(holding: $0) }
        let anchor = view.flatMap { PopupAnchor($0, owner: parent?.window) }
        if let existing = actionWindows[key], !existing.isClosed,
           existing.placement == (anchor?.placement ?? .standard) {
            if let anchor, let owner = anchor.owner { existing.position(below: anchor, parent: owner) }
            context.performAction(for: shim(tab))
            existing.show()
            return
        }
        // A change of placement also changes panel chrome and dismissal monitors.
        for presentation in Array(actionWindows.values) { presentation.close() }
        let shim = tab.flatMap { tab in parent.map { adapter(for: tab, in: $0) } }
        let action = context.action(for: shim)
        let web = action.flatMap { $0.isEnabled ? popupWebView(for: $0) : nil }
        anchors[key] = web == nil ? nil : anchor
        context.performAction(for: shim)
    }

    package func popupWebView(for action: WKWebExtension.Action) -> WKWebView? {
        guard action.presentsPopup, let web = action.popupWebView else { return nil }
        userAgent.track(web)
        return web
    }

    /// Presentation ownership is separate from the SDK action's view ownership.
    /// Callers closing a presented popup must retire both through this host.
    package func actionPopupWindow(_ context: WKWebExtensionContext, for tab: Tab?) -> NSWindow? {
        guard let presentation = actionWindows[ActionKey(context, tab)], !presentation.isClosed else { return nil }
        return presentation.window
    }

    package func closeActionPopup(_ context: WKWebExtensionContext, for tab: Tab?) {
        actionWindows[ActionKey(context, tab)]?.close()
    }

    /// The button each pending popup was run from, keyed by extension *and* tab.
    ///
    /// WebKit calls `presentActionPopup` once the popup has finished loading, not on the
    /// next turn of the loop, so two clicks can be in flight at once — and one shared slot
    /// would open a slow popup on whichever button was pressed last, in whichever window.
    /// Keep a weak owner and the screen rectangle, not the transient row itself.
    package var anchors: [ActionKey: PopupAnchor] = [:]

    /// One extension's action on one tab: what an anchor and a cached icon are both about.
    /// A `nil` tab is the default action, which is what an empty pill draws.
    package struct ActionKey: Hashable {
        let context: ObjectIdentifier
        let tab: Tab.ID?
        package init(_ context: WKWebExtensionContext, _ tab: Tab?) {
            self.context = ObjectIdentifier(context)
            self.tab = tab?.id
        }
        package init(_ context: ObjectIdentifier, _ tab: Tab.ID?) {
            self.context = context
            self.tab = tab
        }
    }

    /// Capture before the launching menu or Site Controls popover disappears.
    @MainActor package struct PopupAnchor {
        package weak var owner: NSWindow?
        package weak var button: NSView?
        package let rect: CGRect
        let placement: ExtensionPopupPlacement
        init?(_ view: NSView, owner: NSWindow?) {
            guard let source = view.window, !view.bounds.isEmpty else { return nil }
            self.owner = owner ?? source
            self.button = view
            placement = (view as? AnchorView)?.placement ?? .standard
            rect = source.convertToScreen(view.convert(view.bounds, to: nil))
        }
    }

    private var icons: [ActionKey: NSImage] = [:]

    package func shim(_ tab: Tab?) -> (any WKWebExtensionTab)? {
        guard let tab, let store = store(holding: tab) else { return nil }
        return adapter(for: tab, in: store)
    }

    /// Everything remembered about one closed tab's buttons, across every extension. `sync`
    /// drops the tab's shim and its state in the same breath; without this the icon cache —
    /// and any anchor left by a popup that never opened — would grow by a row per closed tab
    /// for the life of the process.
    private func forget(tab id: Tab.ID) {
        icons = icons.filter { $0.key.tab != id }
        anchors = anchors.filter { $0.key.tab != id }
    }

    /// A badge refresh invalidates the icon, not an in-flight popup's launch point.
    /// Unloading (nil) forgets everything, including pending anchors.
    package func forget(_ context: WKWebExtensionContext, tab: Tab.ID??) {
        let id = ObjectIdentifier(context)
        guard case .some(let one) = tab else {
            icons = icons.filter { $0.key.context != id }
            anchors = anchors.filter { $0.key.context != id }
            return
        }
        icons[ActionKey(id, one)] = nil
    }

    // MARK: Pinned to the pill

    private var pinKey: String { ProfileManager.defaultsKey(ExtensionPins.key, profileID) }

    /// The raw stored list. It can still name an extension that is not here — a folder
    /// deleted or moved between launches — which is why nothing counts or draws from it.
    package var pins: [String] { UserDefaults.vane.stringArray(forKey: pinKey) ?? [] }

    /// The pins that have an extension behind them, in order and capped. This is what the
    /// cap is counted against and what the pill draws from: a pin left behind by a folder
    /// that will never load again must not hold one of the three slots for ever.
    var livePins: [String] { ExtensionPins.visible(stored: pins, installed: loaded.map(\.path)) }

    package func setPins(_ paths: [String]) {
        // No explicit bump: writing defaults posts `didChangeNotification`, which is exactly
        // what `SiteChanges` listens to. Bumping as well would redraw every pill twice.
        objectWillChange.send()
        UserDefaults.vane.set(paths, forKey: pinKey)
    }

    /// Once nothing is still loading, the stored list is rewritten to the pins that survived
    /// it, so a dead pin is dropped for good rather than re-examined every launch.
    package func prunePins() {
        guard restoring.isEmpty, operations.isEmpty else { return }
        let recoverable = ExtensionPins.visible(stored: pins, installed: Array(folders.keys))
        if recoverable != pins { setPins(recoverable) }
    }

    /// What the pill draws, in pin order, capped — and in a private window, only what is
    /// allowed there. Takes the window's privacy rather than a tab, because a window with no
    /// tab still draws its pinned glyphs; the pill's chrome does not come and go.
    func pinned(private isPrivate: Bool) -> [WKWebExtensionContext] {
        guard !loaded.isEmpty else { return [] }
        // Saved order, at most three results. Avoid building a second installed
        // list and looking up every loaded context in it on each chrome update.
        let saved = pins
        guard !saved.isEmpty else { return [] }
        var result: [WKWebExtensionContext] = []
        for path in saved {
            guard let item = loaded.first(where: { $0.path == path }),
                  !isPrivate || item.context.hasAccessToPrivateData else { continue }
            result.append(item.context)
            if result.count == ExtensionPins.cap { break }
        }
        return result
    }

    package func isPinned(_ context: WKWebExtensionContext) -> Bool {
        path(of: context).map(livePins.contains) ?? false
    }

    /// True when the pill has room. False is the cap being reached, which the menu item says
    /// out loud rather than quietly dropping somebody else's pin.
    package var canPin: Bool { savedPins.count < ExtensionPins.cap }

    private var savedPins: [String] { ExtensionPins.visible(stored: pins, installed: Array(folders.keys)) }

    package func togglePin(_ context: WKWebExtensionContext) {
        guard let path = path(of: context) else { return }
        togglePin(path)
    }

    package func togglePin(_ path: String) {
        guard folders[path] != nil, let next = ExtensionPins.toggled(path, in: savedPins) else { return }
        setPins(next)
    }

    /// Every installed extension's page host in this profile, running or not.
    package var extensionHosts: Set<String> { Set(records.values.map(\.pageHost)) }

    package func path(of context: WKWebExtensionContext) -> String? {
        loaded.first { $0.context === context }?.path
    }

    // MARK: UI

    package func chooseStoreInstall() {
        // After the calling button's action returns: see `StyledAlert.runModal`.
        Task { ExtensionHooks.chooseStoreInstall(self) }
    }

    package func chooseAndInstall(updating path: String? = nil) { ExtensionHooks.chooseAndInstall(self, path) }

    // MARK: Adapters
    //
    // WebKit identifies tabs and windows by object identity, so an adapter has to be the
    // same object for as long as the Tab or TabStore it wraps is alive. Hence the tables.

    package var tabShims: [Tab.ID: ExtTab] = [:]
    private var windowShims: [ObjectIdentifier: ExtWindow] = [:]

    package func adapter(for store: TabStore) -> ExtWindow {
        let key = ObjectIdentifier(store)
        if let existing = windowShims[key] { return existing }
        let shim = ExtWindow(store)
        windowShims[key] = shim
        return shim
    }

    package func adapter(for tab: Tab, in store: TabStore) -> ExtTab {
        if let existing = tabShims[tab.id] {
            existing.rebind(to: store)
            return existing
        }
        let shim = ExtTab(tab, in: store)
        tabShims[tab.id] = shim
        return shim
    }

    /// ponytail: `tabs`, not `everyTab`. WebExtensions are told about the strip and nothing
    /// else — `browser.tabs.query` answers off it, and a Space kept alive behind the one on
    /// screen has no rows to report. Finding nothing for a stashed page is what keeps the
    /// query, the events and this in agreement.
    package func store(holding tab: Tab) -> TabStore? {
        myStores.first { $0.windowID == tab.presentationOwner && $0.tabs.contains { $0 === tab } }
            ?? myStores.first { $0.tabs.contains { $0 === tab } }
    }

    /// `store(holding:)` for every tab at once: one pass instead of a scan per tab.
    /// Same answer: the first store showing the tab as its presentation owner, else the first holding it.
    private static func holders(in stores: [TabStore]) -> [ObjectIdentifier: TabStore] {
        var map: [ObjectIdentifier: TabStore] = [:]
        for store in stores {
            for tab in store.tabs {
                let key = ObjectIdentifier(tab)
                if let held = map[key], held.windowID == tab.presentationOwner || store.windowID != tab.presentationOwner {
                    continue
                }
                map[key] = store
            }
        }
        return map
    }

    // MARK: Change notification
    //
    // Mutators and native focus callbacks push a profile-scoped diff. WebKit retains
    // adapters by object identity; keep old positions until move/close events are sent.

    private var announcedWindows: Set<ObjectIdentifier> = []
    private var announcedTabs: Set<Tab.ID> = []
    private var focusedWindow: ObjectIdentifier?
    private var activeTabs: [ObjectIdentifier: Tab.ID] = [:]
    /// What `tabs.onUpdated` has last been told about each tab.
    private struct TabFacts {
        let title: String
        var url: URL?
        /// What the extension was last told, not what WebKit is doing.
        var loading: Bool
        let commits: Int
        let pinned, muted, playing: Bool

        func changes(from old: TabFacts) -> WKWebExtension.TabChangedProperties {
            var out: WKWebExtension.TabChangedProperties = []
            if title != old.title { out.insert(.title) }
            if url != old.url { out.insert(.URL) }
            if loading != old.loading || commits != old.commits { out.insert(.loading) }
            if pinned != old.pinned { out.insert(.pinned) }
            if muted != old.muted { out.insert(.muted) }
            if playing != old.playing { out.insert(.playingAudio) }
            return out
        }
    }
    private var tabState: [Tab.ID: TabFacts] = [:]
    private var tabPositions: [Tab.ID: (window: ObjectIdentifier, index: Int)] = [:]
    private var selectedTabs: [ObjectIdentifier: Set<Tab.ID>] = [:]

    /// Engine.swift pushes sync() on tab open/close/activate and on url/title changes, so
    /// there is nothing left for a timer to notice. Kept as a single call site in case a
    /// future mutator forgets to push.
    package func startPolling() { sync() }

    /// Tell the controller about anything that changed since last time. Safe to call as
    /// often as you like; it does nothing when nothing moved.
    /// Only this profile's windows exist as far as this host is concerned.
    package var myStores: [TabStore] {
        TabStore.all.filter { $0.profileID == profileID && !$0.isParked && $0.window != nil }
    }

    package var myFocusedStore: TabStore? {
        // An extension's idea of "the active tab" is a tab in the browser window; a Little
        // Arc is a page passing through and has no row for an extension to act on.
        myStores.first { !$0.isLittle && $0.window?.isKeyWindow == true }
            ?? actionWindows.values.first { $0.window.isKeyWindow }?.parentStore
    }

    /// Where a tab an extension opens from this window goes. A Little Vane holds one page and
    /// has no strip to find a second one in, so it goes to an ordinary window.
    package func strip(for store: TabStore) -> TabStore {
        guard store.isLittle else { return store }
        return Windows.current(in: profileID, isPrivate: store.isPrivate)
            ?? Windows.open(isPrivate: store.isPrivate, profile: ProfileManager.shared.profiles.first { $0.id == profileID })
    }

    private var syncScheduled = false

    /// URL and title changes arrive many times a navigation. Coalesce them into one `sync`
    /// on the next main-queue turn; structural changes still call `sync()` directly, which
    /// also takes over any scheduled one.
    package func setNeedsSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.syncScheduled else { return }
                self.sync()
            }
        }
    }

    /// `noting`: also with no extension running, to have the windows and tabs right before one loads.
    package func sync(noting: Bool = false) {
        syncScheduled = false
        for presentation in Array(actionWindows.values) {
            if let tab = presentation.parentTab {
                if let store = store(holding: tab) { presentation.rebindParent(to: store) }
                else { presentation.close() }
            } else if let store = presentation.parentStore, myStores.contains(where: { $0 === store }) {
                presentation.rebindParent(to: store)
            } else {
                presentation.close()
            }
        }
        syncSidePanels()
        debugger.sync()
        tabGroups.sync(contexts: installed)
        guard noting || !loaded.isEmpty else { return }
        let stores = myStores
        let holders = Self.holders(in: stores)
        let liveWindows = Set(stores.map(ObjectIdentifier.init))

        let closingWindows = announcedWindows.subtracting(liveWindows)
        // Announce tabs before their window disappears from WebKit's registry. Keep the
        // old adapters until movement/closure has finished so events retain old IDs.
        let liveTabs = Set(stores.flatMap { $0.accessibleTabs.map(\.id) })
        for id in announcedTabs.subtracting(liveTabs) {
            if let shim = tabShims[id] {
                controller.didCloseTab(shim, windowIsClosing: tabPositions[id].map { closingWindows.contains($0.window) } ?? false)
            }
            tabShims[id] = nil
            tabState[id] = nil
            tabPositions[id] = nil
            forget(tab: id)
        }
        announcedTabs.formIntersection(liveTabs)

        for store in stores where !announcedWindows.contains(ObjectIdentifier(store)) {
            announcedWindows.insert(ObjectIdentifier(store))
            controller.didOpenWindow(adapter(for: store))
        }
        // Shared favourite/pinned tabs have one WebKit identity. Report their actual
        // presentation owner once, rather than oscillating between mirrored strips.
        var visited: Set<Tab.ID> = []
        for store in stores {
            // A tab whose index only shifted because another opened, closed or moved past it
            // has not moved: Chrome reports the one that did.
            let now = store.accessibleTabs.map(\.id).filter { tabPositions[$0]?.window == ObjectIdentifier(store) }
            let before = now.sorted { tabPositions[$0]!.index < tabPositions[$1]!.index }
            let moved = before == now ? [] : Set(now.difference(from: before).insertions.map { change -> Tab.ID in
                switch change { case .insert(_, let id, _), .remove(_, let id, _): id }
            })
            for (index, tab) in store.accessibleTabs.enumerated() {
                guard holders[ObjectIdentifier(tab)] === store, visited.insert(tab.id).inserted else { continue }
                let shim = adapter(for: tab, in: store)
                let position = (window: ObjectIdentifier(store), index: index)
                if announcedTabs.insert(tab.id).inserted {
                    controller.didOpenTab(shim)
                } else if let previous = tabPositions[tab.id], previous.window != position.window || moved.contains(tab.id) {
                    controller.didMoveTab(shim, from: previous.index, in: windowShims[previous.window])
                }
                tabPositions[tab.id] = position
                var state = TabFacts(title: tab.title, url: tab.extensionURL, loading: tab.extensionLoading,
                                     commits: tab.extensionCommits, pinned: tab.stays, muted: TabAudio.isMuted(tab), playing: TabAudio.isPlaying(tab))
                // As Chrome does, `loading` once a document commits, with its address, and
                // `complete` once after it. A load that never commits is not mentioned.
                if let old = tabState[tab.id], old.commits == state.commits {
                    state.loading = old.loading && state.loading
                    state.url = state.url ?? old.url
                }
                // Only what changed: WebKit passes every flag on, and `status` or `url` beside
                // a new title reads to an extension as a navigation.
                if let changes = tabState.updateValue(state, forKey: tab.id).map(state.changes(from:)), !changes.isEmpty {
                    controller.didChangeTabProperties(changes, for: shim)
                }
            }
            let key = ObjectIdentifier(store)
            let current = store.active.flatMap { tab in
                store.accessibleTabs.contains(where: { $0 === tab }) && holders[ObjectIdentifier(tab)] === store ? tab : nil
            }
            if activeTabs[key] != current?.id {
                let previous = activeTabs[key].flatMap { tabShims[$0] }
                activeTabs[key] = current?.id
                if let current { controller.didActivateTab(adapter(for: current, in: store), previousActiveTab: previous) }
                // As in Chrome, another tab in front closes the popup that was over the last one.
                for presentation in Array(actionWindows.values)
                    where presentation.parentStore === store && presentation.parentTab !== current { presentation.close() }
            }
            var selected = store.selection.ids
            if selected.isEmpty, let current { selected.insert(current.id) }
            selected = selected.intersection(Set(store.accessibleTabs.filter { holders[ObjectIdentifier($0)] === store }.map(\.id)))
            let previous = selectedTabs[key] ?? []
            if previous != selected {
                let deselected = previous.subtracting(selected).compactMap { tabShims[$0] }
                if !deselected.isEmpty { controller.didDeselectTabs(deselected) }
                let added = selected.subtracting(previous).compactMap { tabShims[$0] }
                if !added.isEmpty { controller.didSelectTabs(added) }
                selectedTabs[key] = selected
            }
        }
        for key in closingWindows {
            if let shim = windowShims[key] { controller.didCloseWindow(shim) }
            windowShims[key] = nil
            activeTabs[key] = nil
            selectedTabs[key] = nil
        }
        announcedWindows.formIntersection(liveWindows)

        let current = myFocusedStore
        let focused = current.map(ObjectIdentifier.init)
        if focused != focusedWindow {
            focusedWindow = focused
            controller.didFocusWindow(current.map { adapter(for: $0) })
            // A requested extension popup is a window only for its owner. Restore its
            // truthful focused-window identity after the browser-wide focus diff, and only
            // then: each call is a `windows.onFocusChanged`, and the popup reports its own.
            for adapter in requestedWindows.values where adapter.presentation.window.isKeyWindow {
                adapter.presentation.context.didFocusWindow(adapter)
            }
        }
    }

    // MARK: Chromium stand-ins

    /// `offscreen`: one hidden extension page per extension, as in Chrome. It shares the
    /// worker's process; WebKit keeps both running (`ExtensionSidePanelTests` holds one open
    /// for seconds and checks the worker's timers never stall).
    package var offscreenDocuments: [ObjectIdentifier: OffscreenDocument] = [:] {
        // Every way a document goes (closed, silent, failed, crashed, unloaded) takes its host window too.
        didSet { for (key, document) in oldValue where offscreenDocuments[key] !== document { document.host?.close() } }
    }

    /// A Safari app extension's context: it gets Safari's APIs, not Vane's Chrome ones.
    package func isSafari(_ context: WKWebExtensionContext) -> Bool { context.baseURL.host.map(safariHosts.contains) ?? false }

    package func notificationOwner(_ context: WKWebExtensionContext) -> String {
        "\(profileID)/\(context.uniqueIdentifier)"
    }

    package var fetchSession: URLSession { fetchSessions.session(for: profileID) }
    private let fetchSessions = ProfileSessions {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return configuration
    }

    // MARK: Web sign-in

    /// By flow: an extension may run several at once, as in Chrome.
    package var authFlows: [ObjectIdentifier: (context: WKWebExtensionContext, cancel: @MainActor () -> Void)] = [:]

    // MARK: Side panels
    //
    // ponytail: options live as long as the loaded extension, as in Chrome. Whether the
    // button opens the panel is kept (`ExtensionStartup`).

    @Published package private(set) var sidePanels: [ExtensionSidePanel] = []
    /// `chrome.debugger` sessions; see ExtensionDebugger.swift.
    package private(set) lazy var debugger = ExtensionDebugger(profileID: profileID)
    /// How long an extension's group of driven tabs sits untouched before it is dissolved,
    /// unless the user picked another time for that extension.
    package var groupIdle: TimeInterval = ExtensionTabGroups.defaultDissolveAfter
    /// One per extension, as each has its own idle time.
    package var idleSweeps: [String: Task<Void, Never>] = [:]
    /// What VaneExtensions keeps per host (`chrome.downloads`, the browsing APIs, web sockets), by type.
    package var features: [ObjectIdentifier: AnyObject] = [:]
    /// `chrome.omnibox` keywords in the command bar; see ExtensionOmnibox.swift.
    package private(set) lazy var omnibox = ExtensionOmnibox(profileID: profileID)
    /// Badge text colours and host access requests; see ExtensionExtras.swift.
    package let extras = ExtensionExtrasState()
    /// `chrome.userScripts`; see ExtensionUserScripts.swift.
    package private(set) lazy var userScripts = ExtensionUserScripts(profileID: profileID)
    /// `chrome.tabGroups` over Today's folders; see ExtensionTabGroups.swift.
    package private(set) lazy var tabGroups = ExtensionTabGroups(profileID: profileID)
    /// Published: a tab's `enabled` decides whether the window's panel shows on it.
    @Published package var sidePanelOptions: [ActionKey: ExtensionSidePanelAPI.Options] = [:]
    package var sidePanelsOnAction: Set<ObjectIdentifier> = []
    package var sidePanelGestures: [ObjectIdentifier: ContinuousClock.Instant] = [:]

    /// The panel a window shows: its current tab's own, else the window's unless that tab
    /// has it disabled.
    func sidePanel(in store: TabStore) -> ExtensionSidePanel? {
        if let own = sidePanels.first(where: { $0.tabID != nil && $0.tabID == store.current && $0.store === store }) {
            return own
        }
        guard let shared = sidePanels.first(where: { $0.tabID == nil && $0.store === store }),
              sidePanelPage(shared.context, tab: store.tabs.first { $0.id == store.current }).enabled else { return nil }
        return shared
    }

    /// How long ago the user last pressed the mouse anywhere. A variable so a test can
    /// answer for a machine somebody is using.
    package var secondsSinceClick: () -> CFTimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    }

    /// The user just pressed this extension's button or shortcut.
    func noteSidePanelGesture(_ context: WKWebExtensionContext) {
        sidePanelGestures[ObjectIdentifier(context)] = .now
    }

    /// The last real click or key press, and the page it went to as it arrived: the web
    /// view hit by the click, or the key window's focused one for a key. Never one
    /// `chrome.debugger` made, nor a held key repeating.
    private(set) static var lastPageGesture: (at: ContinuousClock.Instant, url: URL?)?
    private static let watchesPageGestures: Any? = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
        guard !ExtensionDebuggerAPI.isSynthesized(event), !(event.type == .keyDown && event.isARepeat) else { return event }
        var view = event.type == .keyDown ? event.window?.firstResponder as? NSView
            : event.window?.contentView.flatMap { $0.hitTest(event.locationInWindow) }
        while let current = view, !(current is WKWebView) { view = current.superview }
        notePageGesture(to: (view as? WKWebView)?.url)
        return event
    }
    static func notePageGesture(to url: URL?, at time: ContinuousClock.Instant = .now) { lastPageGesture = (time, url) }

    /// Whether `gesture` went to a page of the extension at `base` under 5 s before `now`.
    nonisolated static func isOwnPageGesture(_ gesture: (at: ContinuousClock.Instant, url: URL?)?, base: URL,
                                             now: ContinuousClock.Instant = .now) -> Bool {
        guard let gesture, now - gesture.at < .seconds(5), let url = gesture.url else { return false }
        return url.scheme == base.scheme && url.host == base.host && url.port == base.port
    }

    /// `downloads.open`'s gesture, which launches a file, so only what the host saw: the
    /// extension's button or shortcut, or a real click or key press a moment ago that went
    /// to one of the extension's own pages. A key typed into a website while an extension
    /// page opens itself is the website's, so it never counts. Never the page's own report.
    package func hasOwnPageGesture(_ context: WKWebExtensionContext) -> Bool {
        if let last = sidePanelGestures[ObjectIdentifier(context)], .now - last < .seconds(5) { return true }
        return Self.isOwnPageGesture(Self.lastPageGesture, base: context.baseURL)
    }

    /// A tab's panel and options last as long as the tab, and a Space kept alive behind the
    /// one on screen still holds its tabs: `sidePanel(in:)` hides them, nothing closes.
    private func syncSidePanels() {
        guard !sidePanels.isEmpty || sidePanelOptions.keys.contains(where: { $0.tab != nil }) else { return }
        let held = Set(TabStore.all.filter { $0.profileID == profileID }.flatMap { $0.everyTab.map(\.id) })
        for panel in sidePanels {
            if let id = panel.tabID {
                if let tab = panel.tab, let store = store(holding: tab) { move(panel, to: store) }
                else if !held.contains(id) { closeSidePanel(panel) }
            } else if let store = panel.store, TabStore.all.contains(where: { $0 === store }),
                      store.window != nil || store.isParked {
                // A window's panel lasts as long as its store has a window, on screen or
                // parked behind another profile's (`Windows.hop`), where it stays hidden.
            } else { closeSidePanel(panel) }
        }
        if sidePanelOptions.keys.contains(where: { $0.tab.map { !held.contains($0) } ?? false }) {
            sidePanelOptions = sidePanelOptions.filter { $0.key.tab.map(held.contains) ?? true }
        }
    }

    /// A tab's panel follows it to another window, and its page delegate with it.
    private func move(_ panel: ExtensionSidePanel, to store: TabStore) {
        guard panel.store !== store else { return }
        panel.store = store
        pageUI.removeValue(forKey: ObjectIdentifier(panel.web))?.invalidate()
        if let window = store.window { configurePageUI(panel.web, context: panel.context, window: window) }
        objectWillChange.send()
    }

    package func sidePanelPage(_ context: WKWebExtensionContext, tab: Tab?) -> (url: URL?, enabled: Bool, ownPath: Bool) {
        let own = tab.flatMap { sidePanelOptions[ActionKey(context, $0)] }
        let shared = sidePanelOptions[ActionKey(context, nil)]
        let path = own?.path ?? shared?.path
            ?? (context.webExtension.manifest["side_panel"] as? [String: Any])?["default_path"] as? String
        return (path.flatMap { ExtensionSidePanelAPI.page($0, base: context.baseURL) },
                own?.enabled ?? shared?.enabled ?? true, own?.path != nil)
    }

    package func openSidePanel(_ context: WKWebExtensionContext, tab: Tab?, in store: TabStore) throws {
        let page = sidePanelPage(context, tab: tab)
        guard page.enabled, let url = page.url, let cfg = context.webViewConfiguration else {
            throw Failure("“\(context.webExtension.displayName ?? "This extension")” has no enabled side panel to open here.")
        }
        // A tab with a path of its own gets a panel of its own; any other shares the window's.
        let owner = page.ownPath ? tab : nil
        // A window's panel sits under a tab's own. Opened for the tab on screen, it must
        // not stay hidden behind another extension's.
        if owner == nil, tab == nil || tab?.id == store.current,
           let cover = sidePanel(in: store), cover.tabID != nil, cover.context !== context { closeSidePanel(cover) }
        if sidePanels.contains(where: { $0.context === context && $0.store === store && $0.tabID == owner?.id }) { return }
        for panel in sidePanels where panel.store === store && panel.tabID == owner?.id { closeSidePanel(panel) }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: ExtensionSidePanelAPI.width, height: 600), configuration: cfg)
        userAgent.track(web)
        web.isInspectable = Settings.inspectorEnabled
        let panel = ExtensionSidePanel(context: context, web: web, page: url, tab: owner, store: store)
        panel.didClose = { [weak self] in self?.closeSidePanel($0) }
        panel.openExternal = { [weak panel] in panel?.store?.newBlankTab().navigate(to: $0) }
        web.uiDelegate = panel
        web.navigationDelegate = panel
        if let window = store.window { configurePageUI(web, context: context, window: window) }
        sidePanels.append(panel)
        web.load(URLRequest(url: url))
    }

    package func closeSidePanel(_ panel: ExtensionSidePanel) {
        guard let index = sidePanels.firstIndex(where: { $0 === panel }) else { return }
        sidePanels.remove(at: index)
        pageUI.removeValue(forKey: ObjectIdentifier(panel.web))?.invalidate()
        panel.web.stopLoading()
    }

    /// Any of this profile's windows that is actually key, Little Vane included — unlike
    /// `myFocusedStore`, which is the browser window an extension is allowed to *act* on and
    /// deliberately skips a Little Vane. A popup only needs somewhere to be drawn.
    package var frontmostStore: TabStore? {
        myStores.first { $0.window?.isKeyWindow == true } ?? myFocusedStore ?? myStores.first
    }

    package var bumpScheduled = false

    #if DEBUG
    var nativeMessagingDeniedRequestCount: Int { nativeMessagingDenial.requestCount }
    #endif

    /// Configure the actual background view before loading its content. This
    /// callback does not acknowledge the identity of a separate MV3 worker.
    @objc(_webExtensionController:didCreateBackgroundWebView:forExtensionContext:)
    func extensionController(_ controller: WKWebExtensionController, didCreateBackgroundWebView web: WKWebView,
                             for context: WKWebExtensionContext) {
        guard controller === self.controller else { return }
        userAgent.track(web)
        backgroundViews.setObject(web, forKey: context)
        filterBridges[ObjectIdentifier(context)]?.backgroundChanged(web)
        #if DEBUG
        backgroundCreationObserver?(web, context)
        #endif
    }

    // MARK: Helpers

    package var pages: [(context: WKWebExtensionContext, window: NSWindow)] = []
    package var actionWindows: [ActionKey: ExtensionWindowPresentation] = [:]
    package var requestedWindows: [ObjectIdentifier: ExtensionRequestedWindow] = [:]
    private var pageUI: [ObjectIdentifier: ExtensionPageUI] = [:]

    package func configurePageUI(_ web: WKWebView, context: WKWebExtensionContext,
                                 window: NSWindow) {
        pageUI = pageUI.filter { $0.value.hasView }
        let key = ObjectIdentifier(web)
        let delegate = pageUI[key] ?? ExtensionPageUI(web: web, context: context, isEnabled: { [weak self, weak context] in
            guard let self, let context else { return false }
            return !self.invalidated && context.isLoaded && self.installed.contains { $0 === context }
        }, openLink: { [weak self, weak context] url in
            guard let self, let context else { return }
            let own = Self.ownsPage(url, context: context)
            guard own || ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            let store = Windows.current(in: self.profileID)
                ?? Windows.open(profile: ProfileManager.shared.profiles.first { $0.id == self.profileID })
            store.newBlankTab(loading: url, extensionContext: own ? context : nil)
            store.window?.makeKeyAndOrderFront(nil)
        }, saveFile: { [weak self] download, web in
            guard let self, !self.invalidated else { download.cancel { _ in }; return }
            Downloads.manager(for: self.profileID).attach(download, from: web)
        }, didClose: { [weak self] closed in
            guard let self, self.pageUI[key] === closed else { return }
            self.pageUI.removeValue(forKey: key)
        })
        pageUI[key] = delegate
        web.uiDelegate = delegate
        web.navigationDelegate = delegate
        delegate.observe(window)
    }

    package func closePages(for context: WKWebExtensionContext) {
        for store in TabStore.all where store.profileID == profileID {
            for tab in store.everyTab where tab.extensionPageContext === context {
                if tab.kind == .today && store.tabs.contains(where: { $0 === tab }) {
                    store.close(tab.id, byScript: true)
                } else {
                    tab.leaveStoppedPage()
                }
            }
        }
        SitePermissionPrompt.uncoveredAt = .now // its windows close; a question under one starts its wait again
        for popup in WebsitePopupWindow.live where popup.tab.extensionPageContext === context { popup.window?.close() }
        for key in Array(pageUI.keys) where pageUI[key]?.context === context {
            pageUI.removeValue(forKey: key)?.invalidate()
        }
        for presentation in Array(actionWindows.values) where presentation.context === context { presentation.close() }
        for panel in sidePanels where panel.context === context { closeSidePanel(panel) }
        for entry in authFlows.values where entry.context === context { entry.cancel() }
        sidePanelOptions = sidePanelOptions.filter { $0.key.context != ObjectIdentifier(context) }
        sidePanelsOnAction.remove(ObjectIdentifier(context))
        sidePanelGestures[ObjectIdentifier(context)] = nil
        refusedSites.remove(ObjectIdentifier(context))
        offscreenDocuments.removeValue(forKey: ObjectIdentifier(context))?.web.stopLoading()
        debugger.forget(context)
        tabGroups.forget(context)
        omnibox.forget(context)
        extras.forget(context)
        for adapter in Array(requestedWindows.values) where adapter.presentation.context === context { adapter.presentation.close() }
        for page in pages where page.context === context {
            (page.window.contentView as? WKWebView)?.stopLoading()
            page.window.contentView = nil
            page.window.close()
        }
        pages.removeAll { $0.context === context }
    }

    /// Extensions speak web coordinates (origin top-left of the main screen); AppKit puts
    /// the origin at the bottom-left.
}

// MARK: - Pinning an action to the pill

/// Which extensions show their action button in the address pill, and what it may say.
/// Pure: the order, the cap and the badge's truncation are rules rather than state.
///
/// ponytail: paths, not `WKWebExtensionContext.uniqueIdentifier` — that identifier is a
/// fresh UUID on every load unless the app assigns one, while the folder path is what
/// `ExtensionHost` already writes down and already keeps unique per profile.
enum ExtensionPins {
    /// Three. The pill is a sidebar-width button holding a host, a zoom chip and two hover
    /// glyphs; a fourth extension icon starts eating the address. Asking for a fourth is
    /// refused out loud (the menu item says the bar is full) rather than pushing one out.
    static let cap = 3

    static let key = "pinnedExtensions"

    /// The stored order, minus anything no longer installed, then capped — filtered first,
    /// so an uninstalled extension does not spend one of the three slots.
    static func visible(stored: [String], installed: [String]) -> [String] {
        let live = Set(installed)
        return Array(stored.filter(live.contains).prefix(cap))
    }

    /// Pin at the end, unpin from anywhere. `nil` is the cap: no room, nothing written.
    /// Unpinning is always allowed, cap or no cap.
    static func toggled(_ path: String, in stored: [String]) -> [String]? {
        if stored.contains(path) { return stored.filter { $0 != path } }
        guard stored.count < cap else { return nil }
        return stored + [path]
    }

    /// What a badge reads on a 16pt glyph. An extension can set its badge to anything —
    /// "1", "99+", or a sentence — and four characters is what fits before the icon under
    /// it stops being visible. Empty is no badge, which is what WebKit means by "".
    static func badge(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.count <= 4 ? t : String(t.prefix(3)) + "…"
    }
}

/// An extension action's button face: its icon at `Look.rowIcon` with its badge on it. One
/// view, because the Site Control Center's row and the pill's pinned glyph draw the same
/// button — and because the badge belongs *on* the icon, not beside it.
package struct ActionIcon: View {
    /// Passed rather than taken off the tab, because a pill with no tab still draws its
    /// pinned glyphs and the profile's host is the only thing that knows about them.
    let host: ExtensionHost
    let context: WKWebExtensionContext
    let tab: Tab?
    /// Already truncated by `ExtensionPins.badge`. Nil is no badge.
    let badge: String?

    /// The memberwise initializer, spelled out for the Site Controls popover (VaneSpaceTools).
    package init(host: ExtensionHost, context: WKWebExtensionContext, tab: Tab?, badge: String?) {
        self.host = host; self.context = context; self.tab = tab; self.badge = badge
    }

    package var body: some View {
        glyph(host.icon(context, for: tab))
            .frame(width: Look.rowIcon, height: Look.rowIcon)
            .overlay(alignment: .topTrailing) { mark }
    }

    @ViewBuilder private func glyph(_ image: NSImage?) -> some View {
        if let image {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "puzzlepiece.extension").resizable().aspectRatio(contentMode: .fit)
        }
    }

    @ViewBuilder private var mark: some View {
        if let badge {
            Text(badge)
                .font(Look.badgeText).monospacedDigit()
                // `action.setBadgeTextColor`'s, when the extension set one.
                .foregroundStyle(host.extras.color(context, tab: tab?.id) ?? .white)
                .lineLimit(1)
                // Four characters of "99+"-sized type is wider than the 16pt icon under it,
                // and a capsule that keeps growing reaches the glyph beside it. The width is
                // capped and the type shrinks inside it instead. The ellipsis
                // `ExtensionPins.badge` appends is a neutral character, so bidi puts it at
                // the trailing end in an RTL layout, which is where it belongs.
                .minimumScaleFactor(Look.badgeShrink)
                .padding(.horizontal, Look.badgeInset)
                .frame(minWidth: Look.badgeHeight, maxWidth: Look.badgeWidth,
                       minHeight: Look.badgeHeight)
                .background(Color.accentColor, in: .capsule)
                .offset(x: Look.badgeOffset, y: -Look.badgeOffset)
        }
    }
}

/// The AppKit view an action popup hangs off, handed to `ExtensionHost` without SwiftUI
/// having to own it — the trick `HoldMenu` plays for the back/forward menu.
@MainActor package final class ActionAnchor: ObservableObject {
    package private(set) weak var view: NSView?
    package init() {}
    fileprivate func adopt(_ view: NSView) { self.view = view }
}

enum ExtensionPopupPlacement { case standard, below }

extension EnvironmentValues {
    @Entry var extensionPlacement = ExtensionPopupPlacement.standard
}

private struct ActionAnchorView: NSViewRepresentable {
    @Environment(\.extensionPlacement) private var placement
    let holder: ActionAnchor
    func makeNSView(context: Context) -> NSView {
        let view = AnchorView()
        holder.adopt(view)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        (view as? AnchorView)?.placement = placement
    }
}

/// Nothing but a rectangle for a popover to point at. It must be invisible to the mouse:
/// sitting in a SwiftUI `background` it is a real AppKit view, and a plain `NSView` hit-tests
/// to itself — which swallows the button's own mouseDown and lets whatever tap gesture is
/// wrapped around the button fire instead. Measured: with this returning `self`, clicking a
/// pinned glyph opened the pill's search bar rather than the extension.
final class AnchorView: NSView {
    var placement = ExtensionPopupPlacement.standard
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension View {
    /// Marks this view as the thing an extension popup should point at.
    @MainActor package func actionAnchor(_ holder: ActionAnchor) -> some View {
        background { ActionAnchorView(holder: holder) }
    }
}

// MARK: - Tab / window adapters
//
// Tab and TabStore cannot conform to the WebKit protocols directly (they are not mine to
// edit), so these wrap them. Both hold their subject weakly: the tables in ExtensionHost
// own the adapters, and a dead subject just makes every accessor return its default.

private extension Tab {
    // WKWebView starts loading before didStartProvisionalNavigation updates
    // the row. A just-created tab must not advertise an injectable document yet.
    var extensionLoading: Bool { extensionCommitting != nil || loading || existingWeb?.isLoading == true }
}

/// A Vane `Tab`, as an extension sees it.
@MainActor package final class ExtTab: NSObject, WKWebExtensionTab {
    package private(set) weak var tab: Tab?
    private weak var originalStore: TabStore?
    package var store: TabStore? {
        guard let tab else { return nil }
        if originalStore?.sharesTabs == false { return originalStore }
        let holders = TabStore.all.filter {
            $0.sharesTabs && $0.profileID == tab.profileID && $0.tabs.contains { $0 === tab }
        }
        return holders.first { $0.windowID == tab.presentationOwner } ?? holders.first
    }

    package init(_ tab: Tab, in store: TabStore) {
        self.tab = tab
        self.originalStore = store
    }

    fileprivate func rebind(to store: TabStore) {
        guard let tab, store.profileID == tab.profileID, store.tabs.contains(where: { $0 === tab }) else { return }
        originalStore = store
    }

    private var accessible: Bool {
        guard let tab, let store, store.profileID == tab.profileID,
              store.window != nil, !store.isParked, TabStore.all.contains(where: { $0 === store }),
              store.tabs.contains(where: { $0 === tab }) else { return false }
        return !store.isTabLocked(tab.id)
    }

    /// In a Touch ID folder, even an unlocked one: see `ExtensionTabGroups.protected`.
    private var inLockedFolder: Bool {
        guard let tab, let store else { return false }
        return [store.pins, store.todayShape].contains { ExtensionTabGroups.protected(tab.id, in: $0) }
    }

    package func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard accessible else { return nil }
        return store.map { ExtensionHost.host(for: $0.profileID).adapter(for: $0) }
    }

    package func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard accessible, let tab, let i = store?.accessibleTabs.firstIndex(where: { $0 === tab }) else { return NSNotFound }
        return i
    }

    package func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard accessible, let tab, let parent = tab.extensionParent,
              parent.profileID == tab.profileID, parent.isPrivate == tab.isPrivate,
              let owner = TabStore.all.first(where: {
                  $0.profileID == tab.profileID && $0.window != nil && !$0.isParked
                      && $0.tabs.contains(where: { $0 === parent }) && !$0.isTabLocked(parent.id)
              }) else { return nil }
        return ExtensionHost.host(for: tab.profileID).adapter(for: parent, in: owner)
    }

    /// WebKit ends every `tabs.update` of a tab that has an opener with this, nil when the call
    /// named none, and fails a call it cannot make. Chrome keeps the opener then.
    package func setParentTab(_ parentTab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async throws {
        guard let parentTab else { return }
        guard accessible, let tab, let parent = (parentTab as? ExtTab)?.tab, parent !== tab,
              parent.profileID == tab.profileID, parent.isPrivate == tab.isPrivate else {
            throw ExtensionHost.Failure("This tab cannot have that opener.")
        }
        tab.extensionParent = parent
    }

    /// Through the site's own level: WebKit would put 0, which is Chrome's default zoom, on the page itself.
    package func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext) async throws {
        guard accessible, let tab else { return }
        Zoom.set(zoomFactor, on: tab)
    }

    // Everything WebKit can read straight off the web view (zoom, loading, snapshots,
    // back/forward, reload) is deliberately left unimplemented — the protocol's documented
    // defaults already do it against `webView(for:)`.
    package func webView(for context: WKWebExtensionContext) -> WKWebView? { accessible ? tab?.existingWeb : nil }

    package func url(for context: WKWebExtensionContext) -> URL? { accessible ? tab?.currentURL : nil }

    package func loadURL(_ url: URL, for context: WKWebExtensionContext,
                 completionHandler: @escaping (Error?) -> Void) {
        guard !ExternalApps.isOwn(url.scheme) else {
            completionHandler(ExtensionHost.Failure("Extensions cannot navigate to Vane’s internal URLs."))
            return
        }
        guard !url.isFileURL else {
            completionHandler(ExtensionHost.Failure("Extensions cannot open local files."))
            return
        }
        guard accessible, let tab else {
            completionHandler(ExtensionHost.Failure("This tab is locked or closed."))
            return
        }
        if !tab.isPrivate, ExtensionHost.ownsPage(url, context: context) { tab.navigate(to: url, ownedBy: context) }
        else { tab.navigate(to: url) }
        completionHandler(nil)
    }

    package func title(for context: WKWebExtensionContext) -> String? { accessible ? tab?.title : nil }

    /// Return only a language, never page text. Work in an isolated world,
    /// without waking a discarded tab or consulting frames or form controls.
    package func detectWebpageLocale(for context: WKWebExtensionContext) async throws -> Locale? {
        guard let web = webView(for: context), !web.isLoading, let url = web.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              [.grantedExplicitly, .grantedImplicitly].contains(context.permissionStatus(for: url, in: self)),
              let tab, !tab.isPrivate || context.hasAccessToPrivateData else { return nil }
        let generation = tab.readingDocumentGeneration
        let sample = try await web.callAsyncJavaScript("""
            const lang = document.documentElement?.lang?.trim() || '';
            if (/^[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*$/.test(lang)) return [location.href, lang.split('-')[0], ''];
            return [location.href, '', (document.body?.innerText || '').slice(0, 4096)];
            """, in: nil, contentWorld: .defaultClient) as? [String]
        guard webView(for: context) === web, web.url == url, generation == tab.readingDocumentGeneration,
              [.grantedExplicitly, .grantedImplicitly].contains(context.permissionStatus(for: url, in: self)),
              let sample, sample.count == 3, URL(page: sample[0]) == url else { return nil }
        if !sample[1].isEmpty { return Locale(identifier: sample[1]) }
        guard let language = NLLanguageRecognizer.dominantLanguage(for: sample[2]) else { return nil }
        return Locale(identifier: language.rawValue)
    }

    package func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { accessible && !(tab?.extensionLoading ?? false) }

    package func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard accessible, let tab, let store else { return false }
        return store.selection.isEmpty ? store.current == tab.id : store.selection.contains(tab.id)
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { accessible && (tab?.isPrivate ?? false) }

    /// Favourites are pinned tabs to an extension: both stay, first in the strip, so "close
    /// all unpinned tabs" must leave them.
    package func isPinned(for context: WKWebExtensionContext) -> Bool { accessible && (tab?.stays ?? false) }

    package func setPinned(_ pinned: Bool, for context: WKWebExtensionContext) async throws {
        guard accessible, let tab, let store else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard !store.isLittle else { throw ExtensionHost.Failure("A Little Vane window has no pinned tabs.") }
        guard pinned != tab.stays else { return }
        guard !inLockedFolder else { throw ExtensionHost.Failure("This tab is in a locked folder.") }
        // Pinned to an extension, but "unpin all" would empty the grid in every Space and on every Mac.
        guard tab.kind != .favourite else { throw ExtensionHost.Failure("Favourites stay where the user put them.") }
        store.move(tab.id, to: pinned ? .pinned : .today)
        ExtensionHost.host(for: store.profileID).sync()
    }

    /// Chrome's `audible`: media running, heard or muted.
    package func isPlayingAudio(for context: WKWebExtensionContext) -> Bool { accessible && tab.map(TabAudio.isPlaying) == true }

    package func isMuted(for context: WKWebExtensionContext) -> Bool { accessible && tab.map { TabAudio.isMuted($0) } == true }

    package func setMuted(_ muted: Bool, for context: WKWebExtensionContext) async throws {
        guard accessible, let tab else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        // A sleeping tab has no page to mute; it reads the map when it wakes.
        if tab.existingWeb == nil { TabAudio.setMuted(tab.id, muted) } else { TabAudio.setMuted(tab, muted) }
        ExtensionHost.host(for: tab.profileID).sync()
    }

    /// activeTab is the permission almost every extension actually relies on.
    package func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { accessible }

    package func activate(for context: WKWebExtensionContext) async throws {
        guard accessible else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard let tab, let store else { return }
        // As in Chrome, the window stays where it is: `windows.update` is what focuses it.
        store.current = tab.id
        ExtensionHost.host(for: store.profileID).sync()
    }

    package func setSelected(_ selected: Bool, for context: WKWebExtensionContext) async throws {
        guard accessible, let tab, let store else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        let alreadySelected = isSelected(for: context)
        guard selected != alreadySelected else { return }
        guard store.section(of: tab.id).ids.contains(tab.id) else {
            throw ExtensionHost.Failure("This tab has no visible sidebar row. Expand its folder or Pinned section, select its Split View’s leading tab, or activate it instead.")
        }
        if !selected, store.current == tab.id, store.selection.ids.count <= 1 {
            throw ExtensionHost.Failure("The active tab must stay selected. Select another tab before deselecting it.")
        }
        store.toggleSelection(tab.id)
        ExtensionHost.host(for: store.profileID).sync()
    }

    /// `chrome.tabs.remove`. It is `TabStore.close`, so an extension gets exactly what the
    /// row's × and ⌘W get and no more: a Today tab goes, a favourite is parked in place, and
    /// a pinned tab takes the first of `TabRowGlyph`'s two steps — its page is unloaded, and
    /// only a call against a pinned tab with nothing left to unload takes the pin off. An
    /// extension cannot delete a pinned tab, any more than the user can by accident.
    ///
    /// Ceiling, stated plainly: an extension calling `remove` twice therefore unpins rather
    /// than closing, and gets no error saying so. That is the price of the two-step being one
    /// rule for every route, and it is the right side of the trade — the alternative is an
    /// extension being the one thing in the browser that can drop a row the user arranged.
    package func close(for context: WKWebExtensionContext) async throws {
        guard accessible else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard let tab, let store else { return }
        // Taking the pin off would move the row, and a locked folder keeps its rows.
        guard tab.kind != .pinned || (tab.suspended ? !tab.atHome : tab.hasEverLoaded) || !inLockedFolder else {
            throw ExtensionHost.Failure("This tab is in a locked folder.")
        }
        store.close(tab.id)
        ExtensionHost.host(for: store.profileID).sync()
    }

    package func duplicate(using configuration: WKWebExtension.TabConfiguration,
                   for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        guard accessible else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard !inLockedFolder else { throw ExtensionHost.Failure("This tab is in a locked folder.") }
        guard let source = store, let url = tab?.currentURL else { return nil }
        let host = ExtensionHost.host(for: source.profileID)
        let store = host.strip(for: source)
        let copy = store.newBlankTab(focus: configuration.shouldBeActive, extensionContext: tab?.extensionPageContext)
        copy.navigate(to: url)
        if store === source { ExtensionHooks.placeTab(host, copy, configuration.index, store) }
        host.sync()
        return host.adapter(for: copy, in: store)
    }
}

/// A Vane window (`TabStore` + its `NSWindow`), as an extension sees it.
@MainActor package final class ExtWindow: NSObject, WKWebExtensionWindow {
    package private(set) weak var store: TabStore?

    init(_ store: TabStore) { self.store = store }

    package func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard let store else { return [] }
        let host = ExtensionHost.host(for: store.profileID)
        return store.accessibleTabs.map { host.adapter(for: $0, in: store) }
    }

    package func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let store, let tab = store.active else { return nil }
        return ExtensionHost.host(for: store.profileID).adapter(for: tab, in: store)
    }

    // Vane never opens popup windows, so every window is a normal one.
    package func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

    package func isPrivate(for context: WKWebExtensionContext) -> Bool { store?.isPrivate ?? false }

    package func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = store?.window else { return .normal }
        if window.isMiniaturized { return .minimized }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        return window.isZoomed ? .maximized : .normal
    }

    package func setWindowState(_ state: WKWebExtension.WindowState,
                        for context: WKWebExtensionContext) async throws {
        guard let window = store?.window else { return }
        let full = window.styleMask.contains(.fullScreen)
        switch state {
        case .minimized:  window.miniaturize(nil)
        case .maximized:  if window.isMiniaturized { window.deminiaturize(nil) }
                          if !window.isZoomed { window.zoom(nil) }
        case .fullscreen: if !full { window.toggleFullScreen(nil) }
        default:          if full { window.toggleFullScreen(nil) }
                          if window.isMiniaturized { window.deminiaturize(nil) }
                          if !full, window.isZoomed { window.zoom(nil) }
        }
    }

    // frame/screenFrame are both prerequisites for setFrame on macOS, hence all three.
    package func frame(for context: WKWebExtensionContext) -> CGRect { store?.window?.frame ?? .null }

    package func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        store?.window?.screen?.frame ?? NSScreen.screens.first?.frame ?? .null
    }

    package func setFrame(_ frame: CGRect, for context: WKWebExtensionContext) async throws {
        guard let window = store?.window else { return }
        window.setFrame(ExtensionWindowPresentation.updatedFrame(frame, current: window.frame,
                                                                 visible: (window.screen ?? NSScreen.main)?.visibleFrame),
                        display: true)
    }

    package func focus(for context: WKWebExtensionContext) async throws {
        store?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        store.map { ExtensionHost.host(for: $0.profileID).sync() }
    }

    package func close(for context: WKWebExtensionContext) async throws {
        store?.window?.performClose(nil)
        store.map { ExtensionHost.host(for: $0.profileID).sync() }
    }
}

/// One extension's offscreen document. It stays the web view's navigation delegate for the
/// document's life: it keeps the main frame inside the extension and reports a crashed
/// WebContent process, so `hasDocument` never names a dead page.
@MainActor package final class OffscreenDocument: NSObject, WKNavigationDelegate {
    package let web: WKWebView
    private let base: URL
    /// True once the first load finished; Chrome's `hasDocument` waits for that too.
    package private(set) var loaded = false
    package var terminated: (() -> Void)?
    package var host: PreviewHostWindow?
    private var continuation: CheckedContinuation<Bool, Never>?

    package init(_ web: WKWebView, base: URL) {
        self.web = web
        self.base = base
        super.init()
        web.navigationDelegate = self
    }

    /// The first load: finished, failed, or out of time.
    package func load(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            web.load(URLRequest(url: url))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.finish(false)
            }
        }
    }

    private func finish(_ ok: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        loaded = ok
        continuation.resume(returning: ok)
    }

    package func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let inside = url?.scheme == base.scheme && url?.host == base.host && url?.port == base.port
        if navigationAction.targetFrame?.isMainFrame == false || inside { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        finish(false) // WebKit reports no failure for a cancelled navigation.
    }

    /// Polls rather than observes: one cheap read every few seconds, only for audio documents.
    /// A WebKit without `_isPlayingAudio` never closes it.
    package func closeWhenSilent(after limit: Duration = .seconds(30), every step: Duration = .seconds(5), _ close: @escaping @MainActor () -> Void) {
        Task { [weak self] in
            var silent = Duration.zero
            while silent < limit {
                try? await Task.sleep(for: step)
                guard let self else { return }
                silent = TabAudio.playingAudio(web) == false ? silent + step : .zero
            }
            close()
        }
    }

    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    package func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(false) }
    package func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(false) }
    package func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(false)
        terminated?()
    }
}
