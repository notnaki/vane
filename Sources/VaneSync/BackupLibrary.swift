import vane
import VaneAI
import VaneBlocker
import VaneCore
import VanePasswords
import VaneSpaceTools
import Foundation
import Darwin

struct BackupPreview: Sendable {
    struct ProfileSummary: Identifiable, Sendable {
        var id: UUID
        var name: String
        var spaces: Int
        var tabs: Int
        var bookmarks: Int
        var history: Int
        var easels: Int
        var readingQueue = 0
    }
    var profiles: [ProfileSummary]
    var settings: Int
    var hasExternalFolders: Bool
    var spaces: Int { profiles.reduce(0) { $0 + $1.spaces } }
    var tabs: Int { profiles.reduce(0) { $0 + $1.tabs } }
    var bookmarks: Int { profiles.reduce(0) { $0 + $1.bookmarks } }
    var history: Int { profiles.reduce(0) { $0 + $1.history } }
    var easels: Int { profiles.reduce(0) { $0 + $1.easels } }
    var readingQueue: Int { profiles.reduce(0) { $0 + $1.readingQueue } }
}

/// A capture is accepted only if every owned file and preference has the same
/// generation before and after its reads. All snapshot/validation work runs on a
/// worker; concurrent saves cause a retry rather than a mixed-generation backup.
/// UserDefaults supports concurrent access; no mutable UI model crosses this boundary.
package struct BackupLibrary: @unchecked Sendable {
    package let directory: URL
    let defaults: UserDefaults
    let domain: String
    package init(directory: URL, defaults: UserDefaults, domain: String) {
        self.directory = directory; self.defaults = defaults; self.domain = domain
    }
    struct Profiles: Codable { var profiles: [Profile]; var activeID: UUID }

    static func isLocalPreference(_ key: String) -> Bool {
        key.hasPrefix("backup.") || key.hasPrefix("icloud.") || key.hasPrefix("extensionFilterBridge.")
            || ["blockerLastGoodList", "blockerLastGoodSnapshot", "midiPortSecret", "firstLaunchWelcome", "lastLaunchedVersion",
                PasswordSeal.stampedKey, PasswordSeal.replacedKey, WebApps.recordsKey].contains(key)
    }
    private static func isRememberedSecurityDecision(_ key: String) -> Bool {
        if ["certException.", "sitePermission.", "externalApp.", "linkHandler.", "serialPort.", "hidDevice.", "usbDevice.", "bluetoothDevice.",
            ExtensionDebuggerAPI.backgroundKey + "."].contains(where: { key.hasPrefix($0) }) { return true }
        // Turning password authentication off asks for it first; a restored file must not
        // do it without asking. Dropped, so the restore leaves it on (the default).
        if key == PasswordFillGate.requiredKey || key == PasswordsHooks.paneLockRequiredKey { return true }
        // Agent control is turned on by hand on this Mac only; dropped, so a restore leaves it off.
        if key == ControlHooks.allowKey { return true }
        return [HTTPSOnly.exceptionsKey, ExtensionConsent.baseKey].contains { isProfileKey(key, base: $0) }
    }
    /// Per-profile key for `base`: the base itself, or the base with a profile's suffix.
    private static func isProfileKey(_ key: String, base: String) -> Bool {
        if key == base { return true }
        guard key.hasPrefix(base + "-"),
              let profileID = UUID(uuidString: String(key.dropFirst(base.count + 1))) else { return false }
        return key == ProfileManager.defaultsKey(base, profileID)
    }
    /// What this Mac's extensions have set or been allowed: settings they hold, their
    /// per-site content rules, menu items and alarms, user scripts and whether they may run, sites they are off on, and which are turned
    /// off. A restore keeps this Mac's values rather than taking the file's, even though
    /// the backup carries the extension list itself. The turned-off lists, of extensions and of
    /// sites one is off on, are the exception: each becomes both lists together, so a restore
    /// never turns anything back on and keeps off everything either side had off.
    static let localExtensionStateKeys = ["extensionSettings", "extensionContentSettings", "extensionStartup", "extensionUserScriptsAllowed",
                                          ExtensionUserScriptsAPI.storeKey, ExtensionHost.disabledKey, ExtensionHost.deniedSitesKey]
    private static func isLocalExtensionState(_ key: String) -> Bool {
        localExtensionStateKeys.contains { isProfileKey(key, base: $0) }
    }
    /// What extensions hold themselves, their settings and user scripts: a restore ignores it, so a
    /// backup leaves it out. The turned-off lists stay in: a restore joins them with this Mac's.
    private static func isExtensionData(_ key: String) -> Bool {
        isLocalExtensionState(key) && ![ExtensionHost.disabledKey, ExtensionHost.deniedSitesKey].contains { isProfileKey(key, base: $0) }
    }
    /// Which sites and usernames have saved logins: passwords stay out of backups, so the
    /// list of them does too. And which sites sent HSTS, a list of sites visited. A restore
    /// keeps this Mac's.
    static let savedLoginIndexKeys = ["passwordsLastUsed", "passwordsNeverSaved", CertificateTrust.hstsKey]
    static func isSavedLoginIndex(_ key: String) -> Bool {
        savedLoginIndexKeys.contains { isProfileKey(key, base: $0) }
    }
    func currentPreferences(includeLocal: Bool = false) throws -> Data {
        let all = defaults.persistentDomain(forName: domain) ?? [:]
        let kept = includeLocal ? all : all.filter {
            !Self.isLocalPreference($0.key) && !Self.isSavedLoginIndex($0.key) && !Self.isExtensionData($0.key)
        }
        return try PropertyListSerialization.data(fromPropertyList: kept, format: .binary, options: 0)
    }
    func applyPreferences(_ data: Data, includeLocal: Bool = false) throws {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw BackupError.invalid("Invalid preferences.")
        }
        var incoming = includeLocal ? values : values.filter {
            !Self.isLocalPreference($0.key) && !Self.isRememberedSecurityDecision($0.key) && !Self.isLocalExtensionState($0.key)
                && !Self.isSavedLoginIndex($0.key)
        }
        if !includeLocal {
            var connections = try aiConnections(incoming)
            let local = defaults.data(forKey: AIConnections.preferenceKey)
                .flatMap { try? JSONDecoder().decode(AIConnections.self, from: $0) } ?? AIConnections()
            for index in connections.connections.indices {
                var connection = connections.connections[index]
                if let old = local.connections.first(where: { $0.id == connection.id }),
                   old.credentialEndpointScope == connection.credentialEndpointScope {
                    connection.legacyCredentialAccount = old.legacyCredentialAccount
                    connection.credentialUsesEndpointScope = old.credentialUsesEndpointScope
                    connection.registration = old.registration
                } else {
                    // Even a known orphaned Keychain slot must remain inaccessible to
                    // an imported definition. A fresh identity has no saved credential.
                    let oldID = connection.id
                    connection.id = UUID()
                    connection.legacyCredentialAccount = nil
                    connection.credentialUsesEndpointScope = true
                    connection.registration = nil
                    for feature in AIFeature.allCases where connections.connection(for: feature)?.id == oldID {
                        connections.route(feature, to: connection.id)
                    }
                }
                connections.connections[index] = connection
            }
            // Write only what the backup carried (or its materialized legacy settings);
            // an absent key restores as absent.
            if incoming[AIConnections.preferenceKey] != nil || !connections.connections.isEmpty {
                incoming[AIConnections.preferenceKey] = try JSONEncoder().encode(connections)
            }
            // A backup can carry code, but cannot grant permission to run it in the
            // destination profile. Exact rollback retains the user's original approval.
            let boostKey = SiteBoostStore.key(ProfileManager.defaultID)
            for (key, value) in incoming where key == boostKey || key.hasPrefix(boostKey + "-") {
                guard let data = value as? Data,
                      let records = try? JSONDecoder().decode([String: SiteBoost].self, from: data) else { continue }
                incoming[key] = try JSONEncoder().encode(records.mapValues { value in
                    var boost = value.sanitized
                    boost.scriptEnabled = false
                    if !boost.css.isEmpty { boost.cssEnabled = false }
                    return boost
                })
            }
            for (key, value) in defaults.persistentDomain(forName: domain) ?? [:]
            where Self.isLocalPreference(key) || Self.isLocalExtensionState(key) || Self.isSavedLoginIndex(key) {
                incoming[key] = value
            }
            for (key, value) in values where Self.isProfileKey(key, base: ExtensionHost.disabledKey) {
                guard let fromFile = value as? [String] else { continue }
                let local = incoming[key] as? [String] ?? []
                incoming[key] = Set(local + fromFile).sorted()
            }
            for (key, value) in values where Self.isProfileKey(key, base: ExtensionHost.deniedSitesKey) {
                guard let fromFile = value as? [String: [String]] else { continue }
                let local = incoming[key] as? [String: [String]] ?? [:]
                incoming[key] = local.merging(fromFile) { Set($0 + $1).sorted() }
            }
        }
        // Only the addresses of the lists: `FilterSubscriptions` adds and fetches them once Vane starts.
        if !includeLocal, let lists = incoming.removeValue(forKey: FilterSubscriptions.backupKey) {
            incoming[FilterSubscriptions.restoredKey] = lists
        }
        defaults.setPersistentDomain(incoming, forName: domain)
        guard defaults.synchronize() else { throw BackupError.storage("Could not persist restored settings.") }
    }
    private func aiConnections(_ preferences: [String: Any]) throws -> AIConnections {
        var state = AIConnections()
        if let value = preferences[AIConnections.preferenceKey] {
            guard let data = value as? Data,
                  let decoded = try? JSONDecoder().decode(AIConnections.self, from: data),
                  decoded.connections.count <= 256,
                  Set(decoded.connections.map(\.id)).count == decoded.connections.count else {
                throw BackupError.invalid("Invalid saved AI connections.")
            }
            state = decoded
        } else if let provider = AIProvider(rawValue: preferences["aiProvider"] as? String ?? ""),
                  provider != .apple, provider != .chatGPT {
            // Materialize old settings here so the normal legacy migration cannot
            // select a preexisting provider credential after restore.
            var connection = AIConnection(provider: provider)
            connection.baseURL = provider == .custom ? preferences["aiBaseURL"] as? String ?? "" : provider.baseURL
            connection.model = preferences["aiModel." + provider.rawValue] as? String ?? provider.defaultModel
            state.connections = [connection]
            for feature in [AIFeature.tabTitles, .tabGroups, .downloads] { state.route(feature, to: connection.id) }
        }
        return state
    }
    func ownedNames(includeJournals: Bool = false) throws -> [String] {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw BackupError.storage("Vane's data folder is not a regular directory.")
        }
        var names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { includeJournals ? BackupPaths.isOriginal($0) : BackupPaths.isOwned($0) }
        let lists = directory.appendingPathComponent("FilterLists")
        if FileManager.default.fileExists(atPath: lists.path) {
            let values = try lists.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw BackupError.storage("FilterLists is not a regular directory.") }
            names += try FileManager.default.contentsOfDirectory(atPath: lists.path)
                .map { "FilterLists/" + $0 }.filter(BackupPaths.isOwned)
        }
        names += try ReadingQueueFiles.ownedNames(in: directory)
        return names.sorted()
    }
    func capture(reason: BackupReason, allowDamaged: Bool = false,
                 checkpoint: () throws -> Void = {}) throws -> BackupArchive {
        for _ in 0..<3 {
            let before = try generations()
            let preferences = try currentPreferences()
            let archive: BackupArchive
            do { archive = try captureUnchecked(reason: reason, allowDamaged: allowDamaged) }
            catch {
                // A file replaced during the read can temporarily be absent or fail
                // decoding. Retry only a proven concurrent save; preserve real errors.
                if (try? generations()) != before { continue }
                throw error
            }
            try checkpoint()
            guard try generations() == before,
                  try equivalentPreferences(preferences, currentPreferences()),
                  try equivalentPreferences(preferences, archive.preferences) else { continue }
            return archive
        }
        throw BackupError.storage("Your library changed while it was being backed up. Try again after the current changes finish saving.")
    }
    private struct Generation: Equatable {
        var device: Int32
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int
        var changedSeconds: Int
        var changedNanoseconds: Int
    }
    private func generations() throws -> [String: Generation] {
        var result: [String: Generation] = [:]
        for name in try ownedNames(includeJournals: true) {
            // Opening read-only SQLite can rebuild the transient shared-memory index.
            // Committed data lives in the database and WAL, which are both tracked.
            guard !name.hasSuffix(".db-shm") else { continue }
            var value = stat()
            guard lstat(directory.appendingPathComponent(name).path, &value) == 0 else { throw BackupIO.posixError() }
            guard value.st_mode & S_IFMT == S_IFREG else { throw BackupError.storage("A saved library file is not a regular file.") }
            result[name] = Generation(device: value.st_dev, inode: value.st_ino, size: value.st_size,
                modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec)
        }
        return result
    }
    private func equivalentPreferences(_ lhs: Data, _ rhs: Data) throws -> Bool {
        let left = try PropertyListSerialization.propertyList(from: lhs, format: nil) as AnyObject
        let right = try PropertyListSerialization.propertyList(from: rhs, format: nil) as AnyObject
        return (left as? NSDictionary)?.isEqual(right) == true
    }
    private func captureUnchecked(reason: BackupReason, allowDamaged: Bool) throws -> BackupArchive {
        let names = try ownedNames()
        // Even a read-only SQLite connection can rebuild its shared-memory file.
        // Preserve raw companions before attempting any snapshot of damaged data.
        var originals: [BackupArchive.File] = []
        if allowDamaged {
            var budget = BackupCodec.limit
            for name in try ownedNames(includeJournals: true) {
                let data = try BackupIO.read(directory.appendingPathComponent(name))
                guard data.count <= budget else { throw BackupError.tooLarge }
                budget -= data.count
                originals.append(.init(name: name, data: data))
            }
        }
        var files: [BackupArchive.File] = [], damage: [String] = []
        var remaining = BackupCodec.limit
        for name in names {
            let url = directory.appendingPathComponent(name)
            let data: Data
            if name.hasSuffix(".db") {
                do {
                    data = try allowDamaged
                        ? BackupSQLite.snapshot(originals: originals, database: name)
                        : BackupSQLite.snapshotPreservingSource(at: url)
                }
                catch {
                    guard allowDamaged else { throw error }
                    data = try BackupIO.read(url)
                    damage.append("\(name): \(error.localizedDescription)")
                }
            } else { data = try BackupIO.read(url) }
            guard data.count <= remaining else { throw BackupError.tooLarge }
            remaining -= data.count
            files.append(.init(name: name, data: data))
        }
        let preferences = try currentPreferences()
        guard preferences.count <= remaining else { throw BackupError.tooLarge }
        var archive = BackupArchive(preferences: preferences, files: files, reason: reason)
        do { _ = try validate(archive) }
        catch {
            guard allowDamaged else { throw error }
            damage.append(error.localizedDescription)
        }
        if !damage.isEmpty {
            // A damaged point is evidence rather than an installable snapshot.
            // Keep exact database bytes and journals after transaction cleanup.
            guard BackupCodec.withinLimit([preferences.count] + originals.map { $0.data.count }) else { throw BackupError.tooLarge }
            archive.files = originals
            archive.damage = damage.joined(separator: "\n")
        }
        return archive
    }
    func validate(_ archive: BackupArchive) throws -> BackupPreview {
        try BackupCodec.validate(archive)
        if let damage = archive.damage { throw BackupError.invalid("This recovery point contains damaged originals. \(damage)") }
        let files = Dictionary(uniqueKeysWithValues: archive.files.map { ($0.name, $0.data) })
        guard let profileData = files["profiles.json"] else { throw BackupError.invalid("The profile list is missing.") }
        let disk = try decode(Profiles.self, profileData, "profiles.json")
        let ids = Set(disk.profiles.map(\.id))
        guard !disk.profiles.isEmpty, disk.profiles.count <= 1000, ids.count == disk.profiles.count,
              !ids.contains(Profile.incognito.id), ids.contains(disk.activeID) else { throw BackupError.invalid("Invalid profile identities.") }
        guard disk.profiles.allSatisfy({ profile in
            let hex = profile.colorHex.hasPrefix("#") ? profile.colorHex.dropFirst() : profile.colorHex[...]
            return hex.count == 6 && hex.allSatisfy(\.isHexDigit)
        }) else { throw BackupError.invalid("Invalid profile color.") }
        let allowed = disk.profiles.reduce(into: Set(["profiles.json"])) { $0.formUnion(BackupPaths.names(for: $1.id)) }
        guard files.keys.allSatisfy({ allowed.contains($0) || $0.hasPrefix("FilterLists/") || ReadingQueueFiles.parseOwnedName($0).map { ids.contains($0.profileID) } == true }) else {
            throw BackupError.invalid("A saved file belongs to an unknown profile.")
        }
        guard let preferences = try PropertyListSerialization.propertyList(from: archive.preferences, format: nil) as? [String: Any] else {
            throw BackupError.invalid("Invalid preferences.")
        }
        // A key of `isLocalPreference` is no reason to refuse: a Vane that did not know it as one
        // yet wrote it. `applyPreferences` leaves it out.
        _ = try aiConnections(preferences)
        let imported = preferences["blockerImportedLists"] as? [String] ?? []
        for name in imported {
            guard BackupPaths.isOwned("FilterLists/" + name), let data = files["FilterLists/" + name],
                  String(data: data, encoding: .utf8) != nil else { throw BackupError.invalid("An imported blocking list is missing or invalid.") }
        }
        for (name, data) in files where name.hasPrefix("FilterLists/") {
            guard String(data: data, encoding: .utf8) != nil else { throw BackupError.invalid("Invalid blocking list: \(name).") }
        }
        var summaries: [BackupPreview.ProfileSummary] = []
        let queueCounts = try ReadingQueueFiles.validateBackup(files: files, profileIDs: ids)
        var allSpaces = Set<UUID>(), allBoards = Set<UUID>(), deletedBoards = Set<UUID>()
        for profile in disk.profiles {
            let suffix = ProfileManager.suffix(profile.id)
            // Boosts live inside preferences rather than a standalone profile file.
            // Reject unreadable records before replacing a healthy library; the runtime
            // otherwise falls back to empty Boosts and hides the damaged saved data.
            if let value = preferences[SiteBoostStore.key(profile.id)] {
                guard let data = value as? Data,
                      let records = try? JSONDecoder().decode([String: SiteBoost].self, from: data),
                      records.keys.allSatisfy({ URL(string: $0).flatMap(SiteBoosts.origin) == $0 }) else {
                    throw BackupError.invalid("Invalid saved site Boosts for \(profile.name).")
                }
            }
            if let data = files["space-templates\(suffix).json"] {
                do { _ = try WorkspaceTemplates.validate(data, profile: profile.id) }
                catch { throw BackupError.invalid("Invalid or unsupported Space templates.") }
            }
            let spaces = try files["spaces\(suffix).json"].map { try decode([Space].self, $0, "Spaces") } ?? []
            guard spaces.allSatisfy({ $0.profileID == profile.id && allSpaces.insert($0.id).inserted }) else {
                throw BackupError.invalid("Duplicate Spaces or cross-profile Space ownership.")
            }
            let boards: [EaselBoard]
            if let data = files["easels-\(profile.id.uuidString).json"] {
                guard data.count <= EaselStore.fileLimit else { throw BackupError.tooLarge }
                let easels = try decode(EaselStore.Archive.self, data, "Easels")
                guard easels.version == 1, easels.boards.count <= 200 else { throw BackupError.invalid("Unsupported Easels.") }
                for board in easels.boards {
                    guard allBoards.insert(board.id).inserted else { throw BackupError.invalid("Duplicate Easel identity.") }
                    try EaselStore.validate(board)
                }
                boards = easels.boards
            } else { boards = [] }
            let boardIDs = Set(boards.map(\.id)), hasEasels = files["easels-\(profile.id.uuidString).json"] != nil
            // A deleted Easel's tab stays, as "Easel unavailable". An absent Easel file, or a
            // board that is another profile's (below), says the library itself is wrong.
            func check(_ url: URL) throws {
                try validateURL(url)
                guard let id = EaselAddress.boardID(url), !boardIDs.contains(id) else { return }
                guard hasEasels else { throw BackupError.invalid("A tab references a missing Easel.") }
                deletedBoards.insert(id)
            }
            func check(_ string: String) throws { try check(savedURL(string)) }
            for space in spaces {
                for url in space.tabURLs + space.pinnedURLs + (space.pinnedTabURLs ?? []) { try check(url) }
                if let layout = space.layout {
                    do { try layout.validate() }
                    catch { throw BackupError.invalid("Invalid Space layout.") }
                    guard layout.matches(space) else { throw BackupError.invalid("The Space layout does not match its saved tabs.") }
                    for page in layout.tabs {
                        try check(page.url)
                        if let home = page.home { try check(home) }
                    }
                }
            }
            if let data = files["spacestate\(suffix).json"] {
                let sidecar = try decode([String: [String: StateRow]].self, data, "Space state")
                // Old cache rows may refer to deleted Spaces; preserve them without
                // treating them as live tabs. Reject malformed state, not stale cache IDs.
                for (space, rows) in sidecar {
                    guard UUID(uuidString: space) != nil else { throw BackupError.invalid("Invalid Space state identity.") }
                    for (url, row) in rows {
                        try validateURL(savedURL(url))
                        if let state = row.s, Data(base64Encoded: state) == nil { throw BackupError.invalid("Invalid tab state.") }
                        if let page = row.u { try validateURL(savedURL(page)) }
                    }
                }
            }
            var sessions: [[Session.Entry]] = [], sessionSpaces: [UUID?] = []
            if let data = files["session\(suffix).json"] {
                let summary = try Session.validateBackup(data)
                for entry in summary.windows.flatMap({ $0 }) {
                    try check(entry.url)
                    if let home = entry.home { try check(home) }
                    if let state = entry.state, Data(base64Encoded: state) == nil { throw BackupError.invalid("Invalid session state.") }
                }
                // A Space deleted in Settings or on another Mac while its profile had no window
                // leaves its last window here. A launch skips it (`Session.restore`); so does the count.
                let shown = summary.windows.indices.filter { index in
                    summary.spaces[index].map { id in spaces.contains { $0.id == id } } ?? true
                }
                sessions = shown.map { summary.windows[$0] }; sessionSpaces = shown.map { summary.spaces[$0] }
            }
            let favouriteKey = TabStore.defaultsKey(.favourite, profile.id)
            guard preferences[favouriteKey] == nil || preferences[favouriteKey] is [String] else {
                throw BackupError.invalid("Invalid favourite tabs.")
            }
            let favourites = preferences[favouriteKey] as? [String] ?? []
            for url in favourites { try check(url) }
            let databaseCounts = try files["vane\(suffix).db"].map(BackupSQLite.counts)
            summaries.append(.init(id: profile.id, name: profile.name, spaces: spaces.count,
                                   tabs: tabCount(spaces: spaces, sessions: sessions, windowSpaces: sessionSpaces, favourites: favourites),
                                   bookmarks: databaseCounts?.bookmarks ?? 0, history: databaseCounts?.history ?? 0, easels: boards.count, readingQueue: queueCounts[profile.id] ?? 0))
        }
        guard deletedBoards.isDisjoint(with: allBoards) else { throw BackupError.invalid("A tab references a missing Easel.") }
        let external = preferences.keys.contains { $0.hasPrefix("extensionPaths") || $0.hasPrefix("downloadFolder") || $0 == "blockerLists" }
        return BackupPreview(profiles: summaries, settings: preferences.count, hasExternalFolders: external)
    }
    private struct StateRow: Decodable { var t: String?; var s: String?; var u: String? }
    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ label: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw BackupError.invalid("\(label) contains invalid saved data.") }
    }
    private func savedURL(_ string: String) throws -> URL {
        guard let url = URL(string: string) else { throw BackupError.invalid("Invalid saved tab address.") }
        return url
    }
    private func validateURL(_ url: URL) throws {
        // The same addresses a tab saves: `TabAddress.restorable`.
        guard EaselAddress.boardID(url) != nil || VanePage(url) != nil
                || ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false else {
            throw BackupError.invalid("Unsupported saved tab address.")
        }
    }
    private func tabCount(spaces: [Space], sessions: [[Session.Entry]], windowSpaces: [UUID?], favourites: [String]) -> Int {
        // Multisets preserve deliberate duplicate tabs; max avoids counting both the
        // Space list and its session representation. Shared window IDs count once.
        var grid = Set(favourites)
        var bySpace: [String: [String: Int]] = [:]
        for space in spaces {
            var rows: [String: Int] = [:]
            grid.formUnion(space.pinnedURLs.map(\.absoluteString))
            for (kind, urls) in [(TabKind.today, space.tabURLs), (.pinned, space.pinnedTabURLs ?? [])] {
                for url in urls { rows["\(kind.rawValue):\(url.absoluteString)", default: 0] += 1 }
            }
            bySpace[space.id.uuidString] = rows
        }
        var seen = Set<String>(), sessionRows: [String: [String: Int]] = [:]
        for (index, entries) in sessions.enumerated() {
            let space = windowSpaces.indices.contains(index) ? windowSpaces[index]?.uuidString : nil
            let key = space ?? "window-\(index)"
            for entry in entries {
                if let id = entry.id, !seen.insert(id).inserted { continue }
                if entry.kind == .favourite {
                    grid.insert(entry.home ?? entry.url)
                    continue
                }
                let address = entry.kind == .today ? entry.url : (entry.home ?? entry.url)
                sessionRows[key, default: [:]]["\((entry.kind ?? .today).rawValue):\(address)", default: 0] += 1
            }
        }
        for (space, rows) in sessionRows {
            for (url, count) in rows { bySpace[space, default: [:]][url] = max(bySpace[space]?[url] ?? 0, count) }
        }
        return bySpace.values.reduce(grid.count) { $0 + $1.values.reduce(0, +) }
    }
}
