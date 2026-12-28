import vane
import VaneAI
import VaneCore
import VaneExtensions
import VanePasswords
import Foundation
import CryptoKit
import Synchronization
import WebKit

/// Portable preferences are a positive allowlist. Security decisions, paths, bookmarks,
/// credentials, local sync controls and opaque WebKit databases never enter this adapter.
@MainActor package final class ICloudPreferencesAdapter: ICloudAdapter {
    package let categories: Set<ICloudCategory> = [.appearance, .readerPreferences, .search, .keyboardShortcuts,
        .portablePreferences, .siteSettings, .extensions]
    private let directory: URL
    private let defaults: UserDefaults
    private let profileIDs: @MainActor () -> [UUID]
    private let ensureProfile: @MainActor (UUID) throws -> Void
    private let parseExtension: @MainActor (URL) async throws -> WKWebExtension
    private let readExtensions: @Sendable (URL, [UUID], [String: ICloudItem]) throws -> [ICloudItem]
    /// The journal's baseline extension items for this capture; a memoised build is
    /// reused from here instead of keeping a second copy of every package.
    @TaskLocal static var extensionBaseline: [String: ICloudItem] = [:]
    /// Installed extensions the last apply could not update to the copy in iCloud. The capture
    /// that reads it back says nothing of them, so the older copy here is not sent as an edit.
    private var refused = Set<String>()
    private var updatesOwners: Bool { defaults === UserDefaults.vane && directory.standardizedFileURL == Store.directory.standardizedFileURL }

    init(directory: URL = Store.directory, defaults: UserDefaults = .vane,
         profileIDs: (@MainActor () -> [UUID])? = nil,
         ensureProfile: (@MainActor (UUID) throws -> Void)? = nil,
         parseExtension: (@MainActor (URL) async throws -> WKWebExtension)? = nil,
         readExtensions: (@Sendable (URL, [UUID], [String: ICloudItem]) throws -> [ICloudItem])? = nil) {
        self.directory = directory; self.defaults = defaults
        self.profileIDs = profileIDs ?? { ProfileManager.shared.profiles.map(\.id) }
        if let ensureProfile { self.ensureProfile = ensureProfile }
        else if profileIDs == nil { self.ensureProfile = { try ProfileManager.shared.ensureICloudProfile($0) } }
        else { self.ensureProfile = { _ in } }
        self.parseExtension = parseExtension ?? { try await WKWebExtension(resourceBaseURL: $0) }
        self.readExtensions = readExtensions ?? Self.readExtensionItems
    }

    private static let keys: [ICloudCategory: Set<String>] = [
        .appearance: ["showSpaceIconsInFooter", "searchBarVisibleRows", "searchBarTop", "searchBarAnimations",
            "pageTitlesInWindows", "uiAnimationSpeed.sidebar", "uiAnimationSpeed.tabList", "uiAnimationSpeed.tabClosing",
            "uiAnimationSpeed.surfaces", "uiAnimationSpeed.feedback", "uiAnimationSpeed.status"],
        .readerPreferences: ["readerFontSize", "readerSerif", "readerLineSpacing", "readerWidth"],
        .search: ["searchEngine", "searchSuggestions", "customSearchEngines", "homepage"],
        .keyboardShortcuts: ["keybindings.v1"],
        .portablePreferences: ["warnBeforeQuit", "restoreSession", "afterCrash", "stackSplits", "toastSeconds",
            "interactionSounds", "linkPreviews", "peekLinks", "libraryHoverCategory", "tabPreviews", "favouritePreviews",
            "favouritePreviews.github", "favouritePreviews.gmail", "favouritePreviews.calendar", "autoPiP",
            "externalLinks", "optionCommandClickLittleVane", "shiftClickPeek", "userAgent", "inspector",
            AIConnections.preferenceKey, "appleAI", "tidyTabs", "tidyPreview", "tidyDownloads", "tidyTitles", "instantLinks", "aiAssistant", AIChat.enabledKey,
            "askOnPage"],
        // Permissions, certificate exceptions and HTTPS bypasses remain local decisions.
        .siteSettings: ["siteZoom"]
    ]

    private var regularProfiles: [UUID] { Array(Set(profileIDs().filter { $0 != Profile.incognito.id })).sorted { $0.uuidString < $1.uuidString } }
    nonisolated private static func itemID(_ key: String, profile: UUID?) -> String { profile.map { $0.uuidString.lowercased() + "/" + key } ?? key }
    nonisolated private static func cloudIdentity(_ record: ExtensionCodeStore.Record, profile: UUID) -> String {
        ICloudExtensionIdentity.portableID(record, profile: profile)
    }
    private func key(_ item: ICloudItem) -> String? {
        guard Self.keys[item.category] != nil else { return nil }
        if let profile = item.profileID {
            guard item.category == .siteSettings, regularProfiles.contains(profile) else { return nil }
            let prefix = profile.uuidString.lowercased() + "/"
            guard item.id.hasPrefix(prefix) else { return nil }
            let key = String(item.id.dropFirst(prefix.count))
            return Self.keys[item.category]?.contains(key) == true ? key : nil
        }
        guard item.category != .siteSettings, Self.keys[item.category]?.contains(item.id) == true else { return nil }
        return item.id
    }

    package func capture(_ enabled: Set<ICloudCategory>) async throws -> [ICloudItem] {
        try ICloudApplyContext.check()
        var result: [ICloudItem] = []
        for category in enabled.intersection(categories).sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let keys = Self.keys[category] else { continue }
            if category == .siteSettings {
                for profile in regularProfiles {
                    let table = defaults.dictionary(forKey: ProfileManager.defaultsKey("siteZoom", profile)) ?? [:]
                    try Self.validatePreference(table, key: "siteZoom")
                    for host in table.keys.sorted() {
                        result.append(ICloudItem(category: .siteSettings,
                            id: Self.itemID("siteZoom/" + Self.digest(Data(host.utf8)), profile: profile), profileID: profile, parentID: nil,
                            fields: ["host": try Self.plist(host), "value": try Self.plist(table[host]!)]))
                    }
                }
                continue
            }
            let profiles: [UUID?] = category == .siteSettings ? regularProfiles.map(Optional.some) : [nil]
            for profile in profiles {
                for key in keys.sorted() {
                    let localKey = profile.map { ProfileManager.defaultsKey(key, $0) } ?? key
                    guard let object = defaults.object(forKey: localKey) else { continue }
                    let id = Self.itemID(key, profile: profile)
                    // A value other Macs can't use (a homepage that is a local file) stays on
                    // this one. It must not stop everything else from syncing.
                    let known = Self.extensionBaseline[ICloudIdentity.recordKey(category: category, id: id, profileID: profile)]
                    guard let value = try? Self.encodePreference(object, key: key, known: known) else {
                        result.append(.unsyncable(category: category, id: id, profileID: profile)); continue
                    }
                    result.append(ICloudItem(category: category, id: id, profileID: profile,
                        parentID: nil, fields: ["value": value]))
                }
            }
        }
        if enabled.contains(.extensions) {
            let reader = readExtensions, directory = directory, profiles = regularProfiles, baseline = Self.extensionBaseline
            let worker = Task.detached(priority: .utility) { try reader(directory, profiles, baseline) }
            let installed = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            try ICloudApplyContext.check()
            result += installed.map {
                refused.contains($0.key) ? .unsyncable(category: $0.category, id: $0.id, profileID: $0.profileID) : $0
            }
            refused = []
        }
        try ICloudApplyContext.check()
        guard result.reduce(0, { $0 + $1.fields.values.reduce(0) { $0 + $1.count } }) <= ICloudLimits.cycleBytes else {
            throw ICloudFailure.limitExceeded
        }
        return result
    }

    private struct PendingPreference {
        var item: ICloudItem
        var baseKey: String
        var deleted: Bool
        var host: String?
    }

    private func admitProfile(_ profile: UUID) throws -> Bool {
        guard profile != Profile.incognito.id else { return false }
        try ICloudApplyContext.check()
        if !regularProfiles.contains(profile) { try ensureProfile(profile) }
        return regularProfiles.contains(profile)
    }

    package func apply(_ items: [ICloudItem], deleted: [ICloudItem], enabled: Set<ICloudCategory>) async throws {
        try ICloudApplyContext.check()
        let shortcuts = defaults.data(forKey: Keybindings.storeKey)
        let agent = defaults.string(forKey: "userAgent"), inspector = defaults.object(forKey: "inspector") as? Bool
        var pending: [PendingPreference] = []
        // Validate the selected child before creating an opaque missing parent.
        for (rows, isDeletion) in [(items, false), (deleted, true)] {
            for item in rows where enabled.contains(item.category) && item.category != .extensions {
                if item.category == .siteSettings {
                    guard let profile = item.profileID, profile != Profile.incognito.id else { continue }
                    let (host, _) = try siteSetting(item)
                    if isDeletion {
                        guard regularProfiles.contains(profile) else { continue }
                    } else { guard try admitProfile(profile) else { continue } }
                    pending.append(PendingPreference(item: item, baseKey: "siteZoom", deleted: isDeletion, host: host))
                    continue
                }
                guard let base = key(item) else { continue }
                if !isDeletion {
                    guard Set(item.fields.keys) == ["value"], let data = item.fields["value"] else {
                        throw ICloudFailure.invalid("An iCloud preference contains unexpected fields.")
                    }
                    _ = try Self.decodePreference(data, key: base)
                }
                pending.append(PendingPreference(item: item, baseKey: base, deleted: isDeletion, host: nil))
            }
        }
        if enabled.contains(.extensions) {
            refused = []
            for item in items where item.category == .extensions {
                guard let profile = item.profileID, profile != Profile.incognito.id else { continue }
                let wasPresent = regularProfiles.contains(profile)
                do {
                    let package = try await Task.detached(priority: .utility) {
                        let package = try item.decode(ExtensionPackage.self)
                        try package.validate()
                        return package
                    }.value
                    try ICloudApplyContext.check()
                    if wasPresent && !regularProfiles.contains(profile) { throw CancellationError() }
                    guard item.id == Self.itemID(package.identity.lowercased(), profile: profile) else {
                        throw ICloudFailure.invalid("An iCloud extension has an inconsistent identity.")
                    }
                    guard try admitProfile(profile) else { continue }
                    try await importPackage(package, incoming: item, profile: profile)
                } catch {
                    // A Safari extension whose app is not on this Mac, or one its macOS cannot load.
                    try ICloudApplyContext.skip("an extension", error)
                    refused.insert(item.key)
                }
            }
            for item in deleted where item.category == .extensions {
                guard let profile = item.profileID, regularProfiles.contains(profile), profile != Profile.incognito.id else { continue }
                try ICloudApplyContext.check()
                try await removePackage(item.id, profile: profile)
            }
        }
        // Extension parsing yields. Re-read preferences and reconcile at the actual
        // write boundary, preserving edits made while those asynchronous owners ran.
        for write in pending {
            try ICloudApplyContext.check()
            let item = write.item
            if let profile = item.profileID, !regularProfiles.contains(profile) { throw CancellationError() }
            let local = item.profileID.map { ProfileManager.defaultsKey(write.baseKey, $0) } ?? write.baseKey
            if let host = write.host {
                var table = defaults.dictionary(forKey: local) as? [String: Double] ?? [:]
                if write.deleted { table.removeValue(forKey: host) }
                else {
                    let current: [String: Data] = try table[host].map {
                        ["host": try Self.plist(host), "value": try Self.plist($0)]
                    } ?? [:]
                    let patch = ICloudApplyContext.reconcile(item, current: current)
                    guard patch.fields["host"] != nil, patch.fields["value"] != nil else { continue }
                    table[host] = try siteSetting(patch).1
                }
                try ICloudApplyContext.check()
                if table.isEmpty { defaults.removeObject(forKey: local) }
                else { defaults.set(table, forKey: local) }
            } else if write.deleted {
                // Not syncable, as below: this Mac keeps its own.
                if let object = defaults.object(forKey: local),
                   (try? Self.encodePreference(object, key: write.baseKey)) == nil { continue }
                try ICloudApplyContext.check()
                if write.baseKey == AIConnections.preferenceKey {
                    let retained = try ICloudAIConnections.merge(AIConnections(), into: ICloudAIConnections.local(defaults))
                    defaults.set(try Self.json(retained), forKey: local)
                    if updatesOwners { AIHooks.settingsChanged() }
                } else {
                    defaults.removeObject(forKey: local)
                    if updatesOwners, write.baseKey == "appleAI" { AIHooks.settingsChanged() }
                }
            } else {
                var current: [String: Data] = [:]
                if let object = defaults.object(forKey: local) {
                    // Not syncable, as in `capture`: this Mac keeps its own.
                    guard let value = try? Self.encodePreference(object, key: write.baseKey,
                        known: ICloudApplyContext.baseline[item.key]) else { continue }
                    current = ["value": value]
                }
                let patch = ICloudApplyContext.reconcile(item, current: current)
                guard let value = patch.fields["value"] else { continue }
                let decoded = try Self.decodePreference(value, key: write.baseKey)
                try ICloudApplyContext.check()
                if write.baseKey == AIConnections.preferenceKey, let data = decoded as? Data {
                    let incoming = try JSONDecoder().decode(AIConnections.self, from: data)
                    let merged = try ICloudAIConnections.merge(incoming, into: ICloudAIConnections.local(defaults))
                    defaults.set(try Self.json(merged), forKey: local)
                    if updatesOwners { AIHooks.settingsChanged() }
                } else if updatesOwners, write.baseKey == "appleAI", let value = decoded as? NSNumber {
                    AIHooks.enabledBinding().wrappedValue = value.boolValue
                } else if value != current["value"] { // else it is here already, a homepage maybe as typed
                    defaults.set(decoded, forKey: local)
                }
            }
        }
        try ICloudApplyContext.check()
        if !pending.isEmpty, !defaults.synchronize() {
            throw ICloudFailure.storage("Portable preferences could not be saved. Pending iCloud changes have been retained.")
        }
        // Every sync applies every record: only a real change, or it undoes a shortcut being recorded.
        if updatesOwners, defaults.data(forKey: Keybindings.storeKey) != shortcuts {
            Keybindings.reloadICloudPreferences()
            rebuild()   // the menus hold the old keys
        }
        // Open tabs hold these two in their web views.
        if updatesOwners, defaults.string(forKey: "userAgent") != agent
            || defaults.object(forKey: "inspector") as? Bool != inspector {
            Settings.apply()
            rebuild()
        }
    }

    private static func plist(_ value: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
    }

    private func siteSetting(_ item: ICloudItem) throws -> (String, Double) {
        guard let profile = item.profileID, let hostData = item.fields["host"], let valueData = item.fields["value"],
              hostData.count <= ICloudLimits.inlineBytes, valueData.count <= ICloudLimits.inlineBytes,
              Set(item.fields.keys) == ["host", "value"],
              let host = try PropertyListSerialization.propertyList(from: hostData, format: nil) as? String,
              let zoom = try PropertyListSerialization.propertyList(from: valueData, format: nil) as? Double,
              item.id == Self.itemID("siteZoom/" + Self.digest(Data(host.utf8)), profile: profile) else {
            throw ICloudFailure.invalid("An iCloud site preference has invalid fields or identity.")
        }
        try Self.validatePreference([host: zoom], key: "siteZoom")
        return (host, zoom)
    }

    nonisolated private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// `known` is the shared copy, for what a local choice says nothing about (`portable`).
    private static func encodePreference(_ value: Any, key: String, known: ICloudItem? = nil) throws -> Data {
        var shared: AIConnections?
        if key == AIConnections.preferenceKey, let data = known?.fields["value"],
           let blob = try? PropertyListSerialization.propertyList(from: data, format: nil) as? Data {
            shared = try? JSONDecoder().decode(AIConnections.self, from: blob)
        }
        let value = try normalizedPreference(value, key: key, shared: shared)
        try validatePreference(value, key: key)
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        guard data.count <= ICloudLimits.inlineBytes else { throw ICloudFailure.limitExceeded }
        return data
    }
    private static func decodePreference(_ data: Data, key: String) throws -> Any {
        guard data.count <= ICloudLimits.inlineBytes else { throw ICloudFailure.limitExceeded }
        let value = try normalizedPreference(PropertyListSerialization.propertyList(from: data, format: nil), key: key)
        try validatePreference(value, key: key)
        return value
    }

    private static func json<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private struct ShortcutTable: Codable {
        var bindings: [String: Keybinding]?
        var priorities: [String: Keybindings.Priority]?
        var migrated: Int?
    }
    private static func normalizedPreference(_ value: Any, key: String, shared: AIConnections? = nil) throws -> Any {
        if key == AIConnections.preferenceKey, let data = value as? Data {
            guard data.count <= ICloudLimits.inlineBytes else { throw ICloudFailure.limitExceeded }
            return try Self.json(ICloudAIConnections.portable(JSONDecoder().decode(AIConnections.self, from: data), shared: shared))
        }
        // Re-encode typed blobs so future/unknown fields cannot smuggle paths, grants
        // or credentials through an otherwise allowlisted data-valued preference.
        // Settings' Homepage field stores what was typed ("example.com") until Return is
        // pressed; validation below wants a full http(s) address, so send the one it means.
        if key == "homepage", let string = value as? String, !string.isEmpty,
           URL(string: string)?.scheme == nil, let url = Search.address(string) {
            return url.absoluteString
        }
        if key == "customSearchEngines", let data = value as? Data {
            return try Self.json(JSONDecoder().decode([SearchEngine].self, from: data))
        }
        if key == "keybindings.v1", let data = value as? Data {
            var table = try JSONDecoder().decode(ShortcutTable.self, from: data)
            // Commands this version does not know stay in it: dropped, they would read as
            // shortcuts the user removed, here and then on the Mac that has them.
            table.migrated = max(table.migrated ?? 0, 0)
            return try Self.json(table)
        }
        return value
    }
    private static func validatePreference(_ value: Any, key: String) throws {
        var valid = false
        switch key {
        case "appleAI":
            valid = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case AIConnections.preferenceKey:
            if let data = value as? Data { _ = try ICloudAIConnections.portable(JSONDecoder().decode(AIConnections.self, from: data)); valid = true }
        case "siteZoom":
            if let values = value as? [String: Double] {
                valid = values.count <= 10_000 && values.allSatisfy { host, zoom in
                    !host.isEmpty && host.utf8.count <= 255 && !host.contains("/") && zoom.isFinite && (0.5...3).contains(zoom)
                }
            }
        case "customSearchEngines":
            if let data = value as? Data, let engines = try? JSONDecoder().decode([SearchEngine].self, from: data) {
                valid = engines.count <= 1000 && engines.allSatisfy {
                    $0.name.utf8.count <= 1000 && $0.id.utf8.count <= 1000 && $0.queryTemplate.contains("%s")
                        && ["http", "https"].contains($0.home?.scheme?.lowercased() ?? "") && $0.home?.user == nil && $0.home?.password == nil
                }
            }
        case "keybindings.v1":
            if let data = value as? Data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                valid = Set(object.keys).isSubset(of: ["bindings", "priorities", "migrated"])
                    && (object["bindings"] == nil || object["bindings"] is [String: Any])
                    && (object["priorities"] == nil || object["priorities"] is [String: Any])
            }
        case "homepage":
            if let string = value as? String {
                valid = string.isEmpty || URL(string: string).map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.user == nil && $0.password == nil } == true
            }
        default:
            if let string = value as? String { valid = string.utf8.count <= 16_384 && !string.hasPrefix("file:") && !string.hasPrefix("/") }
            else if let number = value as? NSNumber { valid = number.doubleValue.isFinite }
        }
        guard valid else { throw ICloudFailure.invalid("The portable preference “\(key)” has an unsupported value. Local settings have been retained.") }
    }

    struct SafariIdentity: Codable, Sendable {
        var appBundleID: String
        var extensionBundleID: String
        var teamID: String
        var signatureHash: String
        init(_ source: SafariExtensionSource) {
            appBundleID = source.appBundleID; extensionBundleID = source.extensionBundleID
            teamID = source.teamID; signatureHash = source.signatureHash
        }
        var source: SafariExtensionSource {
            SafariExtensionSource(appBundleID: appBundleID, extensionBundleID: extensionBundleID,
                teamID: teamID, appPath: "/Applications/ICloudHost.app", signatureHash: signatureHash)
        }
    }

    struct ExtensionPackage: Codable, Sendable {
        var identity: String
        var resources: [String: Data]
        var digests: [String: String]
        var safari: SafariIdentity?
        var storeID: String?
        func validate() throws {
            guard UUID(uuidString: identity) != nil, resources.count <= 20_000,
                  Set(resources.keys) == Set(digests.keys),
                  storeID.map(ChromeWebStore.validID) ?? true,
                  safari.map({ $0.source.isValid && resources.isEmpty && storeID == nil }) ?? !resources.isEmpty else {
                throw ICloudFailure.invalid("An iCloud extension package has invalid metadata.")
            }
            var bytes = 0
            for (path, data) in resources {
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard !path.isEmpty, path.utf8.count <= 2048, !path.contains("\\"),
                      parts.count <= 64, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
                      data.count <= ICloudLimits.assetBytes, digests[path] == Self.hash(data) else {
                    throw ICloudFailure.invalid("An iCloud extension resource is damaged or has an unsafe path.")
                }
                bytes += data.count
                guard bytes <= ICloudLimits.assetBytes else { throw ICloudFailure.limitExceeded }
            }
            if safari == nil { guard resources["manifest.json"] != nil else { throw ICloudFailure.invalid("The iCloud extension has no manifest.") } }
        }
        private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    }

    /// The regular files' sizes under `folder`, the bytes `resources(in:)` would read.
    nonisolated private static func resourceBytes(_ folder: URL) -> Int {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total = 0
        for case let url as URL in files {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += values.fileSize ?? 0
        }
        return total
    }

    nonisolated private static func extensionItem(_ record: ExtensionCodeStore.Record, profile: UUID,
                                                   store: ExtensionCodeStore) throws -> ICloudItem? {
        // File sizes first: a package that cannot sync is never read in full, on every sync.
        if record.safari == nil, resourceBytes(store.code(for: record)) > ICloudLimits.assetBytes / 16 * 9 { return nil }
        let resources = record.safari == nil ? try store.resources(in: store.code(for: record)) : [:]
        // Resources are base64-encoded into the item and again into its record, 16/9 of
        // their size at least. Past that they cannot sync; nil, before encoding them.
        guard resources.values.reduce(0, { $0 + $1.count }) <= ICloudLimits.assetBytes / 16 * 9 else { return nil }
        let identity = cloudIdentity(record, profile: profile)
        let package = ExtensionPackage(identity: identity, resources: resources,
            digests: resources.mapValues(digest), safari: record.safari.map(SafariIdentity.init),
            storeID: record.store?.id ?? record.iCloudStoreID)
        try package.validate()
        let item = ICloudItem(category: .extensions, id: itemID(identity, profile: profile), profileID: profile,
            parentID: nil, fields: try ICloudItem.encodedFields(package))
        try item.validate()
        return ICloudCloudRecordPayload.fits(item) ? item : nil
    }

    /// Digests of built extension items, keyed by store, profile and every record field the item
    /// uses. A record's revision folder is immutable, so its item only changes on install, update
    /// or removal; entries also expire after a day so a damaged revision is noticed eventually.
    /// Only the digest is kept: a hit reuses the journal's baseline item when it still matches.
    nonisolated private static let builtExtensionItems = Mutex<[String: (digest: String, built: Date)]>([:])

    /// Each Mac keeps its own Web Store installation up to date, so the copy in iCloud is
    /// replaced only by a newer version, not by every Mac's own in turn. A Safari extension is
    /// only named there, with the hash of one Mac's build of its app: any build will do.
    nonisolated private static func sharedCopy(_ item: ICloudItem, isCurrentFor record: ExtensionCodeStore.Record) -> Bool {
        guard record.store != nil || record.safari != nil, let package = try? item.decode(ExtensionPackage.self) else { return false }
        if let safari = record.safari { return package.safari?.source.matches(safari) == true }
        guard let mine = record.store?.id, package.storeID == mine else { return false }
        let manifest = package.resources["manifest.json"].flatMap { try? JSONSerialization.jsonObject(with: $0, options: .json5Allowed) }
        guard let version = (manifest as? [String: Any])?["version"] as? String else { return true }
        return version.compare(record.version, options: .numeric) != .orderedAscending
    }

    nonisolated static func fieldsDigest(_ fields: [String: Data]) -> String {
        var hash = SHA256()
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            for part in [Data(key.utf8), value] {
                withUnsafeBytes(of: UInt64(part.count).littleEndian) { hash.update(bufferPointer: $0) }
                hash.update(data: part)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func readExtensionItems(directory: URL, profiles: [UUID],
                                                       baseline: [String: ICloudItem]) throws -> [ICloudItem] {
        var result: [ICloudItem] = [], bytes = 0, seen: [String: (digest: String, built: Date)] = [:]
        let cached = builtExtensionItems.withLock { $0 }
        var complete = false
        // A finished pass drops removed records; an interrupted one only adds what it built.
        defer { builtExtensionItems.withLock { $0 = complete ? seen : $0.merging(seen) { $1 } } }
        for profile in profiles where profile != Profile.incognito.id {
            let store = ExtensionCodeStore(profileID: profile, directory: directory)
            for record in try store.portableRecords().values.sorted(by: { $0.identity < $1.identity }) {
                try Task.checkCancellation()
                let safari = record.safari.map { [$0.appBundleID, $0.extensionBundleID, $0.teamID, $0.signatureHash] } ?? []
                let key = ([directory.standardizedFileURL.path, profile.uuidString, cloudIdentity(record, profile: profile),
                    record.revision, record.store?.id ?? record.iCloudStoreID ?? ""] + safari).joined(separator: "\n")
                let item: ICloudItem
                let id = itemID(cloudIdentity(record, profile: profile), profile: profile)
                let recordKey = ICloudIdentity.recordKey(category: .extensions, id: id, profileID: profile)
                if let hit = cached[key], Date().timeIntervalSince(hit.built) < 86_400, hit.digest.isEmpty {
                    item = .unsyncable(category: .extensions, id: id, profileID: profile); seen[key] = hit
                } else if let hit = cached[key], Date().timeIntervalSince(hit.built) < 86_400,
                   let base = baseline[recordKey], base.parentID == nil, fieldsDigest(base.fields) == hit.digest {
                    item = base; seen[key] = hit
                } else if let built = try extensionItem(record, profile: profile, store: store) {
                    item = baseline[recordKey].flatMap { sharedCopy($0, isCurrentFor: record) ? $0 : nil } ?? built
                    seen[key] = (fieldsDigest(item.fields), Date())
                } else {
                    // Too large for one CloudKit record: it stays installed and does not sync.
                    item = .unsyncable(category: .extensions, id: id, profileID: profile); seen[key] = ("", Date())
                }
                bytes += item.fields.values.reduce(0) { $0 + $1.count }
                guard bytes <= ICloudLimits.cycleBytes else { throw ICloudFailure.limitExceeded }
                result.append(item)
            }
        }
        complete = true
        return result
    }

    private struct ExtensionSnapshot: Sendable {
        var key: String?
        var record: ExtensionCodeStore.Record?
        var item: ICloudItem?
        var unsyncable = false
    }

    nonisolated private static func readExtensionSnapshot(directory: URL, profile: UUID,
                                                         itemID: String) throws -> ExtensionSnapshot {
        let store = ExtensionCodeStore(profileID: profile, directory: directory)
        guard let entry = try store.portableRecords().first(where: {
            Self.itemID(cloudIdentity($0.value, profile: profile), profile: profile) == itemID
        }) else { return ExtensionSnapshot() }
        let item = try extensionItem(entry.value, profile: profile, store: store)
        return ExtensionSnapshot(key: entry.key, record: entry.value, item: item, unsyncable: item == nil)
    }

    /// Offline: a local package too large to sync reads as unsyncable, which keeps
    /// `removePackage` and `importPackage` from touching it.
    package nonisolated static func check() -> [(String, Bool)] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vane-adapter-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID(), store = ExtensionCodeStore(profileID: profile, directory: directory)
        func snapshot(bytes: Int) throws -> ExtensionSnapshot {
            let none = ExtensionAccess(permissions: [], sites: [])
            let record = ExtensionCodeStore.Record(identity: UUID().uuidString, revision: UUID().uuidString,
                sourcePath: "/check", name: "Check", version: "1", summary: "", required: none, optional: none, compatibility: [])
            let code = store.code(for: record)
            try FileManager.default.createDirectory(at: code, withIntermediateDirectories: true)
            let file = code.appendingPathComponent("manifest.json")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            try FileHandle(forWritingTo: file).truncate(atOffset: UInt64(bytes))
            try store.save(["/check-\(bytes)": record])
            return try readExtensionSnapshot(directory: directory, profile: profile,
                itemID: itemID(cloudIdentity(record, profile: profile), profile: profile))
        }
        // 18.6 MB raw is about 33.07 MB once encoded twice: just under the 32 MiB record limit.
        let large = try? snapshot(bytes: 20 * 1024 * 1024), edge = try? snapshot(bytes: 18_600_000),
            small = try? snapshot(bytes: 10)
        return [("a local extension too large for iCloud is kept from sync removal", large?.unsyncable == true && large?.item == nil),
                ("a local extension just under the record limit still syncs", edge?.unsyncable == false && edge?.item != nil),
                ("a small local extension still syncs", small?.unsyncable == false && small?.item != nil)]
    }

    private func checkProfile(_ profile: UUID) throws {
        try ICloudApplyContext.check()
        // A parent admitted before an await may have been retired locally. Never
        // call ensure here: late callbacks cannot recreate a removed profile.
        guard profile != Profile.incognito.id, regularProfiles.contains(profile) else { throw CancellationError() }
    }

    private func importPackage(_ package: ExtensionPackage, incoming: ICloudItem, profile: UUID) async throws {
        try checkProfile(profile)
        let store = ExtensionCodeStore(profileID: profile, directory: directory)
        let directory = directory
        let initial = try await Task.detached(priority: .utility) {
            try Self.readExtensionSnapshot(directory: directory, profile: profile, itemID: incoming.id)
        }.value
        try checkProfile(profile)
        // A local package too large to sync is never replaced by the copy in iCloud.
        if initial.unsyncable || initial.item?.fields == incoming.fields { return }
        // Nor is this Mac's own Web Store installation, which its reviewed updates come to
        // anyway: the copy would turn it off here on every update made on another Mac.
        if let installed = initial.record?.store?.id, installed == package.storeID { return }
        let stage: ExtensionCodeStore.Stage
        let manifestRoot: URL
        let safari: SafariExtensionSource?
        if let identity = package.safari {
            let candidate = try await identity.source.resolve()
            try checkProfile(profile)
            if let accepted = initial.record?.safari, accepted.matches(candidate.source),
               accepted.signatureHash == candidate.source.signatureHash { return }
            stage = try await Task.detached(priority: .utility) {
                try store.stage(candidate.bundleURL, appExtension: true)
            }.value
            manifestRoot = stage.url.appendingPathComponent("extension.appex/Contents/Resources")
            safari = candidate.source
        } else {
            stage = try await Task.detached(priority: .utility) {
                let temporary = directory.appendingPathComponent("ICloudExtension-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: temporary) }
                for (path, data) in package.resources {
                    try Task.checkCancellation()
                    let destination = temporary.appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700])
                    try data.write(to: destination, options: [.atomic])
                }
                return try store.stage(temporary)
            }.value
            manifestRoot = stage.url
            safari = nil
        }
        var committed = false
        defer { if !committed { store.discard(stage) } }
        try checkProfile(profile)
        let manifest = try ExtensionHost.validate(manifestRoot)
        try ExtensionDiagnostics.validateResources(manifest, in: manifestRoot)
        // Parsing produces declarations without loading a context or executing code.
        let ext = try await parseExtension(manifestRoot)
        try checkProfile(profile)
        let current = try await Task.detached(priority: .utility) {
            try Self.readExtensionSnapshot(directory: directory, profile: profile, itemID: incoming.id)
        }.value
        try checkProfile(profile)
        guard !current.unsyncable else { return }
        let patch = ICloudApplyContext.reconcile(incoming, current: current.item?.fields ?? [:])
        // Package bytes and their digests are one safety boundary. A local package
        // edit during parsing wins as a whole, rather than mixing its code with a
        // remote manifest or source identity.
        guard patch.fields == incoming.fields else { return }
        if let baseline = ICloudApplyContext.baseline[incoming.key],
           baseline.fields != (current.item?.fields ?? [:]) { return }
        var records = try store.records()
        let existing = records.first { entry in
            Self.itemID(Self.cloudIdentity(entry.value, profile: profile), profile: profile) == incoming.id
        }
        // A writer can replace the index while the detached snapshot is finishing.
        // Never publish over that newer accepted revision or discard unrelated rows.
        guard existing?.key == current.key,
              existing?.value.revision == current.record?.revision,
              existing?.value.identity == current.record?.identity else { return }
        let path = safari?.key ?? (existing?.value.store == nil ? existing?.key : nil)
            ?? "/icloud-extension/" + package.identity.lowercased()
        try checkProfile(profile)
        // On here, and approved for all this version needs: it stays on, as in any other update.
        let required = ExtensionAccess(ext), disabledKey = ProfileManager.defaultsKey(ExtensionHost.disabledKey, profile)
        let isOn = safari == nil && existing?.key == path && !(defaults.stringArray(forKey: disabledKey) ?? []).contains(path)
        let approved = ExtensionConsent.saved(for: URL(fileURLWithPath: path), profileID: profile, in: defaults)
        let staysOn: Bool = isOn && (approved.map { required.additions(over: $0).isEmpty } ?? false)
        if updatesOwners { try ExtensionHost.prepareICloudImport(profileID: profile, identity: existing?.value.identity ?? package.identity) }
        var record = ExtensionCodeStore.Record(identity: existing?.value.identity ?? package.identity, revision: stage.revision,
            sourcePath: safari?.appPath ?? stage.url.path,
            name: ext.displayName ?? "Synced extension", version: ext.version ?? "Unknown", summary: ext.displayDescription ?? "",
            required: required, optional: ExtensionAccess(permissions: Set(ext.optionalPermissions.map(\.rawValue)),
                sites: Set(ext.optionalPermissionMatchPatterns.map(\.string))), compatibility: ExtensionDiagnostics.limitations(manifest, extension: ext),
            safari: safari, iCloudIdentity: package.identity, iCloudStoreID: package.storeID)
        // The receiving device owns the web origin and installation order, not the sender.
        record.usesSafariWebExtensionScheme = existing == nil ? safari == nil : existing?.value.usesSafariWebExtensionScheme
        record.storeHostSuffix = existing?.value.storeHostSuffix
        record.installedAt = existing == nil ? Date() : existing?.value.installedAt
        if staysOn { record.integratedCapabilities = existing?.value.integratedCapabilities }
        if safari == nil {
            record.nativeMessagingErrorCompatibilityVersion = ExtensionNativeMessagingErrors.retainedVersion(from: existing?.value,
                for: record.required, optional: record.optional)
        }
        if let existing, existing.key != path {
            records.removeValue(forKey: existing.key)
            try checkProfile(profile)
            ExtensionConsent.remove(for: URL(fileURLWithPath: existing.key), profileID: profile, in: defaults)
        }
        records[path] = record
        var disabled = Set(defaults.stringArray(forKey: disabledKey) ?? [])
        if staysOn { disabled.remove(path) } else { disabled.insert(path) }
        try checkProfile(profile)
        defaults.set(disabled.sorted(), forKey: disabledKey)
        if !staysOn { ExtensionConsent.remove(for: URL(fileURLWithPath: path), profileID: profile, in: defaults) }
        guard defaults.synchronize() else { throw ICloudFailure.storage("The inactive extension could not be saved. Pending iCloud changes have been retained.") }
        try checkProfile(profile)
        try store.save(records)
        committed = true
        if let existing, existing.key != path {
            ExtensionHost.retireICloudPath(existing.key, replacingWith: path, identity: record.identity, profile: profile, defaults: defaults)
        }
        if updatesOwners {
            try ExtensionHost.reloadICloudInstallations(profileID: profile)
            let host = ExtensionHost.running(for: profile)
            // The user scripts it registered go with the old version, as in any other update.
            if let host, existing?.value.version != record.version {
                let kept = host.userScripts.saved(path)
                if !kept.scripts.isEmpty { try host.userScripts.save(path, scripts: [], worlds: kept.worlds) }
            }
            if staysOn { host?.begin(path) }
        }
    }

    private func removePackage(_ itemID: String, profile: UUID) async throws {
        try checkProfile(profile)
        let directory = directory
        let local = try await Task.detached(priority: .utility) {
            try Self.readExtensionSnapshot(directory: directory, profile: profile, itemID: itemID)
        }.value
        try checkProfile(profile)
        // A package that fails `ICloudCloudRecordPayload.fits` was never in iCloud, so no deletion
        // there is of this copy.
        guard !local.unsyncable else { return }
        let store = ExtensionCodeStore(profileID: profile, directory: directory)
        var records = try store.records()
        // Only the revision the snapshot read: a large install during the await stays.
        guard let existing = records.first(where: { $0.key == local.key && $0.value.revision == local.record?.revision }) else { return }
        if updatesOwners { try ExtensionHost.prepareICloudImport(profileID: profile, identity: existing.value.identity) }
        records.removeValue(forKey: existing.key)
        try checkProfile(profile)
        try store.save(records)
        ExtensionConsent.remove(for: URL(fileURLWithPath: existing.key), profileID: profile, in: defaults)
        ExtensionHost.retireICloudPath(existing.key, replacingWith: nil, identity: existing.value.identity, profile: profile, defaults: defaults)
        if updatesOwners { try ExtensionHost.reloadICloudInstallations(profileID: profile) }
        // The copy another Mac sent, still beside the Web Store one just removed.
        try await removePackage(itemID, profile: profile)
    }
}
