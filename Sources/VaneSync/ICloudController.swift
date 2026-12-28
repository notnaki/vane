import vane
import VaneAI
import VaneCore
import VanePasswords
import VaneSpaceTools
import AppKit
import Combine
import CloudKit
import Foundation

@MainActor package final class ICloudController: ObservableObject {
    private static var activeInstance: ICloudController?
    package static let shared: ICloudController = {
        let controller = ICloudController()
        activeInstance = controller
        return controller
    }()
    static func quiesceIfRunning() { activeInstance?.revoke(); activeInstance?.stopped = true }
    static func suspendIfRunning() async { await activeInstance?.suspend() }
    static func finishIfRunning() async { await activeInstance?.flushAndStop() }
    static func resumeIfRunning() { activeInstance?.start() }
    static func requestSyncIfRunning() {
        guard let controller = activeInstance, controller.masterEnabled, !controller.stopped else { return }
        Task { @MainActor in await controller.syncSoon() }
    }
    @Published private(set) var masterEnabled: Bool
    @Published private(set) var enabledCategories: Set<ICloudCategory>
    @Published private(set) var busy = false
    @Published private(set) var status = "iCloud sync is off"
    @Published package private(set) var lastError: String?
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var needsAccountConsent = false
    @Published private(set) var secretConflicts: [ICloudSecrets.Conflict] = []
    @Published private(set) var pendingRemoval = false
    let canEnable: Bool
    let library: ICloudLibraryAdapter?
    var credentialReviewBridge: ICloudSecrets? { secrets }
    func credentialReviewAdmission(for conflict: ICloudSecrets.Conflict) -> @MainActor () -> Bool {
        let token = generation
        return { [weak self] in
            guard let self else { return false }
            return self.admitted(token) && self.enabledCategories.contains(conflict.category)
        }
    }
    private let directory: URL
    private let defaults: UserDefaults
    private let transport: any ICloudTransport
    private let adapters: [any ICloudAdapter]
    private let secrets: ICloudSecrets?
    private let recovery: @MainActor () async throws -> Void
    private let deviceID: String
    private var journal: ICloudJournal?
    private var generation: UInt64 = 0
    private var stopped = false
    private var started = false
    /// Whether a sync of this launch has told the adapters whose data theirs is. Until then they
    /// know nothing of what other devices sent, and a capture would record it all as deleted here.
    private var accountBound = false
    private var polling: Task<Void, Never>?
    private var activeSync: Task<Void, Never>?
    private var activeAdmission: ICloudAdmission?
    private var activeSyncID: UUID?
    private var syncAgain = false
    /// Between the parts of a first sync, a new Mac's one empty Space (`untouchedFirstSpace`): after
    /// one part there are more Spaces. Empty once iCloud turns out to have it too: then it is
    /// another Mac's, tabs and all, and not this one's to drop.
    private static let firstSpace = "icloud.firstSpace"
    private var removalInProgress = false
    private var wake: NSObjectProtocol?
    private var accountChange: AnyCancellable?
    private var historyCleared: AnyCancellable?
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    package init(directory: URL = Store.directory, defaults: UserDefaults = .vane,
         transport: (any ICloudTransport)? = nil, adapters: [any ICloudAdapter]? = nil,
         secrets: ICloudSecrets? = nil, recovery: (@MainActor () async throws -> Void)? = nil) {
        self.directory = directory; self.defaults = defaults
        let known = defaults.string(forKey: "icloud.deviceID")
        deviceID = known ?? UUID().uuidString
        defaults.set(deviceID, forKey: "icloud.deviceID")
        // Made once and kept with the settings: none beside a journal means the settings were reset.
        if known == nil, FileManager.default.fileExists(atPath: ICloudJournal.file(in: directory).path) { defaults.set(true, forKey: Self.settingsReset) }
        masterEnabled = defaults.bool(forKey: "icloud.enabled")
        needsAccountConsent = defaults.bool(forKey: "icloud.needsAccountConsent")
        enabledCategories = Set(ICloudCategory.allCases.filter { category in
            defaults.object(forKey: Self.key(category)) as? Bool ?? category.defaultEnabled
        })
        if let transport {
            self.transport = transport; canEnable = true
        } else {
            self.transport = ICloudKitTransport()
            switch ICloudKitTransport.capability() {
            case .success: canEnable = true
            case .failure(let error): canEnable = false; status = error.localizedDescription
            }
        }
        if let adapters {
            self.adapters = adapters
            library = adapters.compactMap { $0 as? ICloudLibraryAdapter }.first
            self.secrets = secrets
        } else {
            let library = ICloudLibraryAdapter(directory: directory, defaults: defaults, deviceID: deviceID)
            self.library = library
            self.adapters = [library, ICloudContentAdapter(manager: library.profiles, defaults: defaults),
                             ICloudPreferencesAdapter(directory: directory, defaults: defaults),
                             ICloudExtensionStorageAdapter(directory: directory,
                                 profileIDs: { library.profiles.profiles.map(\.id) },
                                 ensureProfile: { try library.profiles.ensureICloudProfile($0) })]
            self.secrets = secrets ?? ICloudSecrets()
        }
        self.recovery = recovery ?? {
            await ImportOperations.drain()
            await PendingSessionTransactions.drain()
            await ProfileManager.shared.waitForTransactions()
            await Library.waitForMoves()
            try await Store.flushAllPendingWrites()
            try await EaselStore.flushAll(directory: directory)
            guard ProfileManager.shared.retryProfileSave(), Session.enqueueSave(), await Session.flushPersistence() else {
                throw ICloudFailure.storage("Your current library could not be saved before enabling iCloud sync.")
            }
            let library = BackupLibrary(directory: directory, defaults: defaults, domain: UserDefaults.vaneDomain)
            try await BackupWorker.shared.run {
                let archive = try library.capture(reason: .automatic)
                _ = try BackupRecovery(library: library).save(archive)
            }
        }
        lastSuccess = defaults.object(forKey: "icloud.lastSuccess") as? Date
        if needsAccountConsent, canEnable { status = "Review your Apple Account" }
        self.secrets?.onStatusChange = { [weak self] in self?.refreshSecretStatus() }
        self.secrets?.onSyncRequested = { [weak self] in await self?.syncSoon() }
        let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.masterEnabled else { return }
                // Also posted for a new password, or signing out and back in to the same account.
                // Nothing moves until a sync has compared the account, which asks for a review
                // when it is another one.
                self.revoke()
                Task { await self.syncSoon() }
            }
        }
        accountChange = AnyCancellable { NotificationCenter.default.removeObserver(observer) }
        let cleared = NotificationCenter.default.addObserver(forName: Store.visitsRemoved, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetHistoryWhileOff() }
        }
        historyCleared = AnyCancellable { NotificationCenter.default.removeObserver(cleared) }
    }

    private func refreshSecretStatus() {
        guard let secrets else { return }
        Motion.list { secretConflicts = secrets.conflicts }
        if !secrets.resetObserved.isEmpty {
            let removed = secrets.resetObserved
            revoke(); enabledCategories.subtract(removed); saveSwitches()
            status = "Credentials were removed from iCloud. Review the affected categories before merging again."
        } else if let error = secrets.lastError { lastError = error }
        else if !secrets.conflicts.isEmpty {
            lastError = "Conflicting credential changes were kept. Review saved credentials before relying on the synced copy."
        }
    }

    private static func key(_ category: ICloudCategory) -> String { "icloud.category." + category.rawValue }
    /// The journal as a round that applied all of it left it. A round that finds it the same,
    /// and is sent nothing, has nothing to do here.
    private var settled: (revision: UUID, enabled: Set<ICloudCategory>, at: Date)?
    /// Minutes in a row with nothing of Vane on screen; see `polls`.
    private var unseen = 0
    private func revoke() {
        syncAgain = false; settled = nil
        generation &+= 1
        activeAdmission?.revoke()
        activeSync?.cancel()
        transport.revoke()
        secrets?.pause()
    }
    private func requireAccountReview() {
        revoke(); defaults.removeObject(forKey: Self.firstSpace); masterEnabled = false; needsAccountConsent = true; saveSwitches()
        lastError = ICloudFailure.accountChanged.localizedDescription; status = "Review your Apple Account"
    }
    private func saveSwitches() {
        defaults.set(masterEnabled, forKey: "icloud.enabled")
        defaults.set(needsAccountConsent, forKey: "icloud.needsAccountConsent")
        for category in ICloudCategory.allCases { defaults.set(enabledCategories.contains(category), forKey: Self.key(category)) }
        if !defaults.synchronize() { lastError = "Vane could not save your iCloud choices. Sync is paused."; masterEnabled = false }
    }

    package func start() {
        stopped = false
        guard !started else { return }
        started = true
        wake = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // ponytail: adapters diff full snapshots and owners have no change hook, so every
            // sync captures everything. Activation only skips a sync the poll just ran; a
            // dirty-category capture needs change marks from each local owner first.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.unseen = 0     // what is changed now is sent within a minute of being covered again
                guard (self.lastSuccess?.timeIntervalSinceNow ?? -.infinity) < -60 else { return }
                Task { @MainActor in await self.syncNow() }
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(15)) } catch { return }
                guard let self, !self.stopped else { return }
                // A round that failed is tried again at the usual pace.
                let seen = NSApplication.shared.occlusionState.contains(.visible)
                self.unseen = seen || self.lastError != nil ? 0 : self.unseen + 1
                if Self.polls(unseen: self.unseen) { await self.syncNow() }
            }
        }
        Task {
            do { if !(try await checkPendingRemoval()) { await syncNow() } }
            catch {
                revoke(); masterEnabled = false; pendingRemoval = true; saveSwitches()
                lastError = error.localizedDescription; status = "An unfinished iCloud removal needs attention"
            }
        }
    }

    /// Whether to sync at the `unseen`th minute with every window covered, minimised or on
    /// another Space, or the display off. The first two send what was changed just before; then
    /// every tenth, as each reads the whole library and asks iCloud. Coming back syncs at once.
    nonisolated static func polls(unseen: Int) -> Bool { unseen < 3 || unseen.isMultiple(of: 10) }

    func setEnabled(_ enabled: Bool, for category: ICloudCategory) {
        revoke()
        if enabled { enabledCategories.insert(category) } else { enabledCategories.remove(category) }
        if enabled && category.isSecret { secrets?.acknowledgeReset(enabled: [category]) }
        saveSwitches()
        if !enabled { status = "\(category.title) sync is off; existing copies are kept" }
        if !enabled && category == .history { forgetHistoryWhileOff() }
        // What was up to date is not with one more, and a sync under way just ended (`revoke`).
        if enabled && masterEnabled { Task { await syncSoon() } }
    }

    /// With History off, the journal keeps no record of visits: no URL outlives a clear, and
    /// no deletion is ever sent for it. Waits out a sync that began with History on.
    private func forgetHistoryWhileOff() {
        guard !enabledCategories.contains(.history), !Self.halted else { return }
        Task { @MainActor in
            if busy { await withCheckedContinuation { completionWaiters.append($0) } }
            guard !enabledCategories.contains(.history), !Self.halted else { return }
            do {
                guard let journal = try await existingJournal() else { return }
                try await journal.forget([.history])
            } catch { lastError = error.localizedDescription }
        }
    }
    func selectAll() {
        revoke()
        enabledCategories = Set(ICloudCategory.allCases)
        secrets?.acknowledgeReset(enabled: enabledCategories.filter(\.isSecret))
        saveSwitches()
        if masterEnabled { Task { await syncSoon() } }
    }
    func setMasterEnabled(_ enabled: Bool) async {
        if enabled && removalInProgress { return }
        revoke()
        if !enabled { masterEnabled = false; status = "iCloud sync is off"; saveSwitches(); return }
        let admitted = generation
        if busy { await withCheckedContinuation { completionWaiters.append($0) } }
        guard !removalInProgress, generation == admitted else { return }
        lastError = nil
        guard canEnable else { lastError = "This Vane build is not provisioned for iCloud. Use an iCloud-enabled signed build."; return }
        do {
            if try await checkPendingRemoval() { return }
            guard generation == admitted else { return }
            try await recovery()
            guard generation == admitted else { return }
            secrets?.acknowledgeReset(enabled: enabledCategories.filter(\.isSecret))
            masterEnabled = true; stopped = false; lastError = nil; needsAccountConsent = false
            saveSwitches()
            await syncNow()
        } catch {
            guard generation == admitted else { return }
            lastError = error.localizedDescription; status = "iCloud sync is paused"
        }
    }

    /// What was in settings that were reset is missing here, not deleted, and what is there now is
    /// what Vane starts with. As on a new Mac, these take in what iCloud holds before they send.
    private static let settingsReset = "icloud.settingsReset"
    private static let inSettings: Set<ICloudCategory> = [.favourites, .recentlyClosedTabs, .boosts, .appearance, .readerPreferences,
        .search, .keyboardShortcuts, .portablePreferences, .siteSettings, .contentBlocking]
    private func prepareJournal() async throws -> ICloudJournal {
        let journal: ICloudJournal
        if let open = self.journal { journal = open } else {
            let directory = directory, deviceID = deviceID
            let opened = try await Task.detached(priority: .utility) { try ICloudJournal(directory: directory, deviceID: deviceID) }.value
            // Another caller may have opened it meanwhile; one actor owns the file.
            if let open = self.journal { journal = open } else { journal = opened; self.journal = opened }
        }
        let anew: [(String, Set<ICloudCategory>)] = [(Self.settingsReset, Self.inSettings), (ProfileManager.madeAgain, [.profiles])]
        for (key, categories) in anew where defaults.bool(forKey: key) {
            if key == ProfileManager.madeAgain, let library {
                try await journal.noteLost(besides: Set(library.profiles.profiles.map(\.id)))
            }
            try await journal.forget(categories)
            defaults.removeObject(forKey: key)
        }
        if await journal.deviceID != deviceID { try await journal.adopt(device: deviceID) }
        return journal
    }
    /// The journal, if this Mac has one, without creating it.
    private func existingJournal() async throws -> ICloudJournal? {
        guard journal != nil || FileManager.default.fileExists(atPath: directory.appendingPathComponent("icloud-journal.json").path) else { return nil }
        return try await prepareJournal()
    }
    private func checkPendingRemoval() async throws -> Bool {
        let pending = try await transport.hasPendingRemovals()
        pendingRemoval = pending
        if pending {
            revoke(); masterEnabled = false; saveSwitches()
            status = "Finish the previously confirmed iCloud removal before enabling sync"
        }
        return pending
    }
    private func admitted(_ value: UInt64) -> Bool { generation == value && masterEnabled && !stopped && !Task.isCancelled }

    /// Capture reuses the journal's baseline items where a Mac's own copy can differ from the
    /// shared one without having been edited: extensions, saved pages, a pinned tab's title and
    /// a Today folder's place (`ICloudLibraryAdapter.settledTitle`, `settledPlace`).
    private static let settling: Set<ICloudCategory> = [.extensions, .pinnedTabs, .sidebarFolders, .easels, .offlineArticles, .portablePreferences]
    private func captureAdapter(_ adapter: any ICloudAdapter, _ categories: Set<ICloudCategory>,
                                journal: ICloudJournal, merged: Bool = false) async throws -> [ICloudItem] {
        let settling = categories.intersection(Self.settling)
        guard !settling.isEmpty else { return try await adapter.capture(categories) }
        // After an apply, what was just merged: the baseline is still the copy from before it.
        let baseline = merged ? Dictionary(await journal.items(enabled: settling).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            : await journal.baseline(settling)
        return try await ICloudPreferencesAdapter.$extensionBaseline.withValue(baseline) { try await adapter.capture(categories) }
    }

    /// What the launch that committed a backup restore read of the restored library, for
    /// the journal (`ICloudJournal.noteRestore`). Saved in the marker `BackupRestore`
    /// writes, empty until then, so every later launch gets the same answer.
    package struct RestoreSnapshot: Codable, Equatable {
        /// Every identity of each category read, as restored. A category missing was not read.
        package var restored: [ICloudCategory: Set<String>] = [:]
        /// The restored profiles and Spaces; nil if not read.
        package var inventory: [ICloudDeletionFence]?
        /// When the read began: what iCloud received after it was changed since the restore.
        var at: Date?
    }
    private var restoreRead: Task<Void, Never>?

    /// Each launch, before a window or a store makes an empty one in its place: a file that is not
    /// there took what it held with it, and the next sync would delete that on every device. Naming
    /// one a profile never had costs nothing. Open tabs and downloads are this Mac's own rows.
    package static func markMissingFiles(of profiles: [UUID], in directory: URL) {
        func missing(_ url: URL) -> Bool { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0) == 0 }
        var lost: [UUID: Set<ICloudCategory>] = [:]
        for id in profiles {
            let files: [(URL, Set<ICloudCategory>)] = [
                (ProfileManager.spacesURL(for: id, in: directory), ICloudJournal.inSpaces),
                (ProfileManager.dbURL(for: id, in: directory), [.bookmarks, .history]),
                (EaselStore.file(profileID: id, directory: directory), [.easels]),
                (ReadingQueueFiles.profileURL(id, in: directory), [.readingQueue, .offlineArticles]),
                (WorkspaceTemplates.url(profile: id, directory: directory), [.spaceTemplates]),
                (ExtensionCodeStore(profileID: id, directory: directory).index, [.extensions, .extensionSyncData])]
            for (file, categories) in files where missing(file) { lost[id, default: []].formUnion(categories) }
        }
        do { try ICloudJournal.markLost(lost, in: directory) }
        catch { NSLog("[vane] could not note missing files for iCloud: %@", String(describing: error)) }
    }

    /// The first launch after a backup restore, before any window opens and so before
    /// anything the user does: reads the restored library's identities and saves them in
    /// the marker, for the journal's next use (`applyRestoreSnapshot`), whether or not
    /// iCloud is on. The read writes nothing and waits on no network
    /// (`ICloudApplyContext.identitiesOnly`); a category it cannot read, or has not read
    /// within `limit`, counts as unread. main.swift calls it only in the launch that
    /// committed the restore, as a later launch could find the library changed; a marker
    /// already read is left as it is, so the answer never changes. With no iCloud journal
    /// there is no baseline to correct, and nothing is read.
    package func recordRestoredLibrary(within limit: Duration = .seconds(5)) async {
        let marker = ICloudJournal.restoreMarker(in: directory)
        guard (try? Data(contentsOf: marker))?.isEmpty == true else { return }
        guard FileManager.default.fileExists(atPath: ICloudJournal.file(in: directory).path) else {
            try? FileManager.default.removeItem(at: marker); return
        }
        let task = Task { @MainActor in
            let read = RestoreRead()
            read.snapshot.at = Date()
            let reading = Task { @MainActor in await self.readRestoredLibrary(into: read) }
            await read.wait(for: reading, upTo: limit)
            reading.cancel()
            // Unsaved, the marker stays empty, and nothing counts as read.
            if let data = try? JSONEncoder().encode(read.snapshot) { try? BackupIO.write(data, marker) }
        }
        restoreRead = task
        await task.value
        restoreRead = nil
    }
    private func readRestoredLibrary(into read: RestoreRead) async {
        // No sync has begun, so there is no admission to answer to.
        await ICloudApplyContext.$admission.withValue(nil) {
            await ICloudApplyContext.$identitiesOnly.withValue(true) {
                if let library, let inventory = try? await library.ancestorInventory() {
                    guard !read.closed else { return }
                    read.snapshot.inventory = inventory
                }
                // History too while its sync is off: once on, its first exchange puts restored
                // visits back over clears made before the restore. Only identities, random
                // sync ids, are kept (`ICloudJournal.forget`).
                let wanted = Self.restoreCorrected.filter(Self.restoredByBackup)
                // History last and on its own: a long one must not cost the rest their read.
                let passes = [wanted.subtracting([.history]), wanted.intersection([.history])]
                for pass in passes {
                    for adapter in adapters {
                        let categories = pass.intersection(adapter.categories)
                        guard !categories.isEmpty else { continue }
                        // One unreadable category must not cost the others theirs.
                        var groups: [(Set<ICloudCategory>, [ICloudItem])] = []
                        if let items = try? await adapter.capture(categories) { groups = [(categories, items)] }
                        else {
                            for category in categories {
                                if let items = try? await adapter.capture([category]) { groups.append(([category], items)) }
                            }
                        }
                        guard !read.closed else { return }
                        for (group, items) in groups {
                            for category in group { read.snapshot.restored[category] = [] }
                            for item in items where group.contains(item.category) { read.snapshot.restored[item.category]?.insert(item.key) }
                        }
                    }
                }
            }
        }
    }

    /// Gives the journal a restore's snapshot before any capture compares against its
    /// baseline, then removes the marker. Every capture, and the flush at quit, does this
    /// first; it reads only the marker. An empty one, never read, counts as nothing read,
    /// and so does one this build cannot use, rather than stop every sync.
    private func applyRestoreSnapshot() async throws {
        await restoreRead?.value
        var lost = try ICloudJournal.lost(in: directory)
        if let profiles = library?.profiles {
            // Every category, not only the library's: the profiles of a list that could not be read
            // would count as deleted, with all that is in them.
            guard profiles.isProfileListReadable else { throw ICloudFailure.storage("The saved profile list couldn’t be read, so nothing was synced.") }
            for profile in profiles.lostProfiles { lost[profile] = Set(ICloudCategory.allCases) }
        }
        if !lost.isEmpty { try await prepareJournal().noteLost(lost) }
        let named = ICloudJournal.lostMarker(in: directory)
        if FileManager.default.fileExists(atPath: named.path) { try FileManager.default.removeItem(at: named) }
        let marker = ICloudJournal.restoreMarker(in: directory)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        var snapshot = RestoreSnapshot()
        do {
            let data = try Data(contentsOf: marker)
            if !data.isEmpty { snapshot = try JSONDecoder().decode(RestoreSnapshot.self, from: data) }
            for fence in snapshot.inventory ?? [] { try fence.validate() }
        } catch {
            NSLog("[vane] iCloud restore record unusable, counting nothing as restored: %@", String(describing: error))
            snapshot = RestoreSnapshot()
        }
        let journal = try await prepareJournal()
        // What the restore left alone keeps its baseline, so a deletion made before the
        // restore still uploads. Only what belonged to a profile it removed leaves.
        let profiles = snapshot.inventory.map { Set($0.filter { $0.kind == .profile }.map(\.profileID)) }
        var kept = Set<String>()
        for category in Self.restoreCorrected {
            for (key, item) in await journal.baseline(category) where !Self.restoredByBackup(item) {
                if let profile = item.profileID, let profiles, !profiles.contains(profile) { continue }
                kept.insert(key)
            }
        }
        try await journal.noteRestore(Self.restoreCorrected, restored: snapshot.restored, keeping: kept,
                                      inventory: snapshot.inventory, at: snapshot.at ?? Date())
        try FileManager.default.removeItem(at: marker)
    }

    /// Records only this Mac writes and other Macs only display: their normal capture
    /// deletes this Mac's rows the restore removed, rather than leave them on show elsewhere.
    static let deviceOwned: Set<ICloudCategory> = [.openTabs, .recentlyClosedTabs, .downloadHistory]
    /// The categories whose journal baseline a restore corrects.
    static let restoreCorrected = Set(ICloudCategory.allCases.filter { !$0.isSecret && !deviceOwned.contains($0) })
    /// Whether a backup restore replaces this Mac's copy of `category`, judged by the
    /// backup's own rules: a file `BackupPaths.isOwned` accepts, or a preference it carries.
    /// Extensions (Extensions/), their storage.sync data and download history live
    /// elsewhere, so a restore leaves them as they were.
    static func restoredByBackup(_ category: ICloudCategory) -> Bool {
        let directory = URL(fileURLWithPath: "/"), profile = UUID()
        enum Source { case file(String), preference(String), keychain }
        func file(_ url: (UUID, URL) -> URL) -> Source { .file(url(profile, directory).lastPathComponent) }
        let source: Source
        switch category {
        case .profiles: source = .file("profiles.json")
        case .spaces, .pinnedTabs, .sidebarFolders: source = file(ProfileManager.spacesURL)
        case .bookmarks, .history: source = file(ProfileManager.dbURL)
        case .openTabs: source = file(ProfileManager.sessionURL)
        case .spaceTemplates: source = file { WorkspaceTemplates.url(profile: $0, directory: $1) }
        case .easels: source = file { EaselStore.file(profileID: $0, directory: $1) }
        case .readingQueue, .offlineArticles:
            source = .file("ReadingQueue/\(profile.uuidString.lowercased())/\(UUID().uuidString.lowercased())/article.json")
        case .contentBlocking: source = .file("FilterLists/\(UUID().uuidString).txt")
        case .extensions: source = .file("Extensions/\(profile.uuidString.lowercased())/installations.json")
        case .extensionSyncData: source = .file("icloud-extension-storage.json")
        case .downloadHistory: source = file(Downloads.listURL)
        case .favourites: source = .preference(TabStore.defaultsKey(.favourite, profile))
        case .recentlyClosedTabs: source = .preference(ProfileManager.defaultsKey("archivedTabs", profile))
        case .boosts: source = .preference(SiteBoostStore.key(profile))
        case .siteSettings: source = .preference(ProfileManager.defaultsKey("siteZoom", profile))
        case .appearance: source = .preference("searchBarTop")
        case .readerPreferences: source = .preference("readerFontSize")
        case .search: source = .preference("searchEngine")
        case .keyboardShortcuts: source = .preference("keybindings.v1")
        case .portablePreferences: source = .preference("warnBeforeQuit")
        case .passwords, .aiKeys: source = .keychain
        }
        switch source {
        case .file(let name): return BackupPaths.isOwned(name)
        case .preference(let key): return !BackupLibrary.isLocalPreference(key)
        case .keychain: return false
        }
    }
    /// Item by item: a category the restore replaces can hold items it does not. Filter
    /// subscriptions live in FilterSubscriptions/, outside the backup.
    static func restoredByBackup(_ item: ICloudItem) -> Bool {
        guard restoredByBackup(item.category) else { return false }
        if item.category == .contentBlocking, item.id.hasPrefix("subscription/") {
            return BackupPaths.isOwned("FilterSubscriptions/subscriptions.json")
        }
        return true
    }

    @discardableResult private func capture(_ enabled: Set<ICloudCategory>, into journal: ICloudJournal, admitted token: UInt64) async throws -> [ICloudItem] {
        try await applyRestoreSnapshot()
        guard admitted(token) else { throw CancellationError() }
        if let library {
            let inventory = try await library.ancestorInventory()
            guard admitted(token) else { throw CancellationError() }
            try await journal.observeAncestorInventory(inventory)
        }
        var items: [ICloudItem] = []
        for adapter in adapters {
            let categories = enabled.intersection(adapter.categories)
            guard !categories.isEmpty else { continue }
            let captured = try await captureAdapter(adapter, categories, journal: journal)
            guard admitted(token) else { throw CancellationError() }
            items.append(contentsOf: captured)
        }
        guard admitted(token) else { throw CancellationError() }
        try await journal.capture(items, enabled: enabled.filter { !$0.isSecret })
        return items
    }

    /// The Sync Now button: applies everything again, for what an apply had to leave out (a
    /// Safari extension whose app has been installed since).
    func syncEverything() async { settled = nil; await syncNow() }

    /// A sync now, or once the one running is over.
    private func syncSoon() async {
        guard masterEnabled, canEnable, !stopped, !removalInProgress else { return }
        if activeSync != nil { syncAgain = true; return }
        await syncNow()
    }

    /// Set by Erase Everything when the data folder was only partly deleted: no sync until
    /// relaunch, or the half-erased library would upload its losses as deletions.
    static var halted = false

    package func syncNow() async {
        guard !Self.halted, activeSync == nil, masterEnabled, canEnable, !stopped, !removalInProgress else { return }
        let identity = UUID()
        let admission = ICloudAdmission()
        activeAdmission = admission
        activeSyncID = identity
        let work = Task { await ICloudApplyContext.$admission.withValue(admission) { await performSync() } }
        activeSync = work
        await work.value
        if activeSyncID == identity {
            activeSync = nil; activeSyncID = nil; activeAdmission = nil
            if syncAgain {
                syncAgain = false
                await syncNow()
            }
        }
    }

    private func performSync() async {
        guard masterEnabled, canEnable, !busy, !stopped else { return }
        let token = generation
        let enabled = enabledCategories
        guard !enabled.isEmpty else { status = "Choose at least one category to sync"; return }
        busy = true; lastError = nil; status = "Checking iCloud…"
        defer {
            busy = false
            let waiters = completionWaiters; completionWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
            if try await checkPendingRemoval() { return }
            guard admitted(token) else { return }
            let journal = try await prepareJournal()
            // A journal from before History was turned off may still hold its visits.
            if !enabled.contains(.history) { try await journal.forget([.history]) }
            let account = try await transport.account()
            guard admitted(token) else { return }
            try await journal.bindAccount(account, allowMerge: false)
            guard admitted(token) else { return }
            try library?.setAccountNamespace(account)
            if let library, library.remoteLost {
                // What other devices have open, have downloaded or keep in folders in Today would
                // count as deleted here. The journal still has it all, and this sync puts it back.
                // That file never had this Mac's own rows, or pinned folders: missing, those were
                // closed or deleted here, and the others have to know.
                let theirs: Set<ICloudCategory> = [.openTabs, .recentlyClosedTabs, .downloadHistory, .sidebarFolders]
                try await journal.noteLost(Dictionary(uniqueKeysWithValues: library.profiles.profiles.map { ($0.id, theirs) })) { [deviceID] item in
                    guard item.category == .sidebarFolders else { return item.id.hasPrefix(deviceID + "|") }
                    return item.fields["section"].flatMap { try? JSONDecoder().decode(TabKind.self, from: $0) } == .pinned
                }
                library.remoteLost = false
            }
            secrets?.setAccountNamespace(account)
            for adapter in adapters.compactMap({ $0 as? ICloudExtensionStorageAdapter }) {
                try await adapter.bindAccount(account)
                guard admitted(token) else { return }
            }
            accountBound = true
            // A Mac new to this account, or to a category, only takes in what is there, then sends
            // in a second round: its fresh install's defaults must not replace years of use elsewhere.
            let joining = await journal.joining(enabled), new = !(await journal.joined)
            // Kept from the first part of iCloud to the last: after one, there are more Spaces than that.
            var first: String? = joining.contains(.spaces) ? defaults.string(forKey: Self.firstSpace) ?? library?.untouchedFirstSpace() : nil
            try await capture(enabled, into: journal, admitted: token)
            guard admitted(token) else { return }
            if enabled.contains(where: { !$0.isSecret }) {
                let fences = try await transport.exchangeFences(await journal.deletionFences())
                guard admitted(token) else { return }
                try await journal.mergeFences(fences, joining: new)
                try library?.applyAncestorFences(fences, enabled: enabled)
                guard admitted(token) else { return }
            }
            let waiting = await journal.pending(enabled: enabled).count
            let pending = await journal.outgoing(enabled: enabled.subtracting(joining)), refetches = await journal.refetches
            status = "Syncing your selected data…"
            let result = try await transport.exchange(pending: pending, enabled: enabled.filter { !$0.isSecret },
                state: await journal.engineState, epochs: await journal.epochs,
                persistState: { [weak self] data in
                    guard await self?.admitted(token) == true else { throw CancellationError() }
                    try await journal.setEngineState(data, expectedAccount: account, refetches: refetches)
                })
            guard admitted(token) else { return }
            let currentAccount = try await transport.account()
            guard admitted(token) else { return }
            guard currentAccount == account else { throw ICloudFailure.accountChanged }
            if let mark = first, result.received.contains(where: {
                $0.category == .spaces && $0.deletion == nil && mark.hasPrefix($0.id)
            }) { first = "" }
            if !result.reset.isEmpty {
                revoke()
                enabledCategories.subtract(result.reset)
                try await journal.reset(result.reset)
                try await journal.setEpochs(result.epochs)
                saveSwitches()
                // This Mac's own removals forget their epochs (`journal.reset`), so what is left
                // is another Mac's removal or iCloud's data deleted in System Settings.
                let removed = ICloudCategory.allCases.filter(result.reset.contains).map(\.title).joined(separator: ", ")
                status = "iCloud data for \(removed) was removed on another Mac or in iCloud settings. Local copies are kept; review your choices to resume."
                return
            }
            guard result.received.allSatisfy({ enabled.contains($0.category) && !$0.category.isSecret }) else {
                throw ICloudFailure.invalid("iCloud returned a disabled data category.")
            }
            // Before any of iCloud's Spaces are here, however this round ends.
            defaults.set(first, forKey: Self.firstSpace)
            // Reading the whole library twice more and writing it all back is a stutter a minute.
            // Once an hour all the same, for anything an apply could not finish.
            let revision = await journal.revision
            let idle = settled.map { $0.revision == revision && $0.enabled == enabled && abs($0.at.timeIntervalSinceNow) < 3600 } == true
                && result.received.isEmpty && result.acknowledged.isEmpty && result.complete && joining.isEmpty && (pending.isEmpty || result.unsent != nil)
            var whole = true
            if !idle {
                // Include edits made while the network was awaiting its response before
                // applying remote fields over the live local owners.
                let beforeApply = try await capture(enabled, into: journal, admitted: token)
                _ = try await journal.merge(result.received, modified: result.modified, joining: joining)
                // Another Mac, copied from this one, writes under this one's identity. The next launch
                // takes a new one (`prepareJournal`): the adapters were given theirs at this one.
                if await journal.sharesDevice, defaults.string(forKey: "icloud.deviceID") == deviceID {
                    defaults.set(UUID().uuidString, forKey: "icloud.deviceID")
                }
                // After a backup restore, what it brought back wins over what was just merged.
                try await journal.reassertRestored(beforeApply, enabled: enabled, complete: result.complete)
                guard admitted(token) else { return }
                let items = await journal.items(enabled: enabled)
                let observed = Dictionary(beforeApply.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                // A page's favourite that is not here has nothing left to delete but what has come
                // since: one added while this runs, or the name of a tab at the same address.
                let deleted = await journal.deleted(enabled: enabled).filter { observed[$0.key] != nil || !$0.isNamedByContent }
                for adapter in adapters {
                    let categories = enabled.intersection(adapter.categories)
                    guard !categories.isEmpty else { continue }
                    try Task.checkCancellation()
                    try await ICloudApplyContext.$baseline.withValue(observed) {
                        try await ICloudApplyContext.$baselineIsComplete.withValue(true) {
                            try await adapter.apply(items.filter { categories.contains($0.category) },
                                deleted: deleted.filter { categories.contains($0.category) }, enabled: categories)
                        }
                    }
                    guard admitted(token) else { return }
                }
                // Read back exactly what each local owner durably accepted. Redacted
                // permissions and local-only details must not turn into echo writes.
                var applied: [ICloudItem] = []
                for adapter in adapters {
                    let categories = enabled.intersection(adapter.categories)
                    if !categories.isEmpty { applied += try await captureAdapter(adapter, categories, journal: journal, merged: true) }
                    guard admitted(token) else { return }
                }
                // Deleted elsewhere and still here: added again while this ran, or not let go yet.
                whole = Set(applied.map(\.key)).isDisjoint(with: deleted.map(\.key))
                try await journal.markApplied(applied, enabled: enabled.filter { !$0.isSecret }, joined: result.complete)
            }
            try await journal.acknowledge(result.acknowledged)
            if let state = result.state { try await journal.setEngineState(state, expectedAccount: account, refetches: refetches) }
            try await journal.setEpochs(result.epochs)
            guard admitted(token) else { return }
            if !result.complete {
                // Only part of iCloud came in: nothing that needs all of it, and fetch the rest now.
                syncAgain = true; status = "Downloading from iCloud…"; return
            }
            if let first { library?.dropFirstSpace(first) }
            defaults.removeObject(forKey: Self.firstSpace)
            // What this round did not send: what is new here, and what was past `outgoing`'s limit.
            if !joining.isEmpty || (pending.count < waiting && !result.acknowledged.isEmpty),
               !(await journal.outgoing(enabled: enabled)).isEmpty { syncAgain = true }
            if !enabled.filter(\.isSecret).isEmpty {
                guard let secrets, secrets.isAvailable else { throw ICloudFailure.unavailable("iCloud Keychain is unavailable in this build. Your local passwords and API keys have been kept.") }
                try await secrets.sync(enabled: enabled.filter(\.isSecret), generationIsCurrent: { [weak self] in self?.admitted(token) == true })
                if !secrets.conflicts.isEmpty {
                    throw ICloudFailure.unavailable("Some saved credentials have conflicting changes from another Mac. Both versions have been kept; review them before relying on the synced copy.")
                }
            }
            guard admitted(token) else { return }
            let pendingExtensions = enabled.contains(.extensionSyncData)
                ? adapters.compactMap { $0 as? ICloudExtensionStorageAdapter }.reduce(0) { $0 + $1.pendingExtensionCount } : 0
            let kept = await journal.kept, local = library?.profiles.profiles.filter { kept.contains($0.id) }.map(\.name) ?? []
            let large = enabled.isDisjoint(with: [.easels, .offlineArticles]) ? 0
                : adapters.compactMap { $0 as? ICloudContentAdapter }.reduce(0) { $0 + $1.keptHere }
            if pendingExtensions > 0 || !whole { settled = nil } else if !idle { settled = (await journal.revision, enabled, .now) }
            if let unsent = result.unsent { throw unsent }
            lastSuccess = .now; defaults.set(lastSuccess, forKey: "icloud.lastSuccess")
            status = pendingExtensions > 0
                ? "Library synced; data for \(pendingExtensions) extension(s) awaits local activation"
                : large > 0 ? "Up to date. \(large) saved article(s) or Easel(s) do not fit in iCloud, so they stay on this Mac only."
                : local.isEmpty ? "Your selected data is up to date"
                : "Up to date. \(local.joined(separator: ", ")) was deleted on another device, so it stays on this Mac only."
        } catch is CancellationError {
            if generation == token { status = "iCloud sync is paused" }
        } catch ICloudSecrets.Failure.resetRequired(let category) {
            revoke(); enabledCategories.remove(category); saveSwitches()
            status = "\(category.title) were removed from iCloud. Turn this category on deliberately to merge local copies again."
        } catch ICloudFailure.accountChanged {
            requireAccountReview()
        } catch {
            guard generation == token else { return }
            lastError = error.localizedDescription; status = "iCloud sync needs attention"
        }
    }

    func mergeWithCurrentAccount() async {
        guard !removalInProgress, canEnable else { return }
        revoke()
        let token = generation
        if busy { await withCheckedContinuation { completionWaiters.append($0) } }
        guard !removalInProgress, generation == token else { return }
        lastError = nil
        do {
            if try await checkPendingRemoval() { return }
            guard generation == token else { return }
            try await recovery()
            guard generation == token else { return }
            let journal = try await prepareJournal()
            guard generation == token else { return }
            let account = try await transport.rebindAccount()
            guard generation == token else { return }
            accountBound = false
            // Quarantine the previous account's extension cache before the journal commits
            // the switch: if this stops halfway, the journal still names the old account and
            // a retry repeats it, rather than adopting an unbound cache for the new one.
            if await journal.resets(for: account) {
                for adapter in adapters.compactMap({ $0 as? ICloudExtensionStorageAdapter }) {
                    try await adapter.bindAccount(account, fresh: true)
                }
            }
            try await journal.bindAccount(account, allowMerge: true)
            guard generation == token else { return }
            needsAccountConsent = false; masterEnabled = true; stopped = false; saveSwitches()
            await syncNow()
        } catch {
            guard generation == token else { return }
            lastError = error.localizedDescription
        }
    }
    func resolveSecretConflict(_ conflict: ICloudSecrets.Conflict, choosing choice: ICloudSecrets.Resolution) async {
        guard masterEnabled, enabledCategories.contains(conflict.category), !busy, let secrets else { return }
        let token = generation
        busy = true; lastError = nil; status = "Resolving the selected credential…"
        defer {
            busy = false
            let waiters = completionWaiters; completionWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
            try await secrets.resolve(conflict, choosing: choice, generationIsCurrent: { [weak self] in self?.admitted(token) == true })
            refreshSecretStatus()
            if admitted(token) { status = secretConflicts.isEmpty ? "Credential choice saved" : "Additional credential changes need review" }
        } catch {
            refreshSecretStatus()
            if generation == token { lastError = error.localizedDescription; status = "Credential choice needs review" }
        }
    }
    func resumeCloudRemoval() async {
        guard !busy, !removalInProgress, canEnable else { return }
        removalInProgress = true
        revoke(); masterEnabled = false; saveSwitches()
        busy = true; lastError = nil; status = "Finishing the previously confirmed iCloud removal…"
        defer {
            removalInProgress = false
            busy = false
            let waiters = completionWaiters; completionWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
            let resumed = try await transport.pendingRemovalCategories()
            try await transport.resumeRemovals()
            pendingRemoval = try await transport.hasPendingRemovals()
            guard !pendingRemoval else { throw ICloudFailure.storage("Some iCloud removals remain pending. Retry with the original Apple Account.") }
            // What the interrupted removal would have done had it finished then.
            if !resumed.isEmpty { try await prepareJournal().reset(resumed) }
            status = "Previously confirmed removal finished. Local copies are kept; sync remains off."
        } catch {
            pendingRemoval = (try? await transport.hasPendingRemovals()) ?? true
            lastError = error.localizedDescription; status = "iCloud removal needs attention"
        }
    }
    func removeCloudData(_ categories: Set<ICloudCategory>) async {
        guard !removalInProgress else { return }
        // Own admission before the first await: no receipt exists yet while
        // account/namespace lookup runs, but re-enabling could already reupload.
        removalInProgress = true
        defer { removalInProgress = false }
        revoke(); masterEnabled = false; saveSwitches()
        if busy { await withCheckedContinuation { completionWaiters.append($0) } }
        busy = true; lastError = nil; status = "Removing selected iCloud data…"
        defer {
            busy = false
            let waiters = completionWaiters; completionWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
            let journal = try await prepareJournal()
            let account = try await transport.account()
            try await journal.bindAccount(account, allowMerge: false)
            let ordinary = categories.filter { !$0.isSecret }
            // Either call below also finishes an earlier confirmed removal that was cut short.
            let earlier = try await transport.pendingRemovalCategories()
            if !ordinary.isEmpty { try await transport.remove(ordinary) }
            else { try await transport.resumeRemovals() }
            if !categories.filter(\.isSecret).isEmpty { try await secrets?.removeCloudData(enabled: categories.filter(\.isSecret)) }
            try await journal.reset(categories.union(earlier))
            pendingRemoval = try await transport.hasPendingRemovals()
            guard !pendingRemoval else { throw ICloudFailure.storage("Earlier iCloud removals are still pending. Finish removal with the original Apple Account.") }
            status = "Selected iCloud data removed. Local copies are kept."
            lastSuccess = nil; defaults.removeObject(forKey: "icloud.lastSuccess")
        } catch {
            pendingRemoval = (try? await transport.hasPendingRemovals()) ?? true
            lastError = error.localizedDescription; status = "iCloud removal needs attention"
        }
    }

    /// Stop applying cloud mutations before restore or quit takes local persistence
    /// ownership. Checkpointing does not wait for network availability.
    func suspend() async {
        revoke(); stopped = true
        if busy { await withCheckedContinuation { completionWaiters.append($0) } }
        polling?.cancel(); polling = nil
        if let wake { NotificationCenter.default.removeObserver(wake); self.wake = nil }
        started = false
    }
    package func pauseAfterRestore() {
        revoke(); masterEnabled = false; saveSwitches()
        status = "Your backup was restored. Review your iCloud categories before merging this library."
    }
    /// Nothing is lost when this fails: the library is saved, and the next sync finds the same
    /// edits. So it says nothing at a quit, which would ask whether to lose unsaved changes.
    func flushAndStop() async {
        await suspend()
        polling?.cancel(); polling = nil
        if let wake { NotificationCenter.default.removeObserver(wake); self.wake = nil }
        started = false
        // After a partial Erase Everything the library is half gone: capturing it would record
        // its losses as deletions for the next launch to upload.
        // Before this launch's first sync reached the account, only history is known in full, and
        // what was cleared of it leaves the journal. That sync finds the other edits later.
        let enabled = accountBound ? enabledCategories : enabledCategories.intersection([.history])
        guard masterEnabled, !enabled.isEmpty, !Self.halted else { return }
        do {
            try await applyRestoreSnapshot()
            let journal = try await prepareJournal()
            var items: [ICloudItem] = []
            for adapter in adapters {
                let categories = enabled.intersection(adapter.categories)
                if !categories.isEmpty { items += try await captureAdapter(adapter, categories, journal: journal) }
            }
            try await journal.capture(items, enabled: enabled.filter { !$0.isSecret })
            try await journal.checkpoint()
        } catch { lastError = error.localizedDescription }
    }
}

/// A restore read in progress: what it has so far, and whether its time is up.
@MainActor private final class RestoreRead {
    var snapshot = ICloudController.RestoreSnapshot()
    private(set) var closed = false
    private var waiter: CheckedContinuation<Void, Never>?
    /// Until `task` ends or `limit` passes. Then nothing more is taken.
    func wait(for task: Task<Void, Never>, upTo limit: Duration) async {
        var timer: Task<Void, Never>?
        await withCheckedContinuation { continuation in
            waiter = continuation
            timer = Task { @MainActor in try? await Task.sleep(for: limit); self.close() }
            Task { @MainActor in await task.value; self.close() }
        }
        timer?.cancel()
    }
    private func close() {
        closed = true
        waiter?.resume(); waiter = nil
    }
}
