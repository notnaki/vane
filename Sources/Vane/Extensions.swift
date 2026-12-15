import AppKit
import ExtensionResourceBridge
import Combine
import Darwin
import SwiftUI
import WebKit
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
@MainActor package final class ExtensionHost: NSObject, ObservableObject, WKWebExtensionControllerDelegate {
    /// The active profile's host. One host — one controller, one extension set, one set of
    /// background pages — per profile, so an extension in one profile cannot see another
    /// profile's tabs or storage.
    package static var shared: ExtensionHost { host(for: ProfileManager.shared.active.id) }

    private static var hosts: [UUID: ExtensionHost] = [:]
    private var iCloudStorageLeases: [String: [ICloudExtensionStorageLease]] = [:]

    /// Inspect existing active, locally approved owners only. Sync never constructs a
    /// host, enables an installation, or copies a runtime permission onto this Mac.
    static func existingICloudStorageLease(for installation: ICloudExtensionInstallation) throws -> ICloudExtensionStorageLease? {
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
        ICloudExtensionStorageAdapter.wake()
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
    static func running(for profileID: UUID) -> ExtensionHost? { hosts[profileID] }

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
    nonisolated static func controllerIdentifier(for profileID: UUID, dataDirectory: String?) -> UUID? {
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

    /// Equatable so the Extensions page can keep the list it has when a host change left it
    /// alone. The context and the icon compare by identity; `entries` hands back the same
    /// icon until the installation changes.
    package struct Entry: Identifiable, Equatable {
        package static func == (a: Entry, b: Entry) -> Bool {
            a.path == b.path && a.name == b.name && a.context === b.context && a.status == b.status
                && a.failure == b.failure && a.busy == b.busy && a.version == b.version
                && a.summary == b.summary && a.icon === b.icon && a.enabled == b.enabled
                && a.managed == b.managed && a.sourceAvailable == b.sourceAvailable
                && a.sourcePath == b.sourcePath && a.safariApp == b.safariApp && a.storeID == b.storeID
                && a.requiredAccess == b.requiredAccess && a.optionalAccess == b.optionalAccess
                && a.compatibility == b.compatibility && a.runtimeDiagnostics == b.runtimeDiagnostics
                && a.nativeMessagingErrorCompatibilityAvailable == b.nativeMessagingErrorCompatibilityAvailable
                && a.nativeMessagingErrorCompatibilityEnabled == b.nativeMessagingErrorCompatibilityEnabled
        }
        package let path: String
        package let name: String
        package let context: WKWebExtensionContext?
        package let status: String
        package let failure: String?
        package let busy: Bool
        package var version: String = "Unknown"
        package var summary: String = ""
        package var icon: NSImage? = nil
        package var enabled: Bool = false
        package var managed: Bool = false
        package var sourceAvailable: Bool = false
        package var sourcePath: String = ""
        package var safariApp: Bool = false
        package var storeID: String? = nil
        package var requiredAccess: ExtensionAccess? = nil
        package var optionalAccess: ExtensionAccess? = nil
        package var compatibility: [String] = []
        package var runtimeDiagnostics: String? = nil
        package var nativeMessagingErrorCompatibilityAvailable: Bool = false
        package var nativeMessagingErrorCompatibilityEnabled: Bool = false
        package var id: String { path }
    }

    @Published package var folders: [String: String] = [:]
    @Published package var failures: [String: String] = [:]
    @Published package var operations: [String: UUID] = [:]
    @Published package var disabled: Set<String> = []
    package var candidates: [String: WKWebExtensionContext] = [:]
    package var limitations: [String: [String]] = [:]
    package let codeStore: ExtensionCodeStore
    private let nativeMessagingDenial = ExtensionNativeMessagingDenial()
    package var workerIdentityUpdate: Task<Void, Never>?
    package var records: [String: ExtensionCodeStore.Record] = [:]
    private var acceptedManifests: [String: (revision: String, manifest: [String: Any])] = [:]
    package var metadataFailure: String?
    package var metadataIcons: [String: NSImage] = [:]
    /// A running extension's own 40pt icon, kept per context: `icon(for:)` decodes a new
    /// image on every call, which made every `entries` differ from the last.
    package struct ContextIcon { weak var context: WKWebExtensionContext?; let icon: NSImage? }
    package var contextIcons: [String: ContextIcon] = [:]

    private func contextIcon(_ context: WKWebExtensionContext?, path: String) -> NSImage? {
        guard let context else { contextIcons[path] = nil; return nil }
        if let kept = contextIcons[path], kept.context === context { return kept.icon }
        let icon = context.webExtension.icon(for: CGSize(width: 40, height: 40))
        contextIcons[path] = ContextIcon(context: context, icon: icon)
        return icon
    }
    package struct LegacyMetadata {
        var version: String
        var summary: String
        var optional: ExtensionAccess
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

    package var entries: [Entry] {
        let bookmarks = contextBookmarks
        return folders.keys.sorted { (folders[$0] ?? "").localizedStandardCompare(folders[$1] ?? "") == .orderedAscending }.map { path in
            let context = loaded.first { $0.path == path }?.context
            let record = records[path]
            let storeSource = storeSource(for: path)
            let source = listedSourceFolder(for: path, bookmark: bookmarks[path])
            let busy = operations[path] != nil || restoring[path] != nil
            let blockingErrors = context.map { ExtensionDiagnostics.blockingErrors($0.errors, manifest: $0.webExtension.manifest) } ?? []
            let runtimeErrors = context.map { ExtensionDiagnostics.runtimeErrors($0.errors, manifest: $0.webExtension.manifest) } ?? []
            let failure = failures[path] ?? (blockingErrors.isEmpty ? nil : ExtensionDiagnostics.describe(blockingErrors))
            return Entry(path: path, name: record?.name ?? folders[path] ?? URL(fileURLWithPath: path).lastPathComponent,
                         context: context, status: busy ? "Checking…" : failure != nil ? (context != nil ? "Update needs attention" : "Needs attention")
                            : context != nil ? "Enabled" : disabled.contains(path) ? "Disabled" : "Inactive",
                         failure: failure, busy: busy,
                         version: record?.version ?? context?.webExtension.version ?? legacyMetadata[path]?.version ?? "Unknown",
                         summary: record?.summary ?? context?.webExtension.displayDescription ?? legacyMetadata[path]?.summary ?? "",
                         icon: metadataIcons[path] ?? contextIcon(context, path: path),
                         enabled: context != nil, managed: record != nil,
                         sourceAvailable: storeSource != nil || FileManager.default.isReadableFile(atPath: record?.safari != nil ? source.path : source.appendingPathComponent("manifest.json").path),
                         sourcePath: storeSource?.listingURL.absoluteString ?? source.path, safariApp: record?.safari != nil || path.hasPrefix("/safari-extension/"),
                         storeID: storeSource?.id,
                         requiredAccess: record?.required ?? ExtensionConsent.saved(for: URL(fileURLWithPath: path), profileID: profileID),
                         optionalAccess: record?.optional ?? legacyMetadata[path]?.optional,
                         compatibility: (record?.compatibility ?? limitations[path] ?? [])
                            + (userAgent.limitation.map { [$0] } ?? [])
                            + (context.flatMap { filterBridges[ObjectIdentifier($0)]?.status }.map { [$0] } ?? []),
                         runtimeDiagnostics: runtimeErrors.isEmpty ? nil : ExtensionDiagnostics.describe(runtimeErrors),
                         nativeMessagingErrorCompatibilityAvailable: !invalidated && metadataFailure == nil && profileID != Profile.incognito.id
                            && record.map { ExtensionNativeMessagingErrors.isApproved(version: ExtensionNativeMessagingErrors.currentVersion,
                                required: $0.required, optional: $0.optional) } == true,
                         nativeMessagingErrorCompatibilityEnabled: record.map {
                            ExtensionNativeMessagingErrors.isApproved(version: $0.nativeMessagingErrorCompatibilityVersion,
                                required: $0.required, optional: $0.optional, safari: $0.safari != nil) } == true)
        }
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
        ExtensionMV2Compatibility.configure(webConfiguration)
        ExtensionIdentityAPI.configure(webConfiguration)
        ExtensionDebuggerAPI.configure(webConfiguration)
        // Ahead of the stand-ins, which leave a namespace that is already there alone.
        ExtensionTabGroupsAPI.configure(webConfiguration)
        ExtensionHooks.configure(webConfiguration)
        pageScripts = webConfiguration.userContentController
        ExtensionSidePanelAPI.configure(webConfiguration)
        userAgent.configure(webConfiguration)
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        _ = Self.watchesPageGestures
        controller.delegate = self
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
            try? codeStore.sweepUnreferencedRevisions()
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

    private func listedSourceFolder(for path: String, bookmark: Data?) -> URL {
        guard let bookmark, records[path]?.safari == nil else {
            listedSources[path] = nil
            return sourceFolder(for: path)
        }
        if let kept = listedSources[path], kept.bookmark == bookmark,
           FileManager.default.fileExists(atPath: kept.url.path) { return kept.url }
        let url = sourceFolder(for: path)
        listedSources[path] = (bookmark, url)
        return url
    }

    /// A retained reserved key can locate an authenticated replacement even when the
    /// index is unreadable. It supplies no code or grants; the fresh download is verified
    /// against this ID and the recovered installation goes through explicit review.
    package func storeSource(for path: String) -> ChromeWebStore? {
        if let source = records[path]?.store { return source }
        let prefix = "/chrome-web-store/"
        guard path.hasPrefix(prefix), let source = try? ChromeWebStore(input: String(path.dropFirst(prefix.count))),
              source.key == path else { return nil }
        return source
    }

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

    /// The ID WebKit runs an installation under, `runtime.id`, whether or not it is running now.
    package func runtimeID(of path: String) -> String? {
        loaded.first(where: { $0.path == path })?.context.uniqueIdentifier
            ?? records[path].map { $0.safari?.runtimeID ?? $0.store?.id ?? $0.identity.lowercased() }
            ?? contextIdentifiers[path]?.lowercased()
    }

    /// The base URL an installation's pages have, running or not: `makeContext`'s.
    package func baseURL(of path: String) -> URL? {
        if let context = loaded.first(where: { $0.path == path })?.context { return context.baseURL }
        return (records[path]?.identity ?? contextIdentifiers[path]).flatMap { URL(string: "webkit-extension://\($0.lowercased())/") }
    }

    /// The accepted manifest of an installation, running or not. A stopped one's is read from
    /// disk once per accepted revision: `management.watch` and settings views ask often.
    package func acceptedManifest(of path: String) -> [String: Any]? {
        if let context = loaded.first(where: { $0.path == path })?.context { return context.webExtension.manifest }
        if let record = records[path] {
            if let cached = acceptedManifests[path], cached.revision == record.revision { return cached.manifest }
            let manifest = try? Self.validate(record.safari == nil ? codeStore.code(for: record) : codeStore.resources(for: record))
            acceptedManifests[path] = manifest.map { (record.revision, $0) }
            return manifest
        }
        return try? Self.validate(sourceFolder(for: path))
    }

    /// How Chrome would say it was installed: from the store, a folder, or an app.
    package func installType(of path: String) -> String {
        records[path]?.safari != nil || path.hasPrefix("/safari-extension/") ? "other"
            : storeSource(for: path) != nil ? "normal" : "development"
    }

    package func cancelOperation(_ path: String) {
        operations[path] = nil
        restoring[path]?.cancel()
        restoring[path] = nil
    }

    package func loadContext(_ context: WKWebExtensionContext, checkLifetime: @escaping @MainActor () throws -> Void) async throws {
        try checkLifetime()
        // Public data-record lookup omits custom extension origins. Clear only this
        // profile's in-memory resources after retiring the old context, so canonical
        // background, popup and worker imports use the accepted replacement bytes.
        // Cookies, disk cache, registrations and persistent storage are untouched.
        guard let store = controller.configuration.defaultWebsiteDataStore else {
            throw Failure("The extension profile store is unavailable. Retry before starting the extension.")
        }
        try await ExtensionBackgroundStartup.wait(start: { completion in
            store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {
                completion(nil)
            }
        }, check: checkLifetime)
        // The callback validates before resuming us; removal can run in that gap.
        try checkLifetime()
        try controller.load(context)
        // Settings it set apply again; an engine's voices are offered (ExtensionChromeSettings, ExtensionSpeech).
        ExtensionHooks.loaded(self, context)
    }

    package func unloadContext(_ context: WKWebExtensionContext) throws {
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

    package var invalidated = false
    package var restoring: [String: Task<Void, Never>] = [:]

    /// Profile deletion: `storage.local`/`.sync` live in the controller's own store, which
    /// neither the code store nor website data removal reaches.
    static func removePersistentData(for profileID: UUID) async {
        guard profileID != Profile.incognito.id else { return }
        let controller = hosts[profileID]?.controller ?? WKWebExtensionController(configuration:
            controllerIdentifier(for: profileID, dataDirectory: Store.overrideDirectory)
                .map(WKWebExtensionController.Configuration.init(identifier:)) ?? .default())
        // Stop installs and unload contexts first, so nothing writes after enumeration.
        forget(profileID)
        let records = await controller.dataRecords(ofTypes: persistentExtensionDataTypes)
        await controller.removeData(ofTypes: persistentExtensionDataTypes, from: records)
    }

    // Session storage belongs to the old context in memory. WebKit cannot query
    // or delete it after unload; a fresh context receives a fresh session store.
    // Only local/synchronized storage survives a removed Safari installation.
    package static let persistentExtensionDataTypes: Set<WKWebExtension.DataType> = [.local, .synchronized]

    package func publish(_ context: WKWebExtensionContext, at path: String) {
        revokeICloudStorageLeases(path)
        loaded.append((path, context))
        markUserScriptPages(context.baseURL.host ?? "", allowed: ExtensionUserScriptsAPI.isAllowed(path: path, profileID: profileID))
        userScripts.apply()
        if ExtensionFilterBridge.recognizes(context.webExtension) {
            filterBridges[ObjectIdentifier(context)] = ExtensionFilterBridge(profileID: profileID, context: context,
                background: backgroundViews.object(forKey: context), changed: { [weak self] in self?.objectWillChange.send() })
        }
        ICloudExtensionStorageAdapter.wake()
        scheduleWorkerIdentityUpdate()
    }

    /// A worker bootstrap is immutable for one native context. Recreate only MV3
    /// workers when the selection changes; see VaneExtensions' `restartStaleWorkers`.
    func scheduleWorkerIdentityUpdate() { ExtensionHooks.restartStaleWorkers(self) }

    private var userScriptHosts: Set<String> = []
    private var userScriptsFlag: WKUserScript?

    /// Pages of an extension the user let run user scripts get `chrome.userScripts`; others do not.
    /// The flag goes by host, as `markSafariPages`' does, and runs ahead of the stand-ins.
    func markUserScriptPages(_ host: String, allowed: Bool) {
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
    static let identifiersKey = "extensionIdentifiers"
    package static let namesKey = "extensionNames"
    package nonisolated static let disabledKey = "extensionDisabled"
    static let bookmarksKey = "extensionBookmarks"

    /// Per profile, so an extension installed in one profile is not loaded into another.
    static func key(for profileID: UUID) -> String {
        ProfileManager.defaultsKey(baseKey, profileID)
    }

    package var contextIdentifiers: [String: String] {
        get { UserDefaults.vane.dictionary(forKey: ProfileManager.defaultsKey(Self.identifiersKey, profileID)) as? [String: String] ?? [:] }
        set { UserDefaults.vane.set(newValue, forKey: ProfileManager.defaultsKey(Self.identifiersKey, profileID)) }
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
        if let existing = actionWindows[key], !existing.isClosed {
            context.performAction(for: shim(tab))
            existing.show()
            return
        }
        for presentation in Array(actionWindows.values) { presentation.close() }
        let shim = shim(tab)
        // Only an action that *has* a popup will ever ask for its anchor. Recording one for
        // an onClicked-only extension would leave it in the table with nothing to consume
        // it, and the next popup would come up on a button nobody pressed.
        if let view, context.action(for: shim)?.presentsPopup == true {
            anchors[ActionKey(context, tab)] = WeakView(view: view)
        }
        context.performAction(for: shim)
        if let action = context.action(for: shim), action.isEnabled, action.presentsPopup, let web = action.popupWebView {
            userAgent.track(web)
        }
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
    /// Weak, because the row that was clicked can be gone by then, and the fallback below
    /// is what that falls back to.
    private var anchors: [ActionKey: WeakView] = [:]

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

    private struct WeakView { weak var view: NSView? }

    private var icons: [ActionKey: NSImage] = [:]

    package func shim(_ tab: Tab?) -> (any WKWebExtensionTab)? {
        guard let tab, let store = store(holding: tab) else { return nil }
        return adapter(for: tab, in: store)
    }

    /// The Tab behind an action, when WebKit says which one it is about.
    private func subject(of action: WKWebExtension.Action) -> Tab? {
        (action.associatedTab as? ExtTab)?.tab
    }

    /// Everything remembered about one closed tab's buttons, across every extension. `sync`
    /// drops the tab's shim and its state in the same breath; without this the icon cache —
    /// and any anchor left by a popup that never opened — would grow by a row per closed tab
    /// for the life of the process.
    private func forget(tab id: Tab.ID) {
        icons = icons.filter { $0.key.tab != id }
        anchors = anchors.filter { $0.key.tab != id }
    }

    /// Everything remembered about one extension's buttons. `tab` of `.some(id)` forgets one
    /// tab's, `.some(nil)` the default action's, and `nil` the lot — which is what unloading
    /// an extension does.
    private func forget(_ context: WKWebExtensionContext, tab: Tab.ID??) {
        let id = ObjectIdentifier(context)
        guard case .some(let one) = tab else {
            icons = icons.filter { $0.key.context != id }
            anchors = anchors.filter { $0.key.context != id }
            return
        }
        icons[ActionKey(id, one)] = nil
        anchors[ActionKey(id, one)] = nil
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
        let allowed = visible(private: isPrivate)
        let live = loaded.filter { pair in allowed.contains { $0 === pair.context } }
        return ExtensionPins.visible(stored: pins, installed: live.map(\.path))
            .compactMap { path in live.first { $0.path == path }?.context }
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
    package var extensionHosts: Set<String> { Set(records.values.map { $0.identity.lowercased() }) }

    package func path(of context: WKWebExtensionContext) -> String? {
        loaded.first { $0.context === context }?.path
    }

    // MARK: UI

    package func chooseStoreInstall() {
        // After the calling button's action returns: see `StyledAlert.runModal`.
        Task { ExtensionHooks.chooseStoreInstall(self) }
    }

    package func chooseAndInstall(updating path: String? = nil) { ExtensionHooks.chooseAndInstall(self, path) }

    /// One modal for all three permission prompts. Returns what the user allowed.
    private func ask(_ context: WKWebExtensionContext, _ what: [String]) -> Bool {
        guard !what.isEmpty, !invalidated, installed.contains(where: { $0 === context }) else { return false }
        let allowed = ExtensionHooks.askAccess(context.webExtension.displayName, what)
        return allowed && !invalidated && installed.contains(where: { $0 === context })
    }

    // MARK: Adapters
    //
    // WebKit identifies tabs and windows by object identity, so an adapter has to be the
    // same object for as long as the Tab or TabStore it wraps is alive. Hence the tables.

    private var tabShims: [Tab.ID: ExtTab] = [:]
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
    private var tabState: [Tab.ID: String] = [:]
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

    private var syncScheduled = false

    /// URL and title changes arrive many times a navigation. Coalesce them into one `sync`
    /// on the next main-queue turn; structural changes still call `sync()` directly, which
    /// also takes over any scheduled one.
    func setNeedsSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.syncScheduled else { return }
                self.sync()
            }
        }
    }

    package func sync() {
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
        guard !loaded.isEmpty else { return }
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
            for (index, tab) in store.accessibleTabs.enumerated() {
                guard holders[ObjectIdentifier(tab)] === store, visited.insert(tab.id).inserted else { continue }
                let shim = adapter(for: tab, in: store)
                let position = (window: ObjectIdentifier(store), index: index)
                if announcedTabs.insert(tab.id).inserted {
                    controller.didOpenTab(shim)
                } else if let previous = tabPositions[tab.id], previous.window != position.window || previous.index != index {
                    controller.didMoveTab(shim, from: previous.index, in: windowShims[previous.window])
                }
                tabPositions[tab.id] = position
                let state = tab.title + "\u{0}" + (tab.currentURL?.absoluteString ?? "")
                    + "\u{0}" + (tab.loading ? "L" : "")
                let previous = tabState.updateValue(state, forKey: tab.id)
                if let previous, previous != state {
                    controller.didChangeTabProperties([.title, .URL, .loading], for: shim)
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
        }
        // A requested extension popup is a window only for its owner. Restore its
        // truthful focused-window identity after the browser-wide focus diff.
        for adapter in requestedWindows.values where adapter.presentation.window.isKeyWindow {
            adapter.presentation.context.didFocusWindow(adapter)
        }
    }

    // MARK: WKWebExtensionControllerDelegate

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        let browsers: [any WKWebExtensionWindow] = myStores
            .filter { context.hasAccessToPrivateData || !$0.isPrivate }
            .map { adapter(for: $0) }
        return browsers + requestedWindows.values.filter { $0.accessible(context) }
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        if let popup = requestedWindows.values.first(where: { $0.accessible(context) && $0.presentation.window.isKeyWindow }) { return popup }
        guard let store = myFocusedStore,
              context.hasAccessToPrivateData || !store.isPrivate else { return nil }
        return adapter(for: store)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        try requireActive(context)
        // Safari app extensions get Safari's APIs: the page flag only hides Vane's Chrome ones,
        // so their bridges refuse here too. The WebKit repairs (`fetch`, `ws.`) still answer.
        if isSafari(context), let url = configuration.url, url.host == context.baseURL.host,
           url.path.hasPrefix("/__vane_"), !ExtensionHooks.isWebKitRepair(url, context.baseURL) {
            throw Failure("Vane does not answer this for Safari app extensions.")
        }
        if let request = try ExtensionIdentityAPI.Request(configuration.url, base: context.baseURL) {
            throw Failure(ExtensionIdentityAPI.marker + (await authenticate(request, for: context)))
        }
        if try ExtensionHooks.sidePanelRequest(self, configuration.url, (configuration.parentTab as? ExtTab)?.tab,
                                               (configuration.window as? ExtWindow)?.store, context) {
            return nil
        }
        if let reply = await ExtensionHooks.answer(self, configuration.url, configuration.parentTab as? ExtTab, context) {
            throw Failure(reply)
        }
        if let request = ExtensionDebuggerAPI.Request(configuration.url, base: context.baseURL,
                                                      path: ExtensionTabGroupsAPI.bridgePath) {
            return try await ExtensionHooks.tabGroupsRequest(self, request, configuration.parentTab as? ExtTab,
                                                             configuration.window as? ExtWindow, context)
        }
        if let request = ExtensionDebuggerAPI.Request(configuration.url, base: context.baseURL) {
            defer { sweepIdleGroups() }
            return try await debugger.handle(request, tab: configuration.parentTab as? ExtTab, panels: sidePanels, for: context)
        }
        if let url = configuration.url, ExternalApps.isOwn(url.scheme) {
            throw Failure("Extensions cannot navigate to Vane’s internal URLs.")
        }
        // Local files are the user's to open: a tab an extension opened on Vane's own data
        // folder is one a file:/// grant could then read. Stricter than Chrome, which allows
        // it behind a per-extension "file URLs" switch Vane does not have.
        if configuration.url?.isFileURL == true { throw Failure("Extensions cannot open local files.") }
        if let requested = configuration.window {
            guard let store = (requested as? ExtWindow)?.store,
                  myStores.contains(where: { $0 === store }) else {
                throw Failure("The requested extension window is no longer open.")
            }
        }
        let store = (configuration.window as? ExtWindow)?.store ?? myFocusedStore ?? myStores.last
            ?? Windows.open(profile: ProfileManager.shared.profiles.first { $0.id == profileID })
        let tab = store.newBlankTab()
        if let url = configuration.url { tab.navigate(to: url) }
        if !configuration.shouldBeActive, let first = store.tabs.first { store.current = first.id }
        sync()
        return adapter(for: tab, in: store)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionWindow)? {
        try requireActive(context)
        guard !configuration.shouldBePrivate || context.hasAccessToPrivateData else {
            throw Failure("This extension does not have access to private windows.")
        }
        guard !configuration.tabURLs.contains(where: { ExternalApps.isOwn($0.scheme) }) else {
            throw Failure("Extensions cannot navigate to Vane’s internal URLs.")
        }
        guard !configuration.tabURLs.contains(where: \.isFileURL) else {
            throw Failure("Extensions cannot open local files.")
        }
        if configuration.windowType == .popup {
            guard !configuration.shouldBePrivate, configuration.windowState == .normal,
                  configuration.tabs.isEmpty, configuration.tabURLs.count == 1,
                  let url = configuration.tabURLs.first,
                  url.scheme == context.baseURL.scheme, url.host == context.baseURL.host,
                  url.port == context.baseURL.port, url.user == nil, url.password == nil,
                  let cfg = context.webViewConfiguration else {
                throw Failure("Extension popup windows support one page from the owning extension, without moved tabs or private/window-state changes.")
            }
            let parent = myFocusedStore ?? frontmostStore
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 500), configuration: cfg)
            userAgent.track(web)
            let presentation = ExtensionWindowPresentation(web: web, context: context,
                parentStore: parent, parentTab: nil, title: context.webExtension.displayName ?? "Extension",
                requestedFrame: configuration.frame) { [weak self] closed in
                    guard let self, let adapter = self.requestedWindows.removeValue(forKey: ObjectIdentifier(closed)) else { return }
                    if context.isLoaded {
                        context.didCloseTab(adapter.tab, windowIsClosing: true)
                        context.didCloseWindow(adapter)
                        self.sync()
                    }
                }
            presentation.openExternal = { [weak self, weak parent] url in
                guard let self, let store = parent ?? self.myFocusedStore ?? self.myStores.first else { return }
                store.newBlankTab().navigate(to: url)
            }
            configurePageUI(web, context: context, window: presentation.window)
            let adapter = ExtensionRequestedWindow(presentation)
            requestedWindows[ObjectIdentifier(presentation)] = adapter
            context.didOpenWindow(adapter)
            context.didOpenTab(adapter.tab)
            context.didActivateTab(adapter.tab, previousActiveTab: nil)
            web.load(URLRequest(url: url))
            presentation.show(focused: configuration.shouldBeFocused)
            return adapter
        }
        let store = Windows.open(isPrivate: configuration.shouldBePrivate,
                                 urls: configuration.tabURLs,
                                 profile: ProfileManager.shared.profiles.first { $0.id == profileID })
        if !configuration.frame.isNull, let window = store.window {
            window.setFrame(ExtensionWindowPresentation.normalizedFrame(configuration.frame, fallback: window.frame,
                                                                        screen: window.screen ?? NSScreen.main),
                            display: true)
        }
        sync()
        return adapter(for: store)
    }

    /// The options page lives at a `webkit-extension:` URL, and WebKit cancels those in any
    /// web view not built from `context.webViewConfiguration`. A Vane Tab builds its own
    /// configuration, so the page cannot go in a tab — it gets its own window instead.
    /// ponytail: separate window rather than tab-with-swapped-web-view. Upgrade path is the
    /// web-view swap Apple documents, once Tab can be told to adopt a foreign configuration.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor context: WKWebExtensionContext) async throws {
        try requireActive(context)
        guard let url = context.optionsPageURL, let cfg = context.webViewConfiguration else {
            // Silent before: the menu offered Options and nothing came up.
            NSLog("[vane] extension options did not open: %@",
                  context.optionsPageURL == nil ? "no options page" : "no web view configuration")
            return
        }
        if let existing = pages.first(where: { $0.context === context && $0.window.isVisible }) {
            Trace.note("options window reused")
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        present(url, cfg, context: context, title: context.webExtension.displayName ?? "Extension Options")
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext) async throws {
        // Taken first, whatever happens next: an anchor left in the table would come up
        // under the *next* popup, on a button nobody pressed.
        try requireActive(context)
        let tab = subject(of: action)
        let key = ActionKey(context, tab)
        let anchor = anchors.removeValue(forKey: key)?.view
        let name = context.webExtension.displayName ?? "An extension"
        guard let web = action.popupWebView else {
            throw Failure("“\(name)” has no popup to show.")
        }
        userAgent.track(web)
        let parent = tab.flatMap { store(holding: $0) }
            ?? myStores.first { $0.window === anchor?.window } ?? frontmostStore
        guard let parent else {
            throw Failure("There is no window open to show “\(name)”'s popup in.")
        }
        if let existing = actionWindows[key], existing.web === web { existing.show(); return }
        for presentation in Array(actionWindows.values) { presentation.close() }
        // An auto-hidden Little Vane or Peek bar stays up while its popup is in use (key):
        // a popup left behind the page must not hold the bar forever.
        weak let heldStore = parent
        var holding = false
        func hold(_ on: Bool) {
            guard on != holding else { return }
            holding = on
            heldStore?.barHeld += on ? 1 : -1
        }
        hold(true)
        let presentation = ExtensionWindowPresentation(web: web, context: context, action: action,
            parentStore: parent, parentTab: tab, title: name) { [weak self] closed in
                hold(false)
                if self?.actionWindows[key] === closed { self?.actionWindows[key] = nil }
            }
        actionWindows[key] = presentation
        // Install file selection after the compact owner and SDK-forwarding proxy
        // exist. The unused SDK popover is not this view's presentation owner.
        configurePageUI(web, context: context, window: presentation.window)
        presentation.focusChanged = { [weak self, weak presentation] in
            self?.sync()
            hold(presentation?.window.isKeyWindow == true)
        }
        presentation.show()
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
    func isSafari(_ context: WKWebExtensionContext) -> Bool { context.baseURL.host.map(safariHosts.contains) ?? false }

    package func notificationOwner(_ context: WKWebExtensionContext) -> String {
        "\(profileID)/\(context.uniqueIdentifier)"
    }

    package let fetchSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// `runtime.getContexts`: what this host shows of the extension. Tab and window IDs are
    /// WebKit's to give and unknown here: -1, as Chrome reports for windowless contexts.
    package func extensionContexts(_ context: WKWebExtensionContext) -> [[String: Any]] {
        let origin = context.baseURL.absoluteString.hasSuffix("/") ? String(context.baseURL.absoluteString.dropLast()) : context.baseURL.absoluteString
        var list: [[String: Any]] = []
        func add(_ type: String, _ url: URL?, _ owner: AnyObject, frameId: Int = 0) {
            var entry: [String: Any] = ["contextType": type, "contextId": String(UInt(bitPattern: ObjectIdentifier(owner).hashValue), radix: 16),
                                        "tabId": -1, "windowId": -1, "frameId": frameId, "incognito": false, "documentOrigin": origin]
            if let url { entry["documentUrl"] = url.absoluteString }
            list.append(entry)
        }
        if context.webExtension.hasBackgroundContent {
            let background = context.webExtension.manifest["background"] as? [String: Any]
            let path = (background?["service_worker"] ?? background?["page"]) as? String
            add("BACKGROUND", path.flatMap { URL(string: $0, relativeTo: context.baseURL)?.absoluteURL }, context, frameId: background?["service_worker"] != nil ? -1 : 0)
        }
        for panel in sidePanels where panel.context === context { add("SIDE_PANEL", panel.web.url ?? panel.page, panel) }
        if let document = offscreenDocuments[ObjectIdentifier(context)], document.loaded { add("OFFSCREEN_DOCUMENT", document.web.url, document.web) }
        for presentation in actionWindows.values where presentation.context === context { add("POPUP", presentation.web.url, presentation) }
        for adapter in requestedWindows.values where adapter.presentation.context === context {
            add("TAB", adapter.presentation.web.url, adapter.presentation)
        }
        for tab in myStores.flatMap(\.tabs) {
            if let url = tab.existingWeb?.url, url.scheme == context.baseURL.scheme, url.host == context.baseURL.host { add("TAB", url, tab) }
        }
        return list
    }

    // MARK: Web sign-in

    /// By flow: an extension may run several at once, as in Chrome.
    private var authFlows: [ObjectIdentifier: (context: WKWebExtensionContext, flow: ExtensionAuthFlow)] = [:]

    /// The ID Chrome would give a loaded extension: its store's, its `key`'s, else its own.
    /// Never the extension's word, which is only its manifest.
    package func chromeID(of context: WKWebExtensionContext, path: String?) -> (id: String, fromKey: Bool) {
        if let id = path.flatMap({ records[$0]?.store?.id }) { return (id.lowercased(), false) }
        if let id = ExtensionIdentityAPI.chromeID(storeID: nil, manifest: context.webExtension.manifest) { return (id, true) }
        return (context.uniqueIdentifier.lowercased(), false)
    }

    /// `identity.launchWebAuthFlow`'s answer: `resolve <url>` or `reject <Chrome's message>`.
    private func authenticate(_ request: ExtensionIdentityAPI.Request, for context: WKWebExtensionContext) async -> String {
        guard ExtensionIdentityAPI.declared(context.webExtension.manifest) else {
            return "reject This extension has not requested the identity permission."
        }
        let path = loaded.first { $0.context === context }?.path
        let (id, fromKey) = chromeID(of: context, path: path)
        // A folder's `key` can name any ID, another installed extension's included; its
        // redirect URL and the provider's trust in it stay that extension's.
        if fromKey, loaded.contains(where: { $0.context !== context && chromeID(of: $0.context, path: $0.path).id == id })
            || records.contains(where: { $0.key != path && $0.value.store?.id.lowercased() == id }) {
            return "reject This extension's key gives it another installed extension's ID."
        }
        let cfg = WKWebViewConfiguration()
        if let store = controller.configuration.defaultWebsiteDataStore { cfg.websiteDataStore = store }
        let name = context.webExtension.displayName ?? "Extension"
        let flow = ExtensionAuthFlow(request: request, redirectHost: ExtensionIdentityAPI.redirectHost(id),
                                     configuration: cfg, title: "Sign in for “\(name)”")
        userAgent.track(flow.web)
        flow.preparePopup = { [weak self] in self?.userAgent.track($0) }
        let key = ObjectIdentifier(flow)
        authFlows[key] = (context, flow)
        defer { authFlows[key] = nil }
        // WebKit ends the message with a period unless it has one; this one is the URL's end.
        do { return "resolve " + (try await flow.run(over: frontmostStore?.window)) + "." }
        catch { return "reject " + error.localizedDescription }
    }

    // MARK: Side panels
    //
    // ponytail: options and behaviour live as long as the loaded extension, not across
    // restarts. Persist them per installation if an extension sets them once in
    // `onInstalled` and never again.

    @Published package private(set) var sidePanels: [ExtensionSidePanel] = []
    /// `chrome.debugger` sessions; see ExtensionDebugger.swift.
    package private(set) lazy var debugger = ExtensionDebugger(profileID: profileID)
    /// How long an extension's group of driven tabs sits untouched before it is dissolved.
    var groupIdle: TimeInterval = 10 * 60
    private var idleSweep: Task<Void, Never>?
    /// Checks for finished sessions' groups once the debugger has been quiet for `groupIdle`.
    func sweepIdleGroups() {
        idleSweep?.cancel()
        idleSweep = Task { @MainActor [weak self] in
            guard let idle = self?.groupIdle, (try? await Task.sleep(for: .seconds(idle + 1))) != nil, let self else { return }
            tabGroups.dissolveIdle(used: debugger.used, after: groupIdle, contexts: installed)
        }
    }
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

    /// Live badges and icons. WebKit says when an extension has changed its action, so the
    /// pill's glyph and the popover's row redraw off that rather than off a timer.
    ///
    /// Two guards, because an extension counting in the background fires this per tab per
    /// tick and every bump rebuilds a `SiteControlModel` for each window's pill and any open
    /// popover: a change to a tab nobody is looking at is dropped outright, and the ones that
    /// survive are coalesced into a single bump per turn of the loop.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        guard installed.contains(where: { $0 === context }) else { return }
        let tab = subject(of: action)
        forget(context, tab: .some(tab?.id))
        guard drawn(tab) else { return }
        guard !bumpScheduled else { return }
        bumpScheduled = true
        Task { @MainActor in
            bumpScheduled = false
            SiteChanges.shared.bump()
        }
    }

    private var bumpScheduled = false

    /// Whether anybody can see this tab's action. It tests `current` and nothing else because
    /// only the current tab has a pill — a background tab's badge is drawn nowhere — and the
    /// default action (no tab) is what a pill with no tab draws, so that one counts too.
    private func drawn(_ tab: Tab?) -> Bool {
        guard let tab else { return true }
        return myStores.contains { $0.current == tab.id }
    }

    // Both methods are permanent: absence lets WebKit forward signed Safari
    // app sources through NSExtension. No native host is ever looked up here.
    package func webExtensionController(_ controller: WKWebExtensionController,
                                sendMessage _: Any, toApplicationWithIdentifier _: String?,
                                for context: WKWebExtensionContext) async throws -> Any? {
        if !invalidated, context.isLoaded {
            try? await nativeMessagingDenial.wait(contextID: ObjectIdentifier(context))
        }
        throw ExtensionNativeMessagingErrors.unavailable()
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                connectUsing _: WKWebExtension.MessagePort,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor [weak self, weak context] in
            if let self, let context, !self.invalidated, context.isLoaded {
                try? await self.nativeMessagingDenial.wait(contextID: ObjectIdentifier(context))
            }
            completionHandler(ExtensionNativeMessagingErrors.unavailable())
        }
    }

    #if DEBUG
    var nativeMessagingDeniedRequestCount: Int { nativeMessagingDenial.requestCount }
    #endif

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<WKWebExtension.Permission>, Date?) {
        let supported = permissions.filter { !ExtensionDiagnostics.unsupportedPermissions.contains($0.rawValue) }
        return ask(context, supported.map(\.rawValue)) ? (supported, nil) : ([], nil)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<URL>, Date?) {
        ask(context, urls.map(\.absoluteString)) ? (urls, nil) : ([], nil)
    }

    package func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?,
                                for context: WKWebExtensionContext) async -> (Set<WKWebExtension.MatchPattern>, Date?) {
        ask(context, patterns.map(\.string)) ? (patterns, nil) : ([], nil)
    }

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

    private var pages: [(context: WKWebExtensionContext, window: NSWindow)] = []
    private var actionWindows: [ActionKey: ExtensionWindowPresentation] = [:]
    private var requestedWindows: [ObjectIdentifier: ExtensionRequestedWindow] = [:]
    private var pageUI: [ObjectIdentifier: ExtensionPageUI] = [:]

    private func configurePageUI(_ web: WKWebView, context: WKWebExtensionContext,
                                 window: NSWindow) {
        pageUI = pageUI.filter { $0.value.hasView }
        let key = ObjectIdentifier(web)
        let delegate = pageUI[key] ?? ExtensionPageUI(web: web, context: context, isEnabled: { [weak self, weak context] in
            guard let self, let context else { return false }
            return !self.invalidated && context.isLoaded && self.installed.contains { $0 === context }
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
        for key in Array(pageUI.keys) where pageUI[key]?.context === context {
            pageUI.removeValue(forKey: key)?.invalidate()
        }
        for presentation in Array(actionWindows.values) where presentation.context === context { presentation.close() }
        for panel in sidePanels where panel.context === context { closeSidePanel(panel) }
        for entry in authFlows.values where entry.context === context { entry.flow.cancel() }
        sidePanelOptions = sidePanelOptions.filter { $0.key.context != ObjectIdentifier(context) }
        sidePanelsOnAction.remove(ObjectIdentifier(context))
        sidePanelGestures[ObjectIdentifier(context)] = nil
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

    private func requireActive(_ context: WKWebExtensionContext) throws {
        guard !invalidated, context.isLoaded,
              installed.contains(where: { $0 === context }) || candidates.values.contains(where: { $0 === context }) else {
            throw Failure("This extension is no longer enabled.")
        }
    }

    package func revokeRuntimeAccess(_ context: WKWebExtensionContext) {
        guard installed.contains(where: { $0 === context }) else { return }
        var retained = context.webExtension.requestedPermissions
        // This is installation-scoped compatibility approval, not a temporary
        // optional grant. Its separate disable control rebuilds the context.
        if let path = loaded.first(where: { $0.context === context })?.path,
           let record = records[path],
           ExtensionNativeMessagingErrors.isApproved(version: record.nativeMessagingErrorCompatibilityVersion,
               required: record.required, optional: record.optional, safari: record.safari != nil) {
            retained.insert(WKWebExtension.Permission(rawValue: "nativeMessaging"))
        }
        let patterns = context.webExtension.requestedPermissionMatchPatterns.union(context.webExtension.allRequestedMatchPatterns)
        context.grantedPermissions = context.grantedPermissions.filter { retained.contains($0.key) }
        context.grantedPermissionMatchPatterns = context.grantedPermissionMatchPatterns.filter { patterns.contains($0.key) }
        context.deniedPermissions = [:]
        context.deniedPermissionMatchPatterns = [:]
        for tab in tabShims.values { context.clearUserGesture(in: tab) }
        objectWillChange.send()
    }

    private func present(_ url: URL, _ cfg: WKWebViewConfiguration, context: WKWebExtensionContext, title: String) {
        // One span a step, so a slow options window says which step was slow.
        let web = Trace.span("options web view") {
            WKWebView(frame: NSRect(x: 0, y: 0, width: 780, height: 620), configuration: cfg)
        }
        userAgent.track(web)
        web.isInspectable = Settings.inspectorEnabled
        let window = Trace.span("options window") {
            let window = NSWindow(contentRect: web.frame,
                                  styleMask: [.titled, .closable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = title
            window.contentView = web
            configurePageUI(web, context: context, window: window)
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        Trace.span("options order front") { window.makeKeyAndOrderFront(nil) }
        pages.removeAll { !$0.window.isVisible }
        pages.append((context, window))
        Trace.span("options load") { _ = web.load(URLRequest(url: url)) }
    }

    /// Extensions speak web coordinates (origin top-left of the main screen); AppKit puts
    /// the origin at the bottom-left.
    // MARK: Offline check

    /// `check()` — everything here is pure: temp folders on disk and a throwaway defaults
    /// suite. No network, no real extension, no WebKit.
    package static func check() -> [(String, Bool)] {
        var results: [(String, Bool)] = []
        func expect(_ name: String, _ body: () throws -> Bool) {
            results.append((name, (try? body()) ?? false))
        }

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vane-extcheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        func folder(_ name: String, manifest: String?) -> URL {
            let dir = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let manifest {
                try? Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))
            }
            return dir
        }

        func rejects(_ url: URL) -> Bool {
            do { _ = try validate(url); return false } catch { return true }
        }

        let namedProfile = UUID()
        expect("the installed default profile keeps the default extension controller") {
            controllerIdentifier(for: ProfileManager.defaultID, dataDirectory: nil) == nil
        }
        expect("an installed named profile keeps its existing extension controller") {
            controllerIdentifier(for: namedProfile, dataDirectory: nil) == namedProfile
        }
        expect("a data-dir default profile gets an isolated extension controller") {
            controllerIdentifier(for: ProfileManager.defaultID, dataDirectory: "/tmp/vane-ext-a") != nil
        }
        expect("extension controller isolation is stable and directory-scoped") {
            let first = controllerIdentifier(for: ProfileManager.defaultID, dataDirectory: "/tmp/vane-ext-a")
            return first == controllerIdentifier(for: ProfileManager.defaultID, dataDirectory: "/tmp/vane-ext-a")
                && first != controllerIdentifier(for: ProfileManager.defaultID, dataDirectory: "/tmp/vane-ext-b")
        }

        let good = folder("good", manifest:
            #"{"manifest_version":3,"name":"Vane Test","version":"1.0"}"#)
        expect("a valid MV3 folder validates") { try validate(good)["name"] as? String == "Vane Test" }

        let mv2 = folder("mv2", manifest: #"{"manifest_version":2,"name":"Old","version":"1"}"#)
        expect("MV2 is still accepted") { _ = try validate(mv2); return true }

        expect("a folder with no manifest.json is rejected") { rejects(folder("empty", manifest: nil)) }
        expect("malformed JSON is rejected") { rejects(folder("junk", manifest: "{ not json")) }
        expect("a manifest with no name is rejected") {
            rejects(folder("noname", manifest: #"{"manifest_version":3,"version":"1"}"#))
        }
        expect("manifest_version 1 is rejected") {
            rejects(folder("mv1", manifest: #"{"manifest_version":1,"name":"Ancient"}"#))
        }
        expect("a file rather than a folder is rejected") {
            rejects(good.appendingPathComponent("manifest.json"))
        }
        expect("a folder that does not exist is rejected") {
            rejects(root.appendingPathComponent("nope"))
        }

        let suite = "vane-extcheck-\(UUID().uuidString)"
        defer { UserDefaults.dropScratchSuite(suite) }
        expect("a bookmarked folder round-trips through UserDefaults") {
            guard let defaults = UserDefaults(suiteName: suite) else { return false }
            return ScopedPaths.add(good, to: "folders", in: defaults)
                && ScopedPaths.paths("folders", in: defaults).count == 1
        }
        expect("the same folder is not bookmarked twice") {
            guard let defaults = UserDefaults(suiteName: suite) else { return false }
            _ = ScopedPaths.add(good, to: "folders", in: defaults)
            return ScopedPaths.paths("folders", in: defaults).count == 1
        }
        expect("removing a folder by path actually removes it") {
            guard let defaults = UserDefaults(suiteName: suite) else { return false }
            ScopedPaths.remove(path: good.path, from: "folders", in: defaults)
            return ScopedPaths.paths("folders", in: defaults).isEmpty
        }

        // Pure WebKit parsing, no extension and no network — proves the match-pattern type
        // the permission prompts hand around actually behaves.
        expect("<all_urls> matches an https page") {
            let all = try WKWebExtension.MatchPattern(string: "<all_urls>")
            return all.matches(URL(string: "https://example.com/x")!)
        }
        expect("a host pattern does not match another host") {
            let one = try WKWebExtension.MatchPattern(string: "https://example.com/*")
            return !one.matches(URL(string: "https://evil.test/")!)
        }

        return results
    }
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

private struct ActionAnchorView: NSViewRepresentable {
    let holder: ActionAnchor
    func makeNSView(context: Context) -> NSView {
        let view = AnchorView()
        holder.adopt(view)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Nothing but a rectangle for a popover to point at. It must be invisible to the mouse:
/// sitting in a SwiftUI `background` it is a real AppKit view, and a plain `NSView` hit-tests
/// to itself — which swallows the button's own mouseDown and lets whatever tap gesture is
/// wrapped around the button fire instead. Measured: with this returning `self`, clicking a
/// pinned glyph opened the pill's search bar rather than the extension.
private final class AnchorView: NSView {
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
        tab.navigate(to: url)
        completionHandler(nil)
    }

    package func title(for context: WKWebExtensionContext) -> String? { accessible ? tab?.title : nil }

    package func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { accessible && !(tab?.loading ?? false) }

    package func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard accessible, let tab, let store else { return false }
        return store.selection.isEmpty ? store.current == tab.id : store.selection.contains(tab.id)
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { accessible && (tab?.isPrivate ?? false) }

    /// activeTab is the permission almost every extension actually relies on.
    package func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { accessible }

    package func activate(for context: WKWebExtensionContext) async throws {
        guard accessible else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard let tab, let store else { return }
        store.current = tab.id
        store.window?.makeKeyAndOrderFront(nil)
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
        store.close(tab.id)
        ExtensionHost.host(for: store.profileID).sync()
    }

    package func duplicate(using configuration: WKWebExtension.TabConfiguration,
                   for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        guard accessible else { throw ExtensionHost.Failure("This tab is locked or closed.") }
        guard let store, let url = tab?.currentURL else { return nil }
        let copy = store.newBlankTab()
        copy.navigate(to: url)
        let host = ExtensionHost.host(for: store.profileID)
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
