import Foundation
import CryptoKit
import WebKit
import VaneCore

// MARK: - Sandbox

/// Remembering a folder the user picked, under the App Sandbox.
///
/// A URL that came back from `NSOpenPanel` is readable for exactly one launch: powerbox
/// hands the process a sandbox extension, and the extension dies with the process. What
/// survives is *bookmark data* made with `.withSecurityScope`, and the access has to be
/// re-taken with `startAccessingSecurityScopedResource()` before the path is touched
/// again. Persisting `folder.path` instead — which is what Vane did before it was
/// sandboxed — produces a list of strings the app can no longer open.
///
/// ponytail: one `[Data]` list per UserDefaults key, so a caller that was storing `[String]`
/// paths swaps three call sites and keeps its own shape. Keep the URL that actually
/// started each extension so replacing or deleting a choice can close it.
@MainActor package enum ScopedPaths {
    package enum Owner: Hashable {
        case preference(ObjectIdentifier, String)
        case download(UUID)
    }

    package struct Scope {
        var url: URL
        var started: Bool
        var owners: Set<Owner>
    }

    /// One kernel start per path. Each preference or download row holds a lease; the last
    /// lease closes the exact URL that started the extension.
    package static var accessing: [String: Scope] = [:]

    private static func owner(_ key: String, _ defaults: UserDefaults) -> Owner {
        .preference(ObjectIdentifier(defaults), key)
    }

    /// Every folder still reachable under `key`, access already started. Anything that no
    /// longer resolves — folder deleted, volume gone, or a pre-sandbox plain path that the
    /// sandbox will not grant — is dropped unless the caller preserves unavailable choices.
    @discardableResult
    package static func urls(_ key: String, in defaults: UserDefaults = .vane, preservingUnavailable: Bool = false) -> [URL] {
        let stored = raw(key, in: defaults)
        let holder = owner(key, defaults)
        var kept: [Data] = []
        var out: [URL] = []
        for data in stored {
            guard let url = resolve(data), start(url, for: holder) else {
                if preservingUnavailable { kept.append(data) }
                continue
            }
            kept.append(data)
            out.append(url)
        }
        let keptPaths = Set(out.map { $0.resolvingSymlinksInPath().path })
        release(holder, except: keptPaths)
        if kept.count != stored.count { defaults.set(kept, forKey: key) }
        return out
    }

    static func paths(_ key: String, in defaults: UserDefaults = .vane) -> [String] {
        urls(key, in: defaults).map(\.path)
    }

    /// Resolve a single saved choice without deleting it when a drive is temporarily
    /// unavailable. Callers can fall back now and regain the choice on a later launch.
    package static func availableURL(_ key: String, in defaults: UserDefaults = .vane) -> URL? {
        guard let data = raw(key, in: defaults).first,
              let url = resolve(data), start(url, for: owner(key, defaults)) else { return nil }
        return url
    }

    /// A download row keeps its own folder grant after the profile changes its current
    /// destination. The row owns this data in downloads.json rather than UserDefaults.
    package static func bookmarkForLater(_ url: URL) -> Data? {
        bookmark(url, requireScope: AppIcon.isSandboxed)
    }

    /// Path identity for migration only. Resolving a bookmark does not mean the
    /// disconnected volume is accessible; callers must still start its scope to use it.
    package static func bookmarkedURL(_ data: Data) -> URL? { resolve(data) }

    package static func accessBookmark(_ data: Data, owner: UUID) -> URL? {
        guard let url = resolve(data), start(url, for: .download(owner)) else { return nil }
        return url
    }

    package static func releaseBookmark(owner: UUID) {
        release(.download(owner))
    }

    /// Focused selfcheck seam: counts leases, including readable unsandboxed paths.
    package static func activeOwnerCount(for url: URL) -> Int {
        accessing[url.resolvingSymlinksInPath().path]?.owners.count ?? 0
    }

    /// Bookmark `url` and append it. False means the sandbox will not let this folder be
    /// remembered — the honest answer to "can this be reopened next launch", and a caller
    /// must not write down a path it cannot reopen.
    @discardableResult
    package static func add(_ url: URL, to key: String, in defaults: UserDefaults = .vane) -> Bool {
        guard let data = bookmark(url) else { return false }
        var all = raw(key, in: defaults)
        guard !all.contains(where: { same($0, url) }) else { return true }
        all.append(data)
        defaults.set(all, forKey: key)
        _ = start(url, for: owner(key, defaults))
        return true
    }

    /// Store one selected folder, replacing the previous choice only after the new
    /// bookmark and access are valid. A sandboxed caller must not fall back to a plain
    /// bookmark: it would appear to work until the panel's grant expires at relaunch.
    @discardableResult
    package static func replace(_ url: URL?, at key: String, in defaults: UserDefaults = .vane) -> Bool {
        let holder = owner(key, defaults)
        guard let url else {
            defaults.removeObject(forKey: key)
            release(holder)
            return true
        }
        guard let data = bookmark(url, requireScope: AppIcon.isSandboxed),
              start(url, for: holder) else {
            return false
        }
        defaults.set([data], forKey: key)
        release(holder, except: [url.resolvingSymlinksInPath().path])
        return true
    }

    package static func remove(path: String, from key: String, in defaults: UserDefaults = .vane, bookmark: Data? = nil) {
        let url = URL(fileURLWithPath: path)
        defaults.set(raw(key, in: defaults).filter { $0 != bookmark && !same($0, url) }, forKey: key)
        release(owner(key, defaults), at: url.resolvingSymlinksInPath().path)
    }

    /// The original bytes identify an unavailable choice even when URL resolution fails.
    /// Reading its embedded path also lets legacy consumers follow Finder relocation.
    package static func savedChoices(_ key: String, in defaults: UserDefaults = .vane) -> [(data: Data, url: URL?, originalPath: String?)] {
        raw(key, in: defaults).map { data in
            let original = (NSURL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?[.pathKey] as? String)
                .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            return (data, resolve(data), original)
        }
    }

    /// A resolved bookmark comes back through the data volume's firmlink — under the
    /// sandbox `~/Downloads/x` resolves to `/System/Volumes/Data/Users/…/Downloads/x` —
    /// so identity is only meaningful after resolving symlinks on both sides.
    /// Compare paths, not URLs: a directory bookmark resolves with a trailing slash while
    /// URL(fileURLWithPath:) has none, so the URLs differ even though the folder is the
    /// same one. Comparing URL objects here let the same folder be bookmarked twice, and
    /// stopped remove(path:) from matching what add() had written.
    private static func same(_ data: Data, _ url: URL) -> Bool {
        guard let resolved = resolve(data)?.resolvingSymlinksInPath().path else { return false }
        return resolved == url.resolvingSymlinksInPath().path
    }

    // MARK: internals

    /// Tolerates the pre-sandbox `[String]` shape by re-bookmarking each path. Unsandboxed
    /// that succeeds and the list upgrades itself in place; sandboxed the paths are not
    /// readable, `bookmark` fails, and they fall out — which is the correct outcome, the
    /// user has to pick the folder again.
    package static func raw(_ key: String, in defaults: UserDefaults) -> [Data] {
        let stored = defaults.array(forKey: key) ?? []
        if let datas = stored as? [Data] { return datas }
        let upgraded = (stored as? [String] ?? []).compactMap { bookmark(URL(fileURLWithPath: $0)) }
        defaults.set(upgraded, forKey: key)
        return upgraded
    }

    /// Outside the sandbox `.withSecurityScope` is refused; a plain bookmark is all that is
    /// needed there, and resolving one grants access the process already had.
    private static func bookmark(_ url: URL, requireScope: Bool = false) -> Data? {
        if let scoped = try? url.bookmarkData(options: .withSecurityScope,
                                               includingResourceValuesForKeys: nil, relativeTo: nil) {
            return scoped
        }
        return requireScope ? nil : (try? url.bookmarkData())
    }

    private static func resolve(_ data: Data) -> URL? {
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                              bookmarkDataIsStale: &stale) { return url }
        return try? URL(resolvingBookmarkData: data, options: [], bookmarkDataIsStale: &stale)
    }

    /// True when the path is usable. Unsandboxed `startAccessing` returns false for a plain
    /// bookmark and the path is readable anyway, so a readability check is the real answer.
    private static func start(_ url: URL, for owner: Owner) -> Bool {
        let real = url.resolvingSymlinksInPath().path
        if var scope = accessing[real] {
            if !scope.started && url.startAccessingSecurityScopedResource() {
                scope.url = url
                scope.started = true
            }
            guard scope.started || FileManager.default.isReadableFile(atPath: url.path) else {
                return false
            }
            scope.owners.insert(owner)
            accessing[real] = scope
            if case .download = owner { release(owner, except: [real]) }
            return true
        }
        let started = url.startAccessingSecurityScopedResource()
        guard started || FileManager.default.isReadableFile(atPath: url.path) else { return false }
        accessing[real] = Scope(url: url, started: started, owners: [owner])
        if case .download = owner { release(owner, except: [real]) }
        return true
    }

    private static func release(_ owner: Owner, at path: String) {
        guard var scope = accessing[path] else { return }
        scope.owners.remove(owner)
        if scope.owners.isEmpty {
            accessing.removeValue(forKey: path)
            if scope.started { scope.url.stopAccessingSecurityScopedResource() }
        } else {
            accessing[path] = scope
        }
    }

    private static func release(_ owner: Owner, except retained: Set<String> = []) {
        for path in Array(accessing.keys) where !retained.contains(path) {
            release(owner, at: path)
        }
    }

    package static func stopAll() {
        for scope in accessing.values where scope.started {
            scope.url.stopAccessingSecurityScopedResource()
        }
        accessing.removeAll()
    }
}

/// The user's real home, for the read-only browser-import exceptions in Vane.entitlements.
@MainActor package enum LegacyData {
    /// The *real* home directory. `NSHomeDirectory()` is redirected into the container
    /// under the sandbox; the passwd entry is not.
    package nonisolated static let realHome: URL = {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else {
            return URL(fileURLWithPath: NSHomeDirectory())
        }
        return URL(fileURLWithPath: String(cString: dir))
    }()
}

/// One isolated set of browsing data: its own cookie/website data store, its own
/// history+bookmarks database, its own keychain items, favicons, pins, session, extensions
/// and spaces.
package struct Profile: Identifiable, Codable, Equatable, Hashable {
    /// A temporary browsing identity, never inserted into the saved profile list.
    package static let incognito = Profile(id: ProfileIdentity.incognito,
                                   name: "Incognito", colorHex: "#000000")

    package let id: UUID
    package var name: String
    package var colorHex: String

    package init(id: UUID = UUID(), name: String, colorHex: String = "#6E7DD2") {
        self.id = id
        self.name = name
        self.colorHex = colorHex
    }

    /// The profile that owns everything Vane wrote before profiles existed. See
    /// `ProfileManager.suffix` — this is the whole of the migration.
    package var isDefault: Bool { id == ProfileManager.defaultID }
}

/// A named, ordered group of tabs inside exactly one profile. One profile has many spaces;
/// a space never belongs to two profiles, which is why `profileID` is the only link and why
/// spaces are stored in a per-profile file rather than one global list.
package struct Space: Identifiable, Codable, Equatable {
    package let id: UUID
    package var name: String
    package var profileID: UUID
    package var tabURLs: [URL]
    /// The Favourites grid. The key is `pinnedURLs` because it predates the split between
    /// Favourites and Pinned; renaming it would drop every existing space's grid.
    package var pinnedURLs: [URL]
    /// Arc's Pinned section — the list rows between the space's name and the New Tab
    /// divider. Optional so a spaces.json written before the split still decodes.
    package var pinnedTabURLs: [URL]?
    /// The space's look. All optional, so a spaces.json written before any of this existed
    /// still decodes — an Optional property gets `decodeIfPresent` for free. `icon` is an SF
    /// Symbol name or emoji, `appearance` is "light"/"dark" (nil follows the system) and `tint` is how
    /// strongly `colorHex` washes over the window ground, 0…1.
    package var colorHex: String?
    package var icon: String?
    package var appearance: String?
    package var tint: Double?
    /// Every colour the ground is mixed from, first one first. `colorHex` is that first
    /// colour, kept in step by `Spaces.setThemeColors`, so a space written before the theme
    /// editor could hold more than one still reads as a one-colour theme and everything that
    /// only knows about one — the footer dot, the toast, the Spaces menu — is untouched.
    package var colors: [String]?
    /// Unclipped Display P3 colours; absent in older backups.
    var themePalette: [ThemeColor]? = nil
    /// Preset harmony survives neutral endpoints, where RGB no longer retains hue.
    var themeHarmony: ThemeHarmony? = nil
    /// How much static noise the ground wears, 0…1. See `Look.grain`.
    package var grain: Double?
    /// Address-only row identities and layout, atomically committed with template-created Spaces.
    package var layout: SpaceLayout? = nil

    package init(id: UUID = UUID(), name: String, profileID: UUID,
         tabURLs: [URL] = [], pinnedURLs: [URL] = [], pinnedTabURLs: [URL]? = nil,
         colorHex: String? = nil, icon: String? = nil,
         appearance: String? = nil, tint: Double? = nil,
         colors: [String]? = nil, grain: Double? = nil) {
        self.id = id
        self.name = name
        self.profileID = profileID
        self.tabURLs = tabURLs
        self.pinnedURLs = pinnedURLs
        self.pinnedTabURLs = pinnedTabURLs
        self.colorHex = colorHex
        self.icon = icon
        self.appearance = appearance
        self.tint = tint
        self.colors = colors
        self.grain = grain
    }
}

/// The profile list, the selection, and every per-profile path.
///
/// ponytail: a JSON file and a fixed UUID for the default profile, instead of a migration
/// step that moves files around. Because the default profile's file names are the *old*
/// names (`vane.db`, `session.json`, `favicons/`, the `pinnedTabs` default, keychain items
/// with no security domain, `WKWebsiteDataStore.default()`), an existing installation is
/// already inside its default profile on first launch — nothing is copied and nothing can
/// be half-copied. Ceiling: the default profile can never be renamed *on disk*, so its
/// files stay called `vane.db` forever. That is a cosmetic ceiling, not a functional one.
@MainActor package final class ProfileManager: ObservableObject {
    package static let shared = ProfileManager()

    /// `000056616E65` is 'Vane' in ASCII. Fixed, because it is what makes the pre-profiles
    /// data land in the default profile rather than being orphaned.
    package nonisolated static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-000056616E65")!

    /// Where profiles.json and every per-profile file lives. Injectable so `check()` can run
    /// against a temp directory instead of the user's real Application Support folder.
    package let directory: URL
    /// A sandboxed manager touches only files under `directory` — never the keychain, the
    /// shared caches, UserDefaults or WebKit's data stores. `check()` uses one.
    package let sandboxed: Bool

    @Published package private(set) var profiles: [Profile] = []
    lazy var chromeObservation = ProfileChromeObservation(manager: self)
    package struct SaveFailure: Identifiable, Equatable {
        package enum Target: Hashable { case profiles, deletion, spaces(UUID), unreadableSpaces(UUID) }
        package let id: Target
        let message: String
        package let canRetry: Bool
        let details: String?

        var title: String {
            switch id {
            case .profiles: canRetry ? "Profile changes aren’t saved" : "Profiles need recovery"
            case .deletion: "Profile wasn’t deleted"
            case .spaces: "Space changes aren’t saved"
            case .unreadableSpaces: "Saved Spaces couldn’t be read"
            }
        }
    }
    @Published package private(set) var saveFailures: [SaveFailure] = []
    @Published package private(set) var hasUnsavedProfileChanges = false
    /// Invalidates Library cards in every window when any profile saves its Spaces.
    @Published package private(set) var spacesRevision = 0
    /// A folder shape stored outside spaces.json changed (legacy Spaces keep theirs in
    /// defaults). Cached Space snapshots must reload, as for a metadata write.
    package func shapesChanged() { spacesRevision += 1 }
    /// One order for every profile's Spaces: what the swipe, the footer dots and Manage
    /// Spaces walk. Empty until the first reorder, which is each profile's own order, one
    /// profile after another. It only decides how profiles interleave; within a profile
    /// `spaces.json` stays the order, and `Spaces.strip` puts the two together.
    ///
    /// Saved in profiles.json, which backups already carry, and synced as one record
    /// (`ICloudItem.isSpaceOrder`). Not part of `spacesRevision`: moving a Space
    /// past another profile's changes no Space, so it must not revoke an open editor.
    @Published package private(set) var spaceOrder: [UUID] = []
    @Published private var activeID: UUID = ProfileManager.defaultID
    /// A damaged existing list is kept for recovery; no mutation may replace it with a
    /// newly invented default profile.
    private var profileListReadable = true
    private var iCloudPlaceholderCache: [String: Set<UUID>]?
    private var deletedProfileIDs = Set<UUID>()

    /// The profile everything unqualified resolves to. Falls back to the first profile, so
    /// a stale or deleted selection can never leave the app with no profile at all.
    package var active: Profile {
        get { profiles.first { $0.id == activeID } ?? profiles[0] }
        set {
            guard profiles.contains(where: { $0.id == newValue.id }) else { return }
            activeID = newValue.id
            persist()
        }
    }

    /// The active profile, readable from nonisolated code so it can be a default argument —
    /// `Passwords` and the CSV importer are plain enums, and making them @MainActor would
    /// infect Import.swift, which is not this file's to change.
    /// ponytail: every call site is on the main thread; off it there is no safe way to read
    /// the manager at all, so the default profile is the only honest answer.
    package nonisolated static var activeProfileID: UUID {
        Thread.isMainThread ? MainActor.assumeIsolated { shared.active.id } : defaultID
    }

    package struct Disk: Codable {
        package var profiles: [Profile]
        var activeID: UUID
        /// See `spaceOrder`. Left out while there is none, so the file is what a version
        /// from before it would write; that version ignores the key and drops it on its
        /// next save, which is the fallback to each profile's own order.
        var spaceOrder: [UUID]?

        package init(profiles: [Profile], activeID: UUID, spaceOrder: [UUID]) {
            self.profiles = profiles; self.activeID = activeID
            self.spaceOrder = spaceOrder.isEmpty ? nil : spaceOrder
        }
        package init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            profiles = try values.decode([Profile].self, forKey: .profiles)
            activeID = try values.decode(UUID.self, forKey: .activeID)
            // A damaged order must not make the profile list itself unreadable.
            spaceOrder = try? values.decodeIfPresent([UUID].self, forKey: .spaceOrder)
        }
    }

    package init(directory: URL = Store.directory, sandboxed: Bool = false) {
        self.directory = directory
        self.sandboxed = sandboxed
        let file = directory.appendingPathComponent("profiles.json")
        if let data = try? Data(contentsOf: file),
           let disk = try? JSONDecoder().decode(Disk.self, from: data),
           !disk.profiles.isEmpty {
            profiles = disk.profiles
            activeID = disk.profiles.contains { $0.id == disk.activeID } ? disk.activeID : disk.profiles[0].id
            spaceOrder = Self.validSpaceOrder(disk.spaceOrder ?? [])
        } else {
            profiles = [Profile(id: Self.defaultID, name: "Personal", colorHex: Self.palette[0])]
            activeID = Self.defaultID
            // An absent or unreadable directory is not evidence that the profile list
            // never existed. It may return during this process's lifetime; only an
            // accessible directory with no such entry permits first-launch creation.
            if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
               !names.contains(file.lastPathComponent) {
                persist()
            } else {
                profileListReadable = false
                NSLog("Vane: could not read profiles.json; preserving it for recovery")
                reportUnreadableProfiles()
            }
        }
        // Deliberately not called inline: `ProfileManager.shared` is first touched from
        // `Session.restore()`, which runs before `NSApplication.run()`, and WebKit's main
        // WTF::RunLoop does not exist yet — `fetchAllDataStoreIdentifiers` delivers its
        // completion into a null run loop and the app segfaults on launch. Hopping to the
        // main actor puts it after the run loop is up, which is also when the profile's
        // stores are least likely to be open.
        if !sandboxed, Self.maySweepDataStores(dataDirectory: Store.overrideDirectory) {
            let live = profiles.map(\.id)
            Task { @MainActor in Self.sweepOrphanedDataStores(keeping: live) }
        }
    }

    @discardableResult
    private func persist(_ disk: Disk, deleting: Bool = false) -> Bool {
        guard profileListReadable else {
            NSLog("Vane: could not save profiles.json because the existing list is unreadable")
            reportUnreadableProfiles()
            return false
        }
        let target: SaveFailure.Target = deleting ? .deletion : .profiles
        let message = deleting
            ? "Your profile and its data are still here. Check storage and folder access, then try deleting it again."
            : "Your latest changes are still here. Keep Vane open, check storage and folder access, then retry."
        do {
            let data = try JSONEncoder().encode(disk)
            guard SnapshotPersistence.write(data, to: directory.appendingPathComponent("profiles.json"),
                                            onFailure: { error in
                self.reportSaveFailure(target, message: message, error: error,
                                       canRetry: !deleting)
            }) else { return false }
            hasUnsavedProfileChanges = false
            clearSaveFailure(.profiles)
            if deleting { clearSaveFailure(.deletion) }
            return true
        } catch {
            reportSaveFailure(target, message: message, error: error, canRetry: !deleting)
            return false
        }
    }

    @discardableResult
    private func persist() -> Bool {
        hasUnsavedProfileChanges = true
        return persist(Disk(profiles: profiles, activeID: activeID, spaceOrder: spaceOrder))
    }

    /// Recapture the current list, including edits made since the first failure. Never
    /// replay a rejected deletion or overwrite a list we could not read at launch.
    @discardableResult
    package func retryProfileSave() -> Bool {
        guard hasUnsavedProfileChanges else { return true }
        return persist()
    }

    /// Every quit path retries pending edits before the user must explicitly discard them.
    func prepareToQuit(discardChanges: () -> Bool) -> Bool {
        retryProfileSave() || discardChanges()
    }

    private func reportUnreadableProfiles() {
        reportSaveFailure(.profiles,
                          message: "The saved profile list couldn’t be read. The original file is safe. Check folder access or restore profiles.json from a backup, then restart Vane.",
                          canRetry: false)
    }

    private func reportSaveFailure(_ target: SaveFailure.Target, message: String,
                                   error: Error? = nil, canRetry: Bool = false) {
        let failure = SaveFailure(id: target, message: message, canRetry: canRetry,
                                  details: error?.localizedDescription)
        if let index = saveFailures.firstIndex(where: { $0.id == target }) {
            if saveFailures[index] != failure { saveFailures[index] = failure }
        } else {
            saveFailures.append(failure)
        }
    }

    private func clearSaveFailure(_ target: SaveFailure.Target) {
        guard saveFailures.contains(where: { $0.id == target }) else { return }
        saveFailures.removeAll { $0.id == target }
    }

    func dismissSaveFailure(_ target: SaveFailure.Target) {
        // An unsaved or unreadable profile list needs a persistent recovery affordance.
        guard target != .profiles else { return }
        clearSaveFailure(target)
    }

    // MARK: CRUD

    package static let palette = ["#6E7DD2", "#D2795E", "#4FA07A", "#B45FA8", "#C7A03E", "#5AA3C7"]

    @discardableResult
    package func create(name: String, colorHex: String? = nil) -> Profile {
        let p = Profile(name: name, colorHex: colorHex ?? Self.palette[profiles.count % Self.palette.count])
        Suspension.SpaceState.registerNewProfile(profileID: p.id, in: directory)
        profiles.append(p)
        persist()
        return p
    }

    package func rename(_ id: UUID, to name: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }), !name.isEmpty else { return }
        profiles[i].name = name
        persist()
    }

    /// The profile's accent, picked from `palette`. Same shape as `rename` — `profiles` is
    /// `private(set)` and `persist` is private, so the settings pane cannot do this itself.
    package func setColor(_ colorHex: String, for id: UUID) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].colorHex = colorHex
        persist()
    }

    /// Deletes the profile and everything that belongs to it. Refuses to delete the last
    /// one — a browser with no profile has nowhere to put a tab.
    @discardableResult
    package func delete(_ id: UUID) -> Bool {
        guard profiles.count > 1, let i = profiles.firstIndex(where: { $0.id == id }) else { return false }
        var remaining = profiles
        remaining.remove(at: i)
        let nextActiveID = activeID == id ? remaining[0].id : activeID
        // Its Spaces leave the global order in the same write that removes the profile.
        let gone = Set(spaces(for: id).map(\.id))
        let order = spaceOrder.filter { !gone.contains($0) }
        guard persist(Disk(profiles: remaining, activeID: nextActiveID, spaceOrder: order), deleting: true) else { return false }
        if order != spaceOrder { spaceOrder = order }
        deletedProfileIDs.insert(id)
        if !sandboxed { Store.retire(id) }
        WebsitePopupWindow.forget(profileID: id)
        profiles = remaining
        activeID = nextActiveID
        forgetLibraryPreferences(for: id)
        Tab.discardPreparedFirstPage(for: id)
        FavouritePreviews.shared.forget(profileID: id)

        if !sandboxed {
            // Close the sqlite connection and drop the cached objects before the files go.
            Favicons.forget(id, retiring: true)
            Task { await ExtensionHost.removePersistentData(for: id) }
            ExtensionHost.forget(id)
            do { try ExtensionCodeStore.removeProfile(id, directory: directory) }
            catch { NSLog("[vane] Could not remove deleted profile extension code: %@", error.localizedDescription) }
            Passwords.deleteAll(profileID: id)
            SitePermissions.resetAll(profileID: id)
            Self.removeArchivedPreferences(for: id)
            for key in Self.deletedProfileKeys {
                UserDefaults.vane.removeObject(forKey: Self.defaultsKey(key, id))
            }
            _ = ScopedPaths.replace(nil, at: DownloadLocation.directoryKey(id))
            UserDefaults.vane.removeObject(forKey: DownloadLocation.pendingDirectoryKey(id))
            UserDefaults.vane.removeObject(forKey: DownloadLocation.askKey(id))
            Self.eraseWebsiteData(for: id)
        }

        let fm = FileManager.default
        let db = Self.dbURL(for: id, in: directory).path
        for path in [db, db + "-wal", db + "-shm"] { try? fm.removeItem(atPath: path) }
        RecoverySnapshots.forget(profileID: id, in: directory)
        Downloads.forget(id, in: directory)
        EaselStore.forget(id, directory: directory)
        do { try ReadingQueueStore.forget(profileID: id, directory: directory) }
        catch { Toasts.show("Could not remove offline articles: \(error.localizedDescription)") }
        if !sandboxed {
            EaselWindow.forget(id)
            // Every recovery point holds this profile's history and Easels too.
            Task { await SyncHooks.forgetRecoveryPoints() }
        }
        TidyTitles.forget(id)
        ClosedTabs.forget(profileID: id)
        Zoom.forget(profile: id)
        SiteBoosts.forget(profile: id, deleting: true)
        CertificateTrust.forget(profile: id)
        ExternalApps.forgetAll(profileID: id)
        DevicesHooks.forgetAll(id)
        try? fm.removeItem(at: WorkspaceTemplates.url(profile: id, directory: directory))
        try? fm.removeItem(at: Self.spacesURL(for: id, in: directory))
        SnapshotPersistence.removeUnreadableCopies(of: Self.spacesURL(for: id, in: directory))
        clearSaveFailure(.spaces(id)); clearSaveFailure(.unreadableSpaces(id))
        if sandboxed { try? fm.removeItem(at: Self.faviconDir(for: id, in: directory)) }
        return true
    }

    /// Deletes the profile and everything that belongs to it. Refuses to delete the last
    /// one — a browser with no profile has nowhere to put a tab.
    @discardableResult
    package func deleteAsync(_ id: UUID) async -> Bool {
        guard !AppLifecycle.shared.persistenceExitInProgress else { return false }
        activeTransactions += 1; defer { finishTransaction() }
        guard profiles.count > 1, let i = profiles.firstIndex(where: { $0.id == id }) else { return false }
        var remaining = profiles
        remaining.remove(at: i)
        let nextActiveID = activeID == id ? remaining[0].id : activeID
        // Its Spaces leave the global order in the same write that removes the profile.
        let gone = Set(spaces(for: id).map(\.id))
        let order = spaceOrder.filter { !gone.contains($0) }
        guard persist(Disk(profiles: remaining, activeID: nextActiveID, spaceOrder: order), deleting: true) else { return false }
        if order != spaceOrder { spaceOrder = order }
        deletedProfileIDs.insert(id)
        let faviconRetirement = sandboxed ? nil : Favicons.forget(id, retiring: true)
        if !sandboxed { Store.retire(id) }
        WebsitePopupWindow.forget(profileID: id)
        profiles = remaining
        activeID = nextActiveID
        forgetLibraryPreferences(for: id)
        // Invalidate documents before yielding to credential/database workers. A stale
        // window must not enqueue new content for a profile already absent on disk.
        EaselStore.forget(id, directory: directory)
        do { try ReadingQueueStore.forget(profileID: id, directory: directory) }
        catch { Toasts.show("Could not remove offline articles: \(error.localizedDescription)") }
        await Suspension.SpaceState.retire(profileID: id, in: directory)
        Tab.discardPreparedFirstPage(for: id)
        FavouritePreviews.shared.forget(profileID: id)
        await faviconRetirement?.value

        if !sandboxed {
            // Close the sqlite connection and drop the cached objects before the files go.
            await Store.forgetAsync(id)
            await ExtensionHost.removePersistentData(for: id)
            do { try ExtensionCodeStore.removeProfile(id, directory: directory) }
            catch { NSLog("[vane] Could not remove deleted profile extension code: %@", error.localizedDescription) }
            _ = try? await Passwords.perform { Passwords.deleteAll(profileID: id) }
            SitePermissions.resetAll(profileID: id)
            Self.removeArchivedPreferences(for: id)
            for key in Self.deletedProfileKeys {
                UserDefaults.vane.removeObject(forKey: Self.defaultsKey(key, id))
            }
            _ = ScopedPaths.replace(nil, at: DownloadLocation.directoryKey(id))
            UserDefaults.vane.removeObject(forKey: DownloadLocation.pendingDirectoryKey(id))
            UserDefaults.vane.removeObject(forKey: DownloadLocation.askKey(id))
            Self.eraseWebsiteData(for: id)
        }

        let fm = FileManager.default
        let db = Self.dbURL(for: id, in: directory).path
        for path in [db, db + "-wal", db + "-shm"] { try? fm.removeItem(atPath: path) }
        RecoverySnapshots.forget(profileID: id, in: directory)
        Downloads.forget(id, in: directory)
        await EaselStore.waitForRetirement(profileID: id, directory: directory)
        if !sandboxed {
            EaselWindow.forget(id)
            // Every recovery point holds this profile's history and Easels too.
            Task { await SyncHooks.forgetRecoveryPoints() }
        }
        TidyTitles.forget(id)
        ClosedTabs.forget(profileID: id)
        Zoom.forget(profile: id)
        SiteBoosts.forget(profile: id, deleting: true)
        CertificateTrust.forget(profile: id)
        ExternalApps.forgetAll(profileID: id)
        DevicesHooks.forgetAll(id)
        try? fm.removeItem(at: WorkspaceTemplates.url(profile: id, directory: directory))
        try? fm.removeItem(at: Self.spacesURL(for: id, in: directory))
        SnapshotPersistence.removeUnreadableCopies(of: Self.spacesURL(for: id, in: directory))
        clearSaveFailure(.spaces(id)); clearSaveFailure(.unreadableSpaces(id))
        if sandboxed { try? fm.removeItem(at: Self.faviconDir(for: id, in: directory)) }
        return true
    }

    /// A deleted profile lives on in every recovery point, so deleting one clears them all;
    /// the confirmation says so, as Clear History does.
    package static let recoveryNote = " All local recovery points are also deleted, including other profiles’. Exported backups are kept."

    /// Per-profile defaults a deleted profile takes with it. Both delete paths use this list.
    static let deletedProfileKeys = ["pinnedTabs", "offerToSavePasswords", "passwordsLastUsed", "passwordsNeverSaved", "blockerEnabled", "blockerSiteExceptions",
        ExtensionHost.baseKey, ExtensionHost.identifiersKey, ExtensionHost.namesKey, ExtensionHost.disabledKey, ExtensionHost.bookmarksKey,
        ExtensionConsent.baseKey, HTTPSOnly.exceptionsKey, "actAsChromeHosts", "developerSites", "translateNever", "lastSpace", ExtensionPins.key,
        "extensionSettings", "extensionContentSettings", "extensionMinimumFontSize", ExtensionUserScriptsAPI.storeKey, "extensionUserScriptsAllowed"]

    static func removeArchivedPreferences(for id: UUID, defaults: UserDefaults = .vane) {
        defaults.removeObject(forKey: defaultsKey("archivedTabs", id))
        let suffix = suffix(id)
        for base in ["pinShape", "todayShape"] {
            defaults.removeObject(forKey: defaultsKey(base, id))
            // Include orphaned Space keys, without touching another profile's shapes.
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(base + ".") && key.hasSuffix(suffix) {
                let space = String(key.dropFirst(base.count + 1).dropLast(suffix.count))
                if UUID(uuidString: space) != nil { defaults.removeObject(forKey: key) }
            }
        }
    }

    private func forgetLibraryPreferences(for id: UUID) {
        Archive.forget(id)
        Self.removeArchivedPreferences(for: id)
    }

    /// Cookies, localStorage, IndexedDB, caches — everything WebKit keeps for a profile.
    ///
    /// Two things the original one-liner got wrong, both found by running the deletion path
    /// for the first time:
    ///
    ///  * `WKWebsiteDataStore.remove(forIdentifier:)` fails while any live instance for that
    ///    identifier is still around — and one always is, because deleting a profile does
    ///    not close its windows, and every tab's web view holds the store. The error came
    ///    back in a completion handler that was spelled `{ _ in }`, so the store, the
    ///    cookies and the site databases silently stayed on disk.
    ///  * the default profile was skipped entirely (`if id != defaultID`). It uses
    ///    `WKWebsiteDataStore.default()`, which has no identifier to remove, so deleting the
    ///    default profile erased its history and passwords and left every cookie behind.
    ///
    /// So: wipe the contents first, which always works and is the part the user actually
    /// cares about, then try to unregister the store, which only matters for the empty
    /// directory it leaves behind.
    ///
    /// The unregister step reliably fails in the launch that did the deleting —
    /// `WKWebSiteDataStore Code=1 "Data store is in use (by network process)"` — because
    /// WebKit's network process still has the store open. Nothing in-process makes it let
    /// go, so `sweepOrphanedDataStores` finishes the job at the next launch, when nobody
    /// has opened it yet.
    ///
    /// A profile that never opened a page is skipped entirely, because `dataStore(for:)`
    /// *makes* the store it is asked for: erasing one that has nothing on disk would
    /// register an empty store on the way to emptying it, and that store is then an orphan
    /// for the next launch to sweep. Nothing registered is nothing to erase; the cached
    /// instance, if there is one, is dropped either way.
    private static func eraseWebsiteData(for id: UUID) {
        // Only the normal installation's default profile uses `.default()`. A data-dir
        // instance always has its own named store, including its Personal profile.
        guard let storeID = dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory)
        else { return erase(for: id) }
        registeredDataStores { registered in
            Task { @MainActor in
                guard registered.contains(storeID) else {
                    dataStores[id] = nil
                    return
                }
                erase(for: id)
            }
        }
    }

    /// The erase itself, once the profile is known to have a store worth emptying.
    private static func erase(for id: UUID) {
        let store = dataStore(for: id)
        let storeID = dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory)
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                         modifiedSince: .distantPast) {
            MainActor.assumeIsolated {
                dataStores[id] = nil
                guard let storeID else { return }
                WKWebsiteDataStore.remove(forIdentifier: storeID) { error in
                    // Not fatal — the data is already gone — but never silent again.
                    if let error { NSLog("Vane: profile store %@ not unregistered: %@", id.uuidString, String(describing: error)) }
                }
            }
        }
    }

    /// Registered stores that no profile owns any more. Pure, so it can be asserted on.
    package nonisolated static func orphanedStores(_ registered: [UUID], keeping live: [UUID]) -> [UUID] {
        // A regular installation must not sweep stores belonging to separate data-dir
        // instances either. Their reserved namespace is outside this profile list.
        registered.filter { !live.contains($0) && !isIsolatedDataStore($0) }
    }

    /// Run at launch. Picks up the store that `eraseWebsiteData` emptied but could not
    /// unregister, and anything left behind by a crash mid-delete.
    /// ponytail: fire-and-forget. Worst case it fails again and next launch tries again —
    /// the data inside is already gone either way, so there is nothing to report to anyone.
    private static func sweepOrphanedDataStores(keeping live: [UUID]) {
        guard maySweepDataStores(dataDirectory: Store.overrideDirectory) else { return }
        registeredDataStores { registered in
            let orphans = orphanedStores(registered, keeping: live)
            guard !orphans.isEmpty else { return }
            Task { @MainActor in
                for id in orphans where dataStores[id] == nil {
                    WKWebsiteDataStore.remove(forIdentifier: id) { _ in }
                }
            }
        }
    }

    // MARK: Paths
    //
    // Every per-profile name is "the old name + suffix", and the default profile's suffix is
    // empty. That single rule is what makes an upgrade a no-op.

    package nonisolated static func suffix(_ id: UUID) -> String {
        id == defaultID ? "" : "-" + id.uuidString.lowercased()
    }

    package nonisolated static func dbURL(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("vane\(suffix(id)).db")
    }

    package nonisolated static func sessionURL(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("session\(suffix(id)).json")
    }

    package nonisolated static func spacesURL(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("spaces\(suffix(id)).json")
    }

    package nonisolated static func faviconDir(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("favicons\(suffix(id))", isDirectory: true)
    }

    package nonisolated static func defaultsKey(_ base: String, _ id: UUID) -> String { base + suffix(id) }

    // MARK: Website data store

    private static var dataStores: [UUID: WKWebsiteDataStore] = [:]

    /// Only a normal launch owns the global profile list. A data-dir instance cannot
    /// infer ownership from WebKit's global registry, even when its own list is empty.
    package nonisolated static func maySweepDataStores(dataDirectory: String?) -> Bool { dataDirectory == nil }

    /// `fetchAllDataStoreIdentifiers` is a class method, so it can be the first WebKit call
    /// this process makes — and it delivers its answer through WTF's main run loop, which
    /// does not exist until some WebKit object has been made on the main thread. Called
    /// before that it segfaults on a null lock: a ten-line program that calls it cold exits
    /// 139. Launch after a crash is exactly the cold case — the restore alert spins the
    /// run loop, the deferred sweep
    /// runs, and no window has made a web view yet — so every relaunch crashed again.
    private static func registeredDataStores(_ done: @escaping @Sendable ([UUID]) -> Void) {
        WebKitStartup.prepare()
        WKWebsiteDataStore.fetchAllDataStoreIdentifiers(done)
    }

    /// Preserve installed users' existing stores. Data-dir instances use a stable,
    /// reserved UUID namespace derived from their directory and profile. In particular,
    /// their fixed default profile must never resolve to WKWebsiteDataStore.default().
    package nonisolated static func dataStoreIdentifier(for profileID: UUID, dataDirectory: String?) -> UUID? {
        guard let dataDirectory else { return profileID == defaultID ? nil : profileID }
        let path = URL(fileURLWithPath: dataDirectory, isDirectory: true).standardizedFileURL.path
        let input = "Vane.WebsiteData.v1\u{0}" + path + "\u{0}" + profileID.uuidString.lowercased()
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        // 'VANE', version 8 UUID: recognizable by the normal launch's orphan sweep.
        // The remaining 90 hash bits distinguish directories and profiles.
        bytes[0] = 0x56; bytes[1] = 0x41; bytes[2] = 0x4e; bytes[3] = 0x45
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    nonisolated package static func isIsolatedDataStore(_ id: UUID) -> Bool {
        let value = id.uuid
        return value.0 == 0x56 && value.1 == 0x41 && value.2 == 0x4e && value.3 == 0x45
            && value.6 & 0xf0 == 0x80
    }

    /// Private tabs use .nonPersistent() instead. Cache keys are profile IDs because
    /// VANE_DATA_DIR is fixed for the process's lifetime.
    package static func dataStore(for id: UUID) -> WKWebsiteDataStore {
        if id == Profile.incognito.id { return .nonPersistent() }
        guard let storeID = dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory)
        else { return .default() }
        if let existing = dataStores[id] { return existing }
        let store = WKWebsiteDataStore(forIdentifier: storeID)
        dataStores[id] = store
        return store
    }

    /// Release Vane's strong reference before unregistering a temporary named store.
    /// Callers must first tear down every web view that uses the profile.
    package static func releaseDataStore(for id: UUID) { dataStores[id] = nil }

    // MARK: Spaces

    /// Read filters on `profileID` as well as reading the profile's own file, so a space can
    /// never surface under a profile that does not own it even if the file is edited by hand.
    package func spaces(for profileID: UUID) -> [Space] {
        // Views ask on every store publication. The file stays the only source of truth:
        // its identity, size and both timestamps are checked on each call, taken before the
        // read, so any writer — this process or another — is seen by the next caller.
        let stamp = spacesStamp(profileID)
        if let stamp, let known = decodedSpaces[profileID], known.stamp == stamp { return known.spaces }
        decodedSpaces[profileID] = nil
        guard let data = try? Data(contentsOf: Self.spacesURL(for: profileID, in: directory)),
              let all = try? JSONDecoder().decode([Space].self, from: data) else { return [] }
        let owned = all.filter { $0.profileID == profileID }
        if let stamp { decodedSpaces[profileID] = (stamp, owned, owned.count == all.count) }
        return owned
    }

    private func spacesStamp(_ profileID: UUID) -> SpacesFileStamp? {
        let path: String
        if let known = spacesPaths[profileID] { path = known }
        else {
            path = Self.spacesURL(for: profileID, in: directory).path
            spacesPaths[profileID] = path
        }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return SpacesFileStamp(inode: info.st_ino, size: info.st_size,
                               modified: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                               changed: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }

    private struct SpacesFileStamp: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let changedNanoseconds: Int
    }
    /// `complete`: the file held no foreign rows, so `spaces` is the whole decoded document.
    private var decodedSpaces: [UUID: (stamp: SpacesFileStamp, spaces: [Space], complete: Bool)] = [:]
    /// `directory` never changes, so neither does where a profile's Spaces are kept.
    private var spacesPaths: [UUID: String] = [:]

    /// Every saved Space along the strip: `spaceOrder` when there is one, else profile
    /// order and then each profile's Space order. See `Spaces.strip`.
    /// Read-only: opening the Library must not create Spaces in unused profiles.
    package var allSpaces: [Space] {
        Spaces.strip(profiles: profiles, spacesOf: { spaces(for: $0.id) }, order: spaceOrder)
    }

    /// Deleted while this app has been running. Its writers refuse every write.
    package func wasDeleted(_ id: UUID) -> Bool { deletedProfileIDs.contains(id) }

    /// Failed writes leave the committed list intact and publish a recovery warning even
    /// when a caller ignores the result. Transactional callers must retry their action;
    /// queuing these bytes could later replay a cancelled deletion or profile transfer.
    @discardableResult
    package func saveSpaces(_ spaces: [Space], for profileID: UUID) -> Bool {
        // Direct metadata writers also reject stale continuations after profile removal.
        guard !deletedProfileIDs.contains(profileID) else { return false }
        let owned = spaces.filter { $0.profileID == profileID }.map { space in
            var space = space
            if let layout = space.layout, (try? layout.validate()) != nil, !layout.matches(space) {
                space.layout = layout.reconciled(with: space)
            }
            return space
        }
        let destination = Self.spacesURL(for: profileID, in: directory)
        // Compare the actual committed metadata with the normalized owned snapshot.
        // Missing/unreadable data and repaired layouts/foreign records are changes.
        // The stat-stamped decode `spaces(for:)` keeps is the same document, unless it
        // was filtered; callers like `updateSpace` have just read it, so skip a re-decode.
        let previous: [Space]?
        if let stamp = spacesStamp(profileID), let known = decodedSpaces[profileID],
           known.stamp == stamp, known.complete {
            previous = known.spaces
        } else {
            previous = (try? Data(contentsOf: destination)).flatMap {
                try? JSONDecoder().decode([Space].self, from: $0)
            }
        }
        let target = SaveFailure.Target.spaces(profileID)
        // A file that exists but won't decode (a newer Vane's data after a downgrade, or a
        // damaged write) is copied aside before the repair below replaces it.
        if previous == nil, SnapshotPersistence.isFile(destination) {
            guard let copy = SnapshotPersistence.keepUnreadable(destination) else {
                reportSaveFailure(target, message: "The saved Spaces couldn’t be read or copied, so they were left untouched. Check storage and folder access.")
                return false
            }
            reportSaveFailure(.unreadableSpaces(profileID),
                              message: "Vane couldn’t read this profile’s saved Spaces, possibly because a newer version of Vane saved them. The original was kept as \(copy.lastPathComponent) in the data folder.")
        }
        // The committed document has already been decoded without filtering foreign
        // rows. Only an exact owned snapshot may skip encoding and the atomic rewrite;
        // missing, damaged or unreconciled metadata still takes the repair path below.
        if previous == owned {
            clearSaveFailure(target)
            return true
        }
        let message = "The last saved version is safe. Check storage and folder access, then make the change again."
        do {
            let data = try JSONEncoder().encode(owned)
            guard SnapshotPersistence.write(data, to: destination,
                                            onFailure: { error in
                self.reportSaveFailure(target, message: message, error: error)
            }) else { return false }
        } catch {
            reportSaveFailure(target, message: message, error: error)
            return false
        }
        // The file now holds exactly `owned`; spare the next reader a re-read and decode.
        if let stamp = spacesStamp(profileID) { decodedSpaces[profileID] = (stamp, owned, true) }
        clearSaveFailure(target)
        if previous != owned { spacesRevision += 1 }
        // A Space made, deleted or moved within its profile. Name every Space where it
        // stood before this write, then let the new list fill this profile's places: the
        // deleted one leaves, a new one lands beside its own profile's Spaces, and the
        // saved order never names a Space that is gone.
        if !spaceOrder.isEmpty, previous?.map(\.id) != owned.map(\.id) {
            let before = Spaces.strip(profiles: profiles, spacesOf: {
                $0.id == profileID ? previous ?? [] : self.spaces(for: $0.id)
            }, order: spaceOrder).map(\.id)
            saveSpaceOrder(Spaces.strip(profiles: profiles, spacesOf: {
                $0.id == profileID ? owned : self.spaces(for: $0.id)
            }, order: before).map(\.id))
        }
        return true
    }

    /// Migrate profiles that predate Spaces. A saved empty list is intentional and stays
    /// empty, including when the user deletes or moves away the profile's last Space.
    ///
    /// A profile without a Spaces file is brand new or predates Spaces. Older profiles
    /// have tabs to account for: the pinned rows Vane kept in a profile-level
    /// defaults key, and the Today tabs the caller hands in from the session file.
    ///
    /// The key is the awkward half. It was written by *any* window whose `currentSpaceID`
    /// was nil or stale, so a profile can have Spaces **and** a stranded set of rows — and
    /// nothing reads that key any more, so leaving it there loses those tabs for good.
    /// So the merge is unconditional: with Spaces already present the rows go into the
    /// last-used one (else the first), never into a Space of their own.
    ///
    /// The key is only removed once the Spaces holding those rows are demonstrably on disk.
    /// If the write failed, the profile's Spaces are
    /// returned as they were and the key is left for the next launch to try again — one
    /// launch in the old spaceless shape beats a silently emptied Pinned section.
    ///
    /// `sessionTabs` is *only* ever the session being restored. Every other caller passes
    /// nothing: reading the session file here would fold the pages a user just refused
    /// ("Start Fresh", or `restoreSession` off) into their Space permanently.
    ///
    /// `spaces(for:)` above stays a plain read: it is called from a private window's chrome
    /// and from `check()`, and neither may create a Space as a side effect of looking.
    @discardableResult
    package func ensureSpaces(for profile: Profile, defaults: UserDefaults = .vane,
                      sessionTabs: [URL] = []) -> [Space] {
        if let data = try? Data(contentsOf: Self.spacesURL(for: profile.id, in: directory)),
           let saved = try? JSONDecoder().decode([Space].self, from: data), saved.isEmpty {
            return []
        }
        let key = TabStore.defaultsKey(.pinned, profile.id)
        let stranded = (defaults.stringArray(forKey: key) ?? []).compactMap(URL.init(string:))
        let existing = spaces(for: profile.id)

        if !existing.isEmpty {
            guard !stranded.isEmpty else { return existing }
            // The Space the user was last looking at is the one those rows were pinned in
            // front of; the first Space is the fallback when that is gone.
            let last = TabStore.lastSpaceID(for: profile.id, defaults: defaults)
            var merged = existing
            let i = merged.firstIndex { $0.id == last } ?? 0
            merged[i].pinnedTabURLs = Spaces.mergedPins(merged[i].pinnedTabURLs ?? [], stranded)
            guard saveSpaces(merged, for: profile.id),
                  spaces(for: profile.id) == merged else { return existing }
            defaults.removeObject(forKey: key)
            return merged
        }

        let space = Spaces.firstSpace(profileID: profile.id, name: profile.name,
                                      colorHex: profile.colorHex, pinned: stranded,
                                      today: sessionTabs)
        guard saveSpaces([space], for: profile.id),
              spaces(for: profile.id).contains(where: { $0.id == space.id }) else { return existing }
        defaults.removeObject(forKey: key)
        return [space]
    }

    /// A synced or hand-edited order is data, not a promise: no duplicates, and no more
    /// entries than any library could own. Unknown ids stay; `Spaces.strip` skips them, and
    /// the Space they name may simply not have arrived on this Mac yet.
    static let spaceOrderLimit = 10_000
    package static func validSpaceOrder(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return Array(ids.filter { seen.insert($0).inserted }.prefix(spaceOrderLimit))
    }

    /// Replace the global order. False only when profiles.json could not be written; the
    /// order is kept in memory either way, like every other unsaved profile change.
    @discardableResult
    package func saveSpaceOrder(_ ids: [UUID]) -> Bool {
        let order = Self.validSpaceOrder(ids)
        guard order != spaceOrder else { return true }
        spaceOrder = order
        return persist()
    }

    /// Move one Space along the global strip, `Spaces.reordered`'s `from`/`to`. Only the
    /// order changes, never which profile owns a Space. A move past another profile's
    /// Spaces writes the global order alone; a move past one of its own also rewrites
    /// that profile's `spaces.json`, which is the order older versions and sync read.
    @discardableResult
    func reorderSpace(from: Int, to: Int) -> Bool {
        let current = allSpaces
        guard current.indices.contains(from) else { return false }
        let next = Spaces.reordered(current, from: from, to: to)
        // A drop where it already stands moves nothing, and must not start a saved order.
        guard next.map(\.id) != current.map(\.id) else { return true }
        let profileID = current[from].profileID
        let saved = saveSpaceOrder(next.map(\.id))
        return saveSpaces(next.filter { $0.profileID == profileID }, for: profileID) && saved
    }

    @discardableResult
    package func createSpace(name: String, in profileID: UUID) -> Space {
        let space = Space(name: name, profileID: profileID)
        saveSpaces(spaces(for: profileID) + [space], for: profileID)
        return space
    }

    /// Insert-or-replace, into the file of the profile the space says it belongs to.
    @discardableResult
    package func updateSpace(_ space: Space) -> Bool {
        var all = spaces(for: space.profileID)
        if let i = all.firstIndex(where: { $0.id == space.id }) { all[i] = space } else { all.append(space) }
        return saveSpaces(all, for: space.profileID)
    }

    /// Deleted, or moved to another profile — either way it is off this profile's list, so no
    /// window here may go on keeping its pages alive behind the Space it is showing: there is
    /// no strip left that could ever draw them again. See `Stash`.
    @discardableResult
    package func deleteSpace(_ id: UUID, in profileID: UUID) -> Bool {
        let all = spaces(for: profileID)
        guard all.contains(where: { $0.id == id }),
              saveSpaces(all.filter { $0.id != id }, for: profileID) else { return false }
        TabStore.forgetStashes(space: id, profileID: profileID)
        return true
    }

    /// Re-home a Space with the state stored outside spaces.json. The destination is written
    /// first; a failed write leaves the source intact, where its windows can still find it.
    /// Easel documents belong to their profile. Moving only their addresses would strand
    /// the tabs in another repository, so those tabs must be removed before this operation.
    func spaceContainsEasels(_ space: Space) -> Bool {
        let urls = space.tabURLs + (space.pinnedTabURLs ?? [])
        if urls.contains(where: { EaselAddress.boardID($0) != nil }) { return true }
        let state = Suspension.SpaceState.load(space: space.id, profileID: space.profileID, in: directory)
        return state.values.contains { $0.page.flatMap(EaselAddress.boardID) != nil }
    }

    @discardableResult
    package func moveSpace(_ id: UUID, from source: UUID, to destination: UUID,
                   defaults: UserDefaults = .vane) -> Space? {
        guard !movingSpace else { return nil }
        let sourceSpaces = spaces(for: source)
        guard source != destination,
              profiles.contains(where: { $0.id == destination }),
              let original = sourceSpaces.first(where: { $0.id == id }),
              !spaceContainsEasels(original) else { return nil }
        let destinationSpaces = spaces(for: destination)
        guard !destinationSpaces.contains(where: { $0.id == id }) else { return nil }

        let state = Suspension.SpaceState.load(space: id, profileID: source, in: directory).mapValues(\.withoutInteractionState)
        guard Suspension.SpaceState.save(state, space: id, profileID: destination,
                                         in: directory) else { return nil }
        var moved = original
        moved.profileID = destination
        guard saveSpaces(destinationSpaces + [moved], for: destination) else {
            Suspension.SpaceState.remove(space: id, profileID: destination, in: directory)
            return nil
        }
        guard saveSpaces(sourceSpaces.filter { $0.id != id }, for: source) else {
            _ = saveSpaces(destinationSpaces, for: destination)
            Suspension.SpaceState.remove(space: id, profileID: destination, in: directory)
            return nil
        }
        for kind in [TabKind.pinned, .today] {
            let old = TabStore.shapeKey(kind, space: id, profileID: source)
            let new = TabStore.shapeKey(kind, space: id, profileID: destination)
            if let shape = defaults.data(forKey: old) { defaults.set(shape, forKey: new) }
            else { defaults.removeObject(forKey: new) }
            defaults.removeObject(forKey: old)
        }
        _ = Suspension.SpaceState.remove(space: id, profileID: source, in: directory)
        TabStore.forgetStashes(space: id, profileID: source)
        return moved
    }

    private var activeTransactions = 0
    private var transactionWaiters: [CheckedContinuation<Void, Never>] = []
    private func finishTransaction() {
        activeTransactions -= 1
        guard activeTransactions == 0 else { return }
        let waiting = transactionWaiters; transactionWaiters = []; waiting.forEach { $0.resume() }
    }
    package func waitForTransactions() async {
        while activeTransactions > 0 { await withCheckedContinuation { transactionWaiters.append($0) } }
    }
    private var movingSpace = false
    @discardableResult
    func moveSpaceAsync(_ id: UUID, from source: UUID, to destination: UUID,
                   defaults: UserDefaults = .vane) async -> Space? {
        guard !movingSpace, !AppLifecycle.shared.persistenceExitInProgress else { return nil }
        activeTransactions += 1; defer { finishTransaction() }
        movingSpace = true; defer { movingSpace = false }
        await Suspension.SpaceState.prepare(profiles: [source, destination], in: directory)
        let sourceSpaces = spaces(for: source)
        guard source != destination,
              profiles.contains(where: { $0.id == destination }),
              let original = sourceSpaces.first(where: { $0.id == id }),
              !spaceContainsEasels(original) else { return nil }
        let destinationSpaces = spaces(for: destination)
        guard !destinationSpaces.contains(where: { $0.id == id }) else { return nil }

        let state = Suspension.SpaceState.load(space: id, profileID: source, in: directory).mapValues(\.withoutInteractionState)
        guard await Suspension.SpaceState.saveAsync(state, space: id, profileID: destination,
                                         in: directory) else { return nil }
        // Recheck both inventories after IO before publishing either list. Another
        // window may have edited a Space or deleted a profile while this task yielded.
        guard profiles.contains(where: { $0.id == source }), profiles.contains(where: { $0.id == destination }),
              spaces(for: source) == sourceSpaces, spaces(for: destination) == destinationSpaces else {
            _ = await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        var moved = original
        moved.profileID = destination
        guard saveSpaces(destinationSpaces + [moved], for: destination) else {
            await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        guard saveSpaces(sourceSpaces.filter { $0.id != id }, for: source) else {
            _ = saveSpaces(destinationSpaces, for: destination)
            await Suspension.SpaceState.removeAsync(space: id, profileID: destination, in: directory)
            return nil
        }
        for kind in [TabKind.pinned, .today] {
            let old = TabStore.shapeKey(kind, space: id, profileID: source)
            let new = TabStore.shapeKey(kind, space: id, profileID: destination)
            if let shape = defaults.data(forKey: old) { defaults.set(shape, forKey: new) }
            else { defaults.removeObject(forKey: new) }
            defaults.removeObject(forKey: old)
        }
        _ = await Suspension.SpaceState.removeAsync(space: id, profileID: source, in: directory)
        TabStore.forgetStashes(space: id, profileID: source)
        return moved
    }
}

// Committed, identity-preserving entry points for portable library reconciliation.
extension ProfileManager {
    package func ensureICloudProfile(_ id: UUID) throws {
        try ICloudApplyContext.check()
        guard profileListReadable, !deletedProfileIDs.contains(id), id != Profile.incognito.id else { throw CocoaError(.fileReadCorruptFile) }
        if profiles.contains(where: { $0.id == id }) { return }
        try markICloudPlaceholder(id, category: "profiles", placeholder: true)
        try mergeICloudProfile(Profile(id: id, name: "Synced profile"), placeholder: true)
    }

    package func mergeICloudProfile(_ profile: Profile, position: Int? = nil, placeholder: Bool = false) throws {
        guard profile.id != Profile.incognito.id, !deletedProfileIDs.contains(profile.id), profileListReadable else {
            throw CocoaError(.fileWriteUnknown)
        }
        var next = profiles.filter { $0.id != profile.id }
        let old = profiles.firstIndex { $0.id == profile.id } ?? next.count
        next.insert(profile, at: min(max(0, position ?? old), next.count))
        try ICloudApplyContext.check()
        guard persist(Disk(profiles: next, activeID: activeID, spaceOrder: spaceOrder)) else { throw CocoaError(.fileWriteUnknown) }
        profiles = next
        if !placeholder { try markICloudPlaceholder(profile.id, category: "profiles", placeholder: false) }
    }

    private func iCloudPlaceholders() throws -> [String: Set<UUID>] {
        if let iCloudPlaceholderCache { return iCloudPlaceholderCache }
        let file = directory.appendingPathComponent("icloud-parent-placeholders.json")
        let markers: [String: Set<UUID>]
        do { markers = try JSONDecoder().decode([String: Set<UUID>].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { markers = [:] }
        iCloudPlaceholderCache = markers
        return markers
    }

    package func markICloudPlaceholder(_ id: UUID, category: String, placeholder: Bool, profileID: UUID? = nil) throws {
        try ICloudApplyContext.check()
        var markers = try iCloudPlaceholders()
        let key = profileID.map { category + ":" + $0.uuidString.lowercased() } ?? category
        if (markers[key]?.contains(id) == true) == placeholder { return }
        if placeholder { markers[key, default: []].insert(id) }
        else { markers[key]?.remove(id) }
        let file = directory.appendingPathComponent("icloud-parent-placeholders.json")
        try ICloudApplyContext.check()
        guard SnapshotPersistence.write(try JSONEncoder().encode(markers), to: file) else { throw CocoaError(.fileWriteUnknown) }
        iCloudPlaceholderCache = markers
    }

    package func isICloudPlaceholder(_ id: UUID, category: String, profileID: UUID? = nil) throws -> Bool {
        let key = profileID.map { category + ":" + $0.uuidString.lowercased() } ?? category
        return try iCloudPlaceholders()[key]?.contains(id) == true
    }

    package func committedICloudSpaces(for id: UUID) throws -> [Space] {
        let file = Self.spacesURL(for: id, in: directory)
        do {
            let spaces = try JSONDecoder().decode([Space].self, from: Data(contentsOf: file))
            guard spaces.allSatisfy({ $0.profileID == id }), Set(spaces.map(\.id)).count == spaces.count else { throw CocoaError(.fileReadCorruptFile) }
            return spaces
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    package func commitICloudProfiles() throws {
        guard profileListReadable, retryProfileSave() else { throw CocoaError(.fileWriteUnknown) }
    }
}
