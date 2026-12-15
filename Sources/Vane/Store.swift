import AppKit
import Foundation
import Darwin
import SQLite3
import VaneCore

private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

package struct Suggestion: Identifiable, Equatable, Sendable {
    package var id: String { url }
    package let url: String
    package let title: String
    package let bookmarked: Bool
    /// True for a phrase the search engine completed, false for the user's own history and
    /// bookmarks. Only the command bar cares: a completion draws a magnifying glass and no
    /// url, because it is a search that has not happened yet rather than a place. This is
    /// the field `SearchSuggestions.merge` said to add when a list wanted to tell them apart.
    var completion = false
    package init(url: String, title: String, bookmarked: Bool, completion: Bool = false) {
        self.url = url; self.title = title; self.bookmarked = bookmarked; self.completion = completion
    }
}

/// One visit, as the History window lists it: every row, with its own time, rather than the
/// one-row-per-url roll-up the address bar wants. Its id is the visits row, so deleting a
/// line deletes that visit and leaves the other times you went there alone.
package struct Visit: Identifiable, Hashable, Sendable {
    package let id: Int64
    package let url: String
    package let title: String
    package let at: Date

    /// What the row shows when the page never reported a title.
    package var display: String { title.isEmpty ? url : title }
}

/// One page in history, as `chrome.history` reports it.
package struct HistoryPage: Sendable {
    package let id: Int64
    package let url: String
    package let title: String
    package let last: Date
    package let count: Int
}

/// A saved page as shown in the bookmark manager. Folder ids are strings because folders
/// are portable UUIDs; bookmark ids stay SQLite row ids so edits survive title/url changes.
package struct Bookmark: Identifiable, Hashable, Sendable {
    package let id: Int64
    package let url: String
    package let title: String
    package let at: Date
    package let folderID: String?

    package var display: String { title.isEmpty ? url : title }
}

package struct BookmarkFolder: Identifiable, Hashable, Sendable {
    package let id: String
    package let name: String
    let position: Int
}

package struct BookmarkImportItem: Sendable {
    package let url: URL
    package let title: String
    package let folder: String?
    package let at: Date?

    package init(url: URL, title: String, folder: String?, at: Date? = nil) {
        self.url = url; self.title = title; self.folder = folder; self.at = at
    }
}

package struct BookmarkImportResult: Equatable, Sendable {
    package let imported: Int
    package let folders: Int
    package init(imported: Int, folders: Int) { self.imported = imported; self.folders = folders }
}

/// History and bookmarks in one SQLite file.
/// ponytail: sqlite3 ships in the OS, so no wrapper dependency and no Core Data. One
/// interactive connection on the main actor, independent background readers, and one
/// serial worker for atomic imports plus their deferred interactive mutation log.
@MainActor package final class Store {
    package static let historyChanged = Notification.Name("vane.historyChanged")
    package static let historySaveStateChanged = Notification.Name("vane.historySaveStateChanged")
    /// Any write to this store landed (history or bookmarks): what `chrome.bookmarks` watches.
    package static let wrote = Notification.Name("vane.storeWrote")
    /// Pages whose last visit went: `urls`, or `all` when history was cleared outright.
    package static let visitsRemoved = Notification.Name("vane.visitsRemoved")

    /// One open connection per profile, kept for the life of the process.
    private static var cache: [UUID: Store] = [:]
    private static var retiredProfileIDs = Set<UUID>()
    private static var retirements: [UUID: Task<Void, Never>] = [:]

    /// Quit/restore stop new user imports, while late accepted navigation/title changes
    /// enter the replay log. The lifecycle owner drains and checks this log before exit.
    private(set) static var admissionPaused = false
    package static var hasUnflushedWrites: Bool { ImportOperations.hasPendingOperations || !retirements.isEmpty || cache.values.contains { $0.hasPendingWrites } }

    static func setAdmissionPaused(_ paused: Bool) {
        admissionPaused = paused
        if !paused {
            for store in cache.values where store.hasPendingWrites {
                Task { _ = await store.flushPendingWrites() }
            }
        }
    }

    package static func store(for profileID: UUID) -> Store {
        if let hit = cache[profileID] { return hit }
        let fresh = Store(path: profileID == Profile.incognito.id ? ":memory:"
                          : ProfileManager.dbURL(for: profileID, in: directory).path, profileID: profileID)
        cache[profileID] = fresh
        return fresh
    }

    /// Profile deletion: forget, and make any late opener (a website popup navigating
    /// after its profile is gone) get a discarding in-memory store, never a new database.
    /// Separate from `forget` so cleanup elsewhere cannot retire an ID for the process.
    static func retire(_ profileID: UUID) {
        retiredProfileIDs.insert(profileID)
        forget(profileID)
    }

    /// Drop the connection and the files.
    package static func forget(_ profileID: UUID) {
        if retirements[profileID] != nil { return }
        guard let old = cache.removeValue(forKey: profileID) else { removeFiles(profileID); return }
        let waiting = old.hasPendingWrites
        old.discarding = true
        old.lifetime.cancel()
        old.pending.removeAll()
        for cancellation in old.activeImports.values { cancellation.cancel() }
        guard waiting else { old.connection.close(); removeFiles(profileID); return }
        // Synchronous compatibility never blocks the event loop on an active worker.
        retirements[profileID] = Task {
            await retire(old, profileID: profileID)
            retirements[profileID] = nil
        }
    }

    static func forgetAsync(_ profileID: UUID) async {
        forget(profileID)
        if let retirement = retirements[profileID] { await retirement.value }
    }

    private static func retire(_ old: Store, profileID: UUID) async {
        await old.waitForImports()
        while old.replaying { await withCheckedContinuation { old.replayWaiters.append($0) } }
        // The worker owns only operation-scoped handles, all closed before its result.
        old.connection.close()
        removeFiles(profileID)
    }

    private static func removeFiles(_ profileID: UUID) {
        let path = ProfileManager.dbURL(for: profileID, in: directory).path
        for file in [path, path + "-wal", path + "-shm"] {
            // SQLite may unlink its journals as another owned handle closes. One atomic
            // unlink tolerates that race without FileManager's metadata/remove sequence.
            let failure: Int32? = file.withCString { unlink($0) == 0 ? nil : errno }
            if let failure, failure != ENOENT {
                NSLog("Vane could not remove browsing database file %@: %@", file, String(cString: strerror(failure)))
            }
        }
    }

    /// The data dir a second instance was pointed at, if any. A debug build running beside
    /// the real app gets its own everything: files here and preferences in `UserDefaults.vane`.
    nonisolated package static var overrideDirectory: String? {
        // getenv, not ProcessInfo.environment: that copies the whole environment per call.
        getenv("VANE_DATA_DIR").map { String(cString: $0) }
    }

    /// nonisolated: a path and a mkdir, with nothing of the store in it. The blocker reads
    /// its filter lists off the main actor and needs to know where they are.
    package nonisolated static var directory: URL {
        // VANE_DATA_DIR: a second instance — a debug build running beside the real app —
        // gets its own history, session and spaces instead of racing the other over one
        // set of files (and tripping its crash marker). Unset in normal use.
        ensuring(overrideDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? applicationSupport)
    }

    /// A stat is ~20x cheaper than createDirectory on an existing path; a folder
    /// deleted while running is still recreated by the next caller.
    nonisolated static func ensuring(_ base: URL) -> URL {
        if access(base.path, F_OK) != 0 {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }
    private nonisolated static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vane", isDirectory: true)

    private let profileID: UUID?
    private let connection: StoreConnection
    private let writer: StoreBulkWriter
    private let suggestionReader: LocalSuggestionReader
    private let historyReader: LocalSuggestionReader
    private let bookmarkReader: LocalSuggestionReader?
    private var imports = 0
    private var iCloudApplies = 0
    private var discarding = false
    private nonisolated let lifetime = StoreImportCancellation()
    package nonisolated var isRetired: Bool { lifetime.isCancelled }
    private var activeImports: [UUID: StoreImportCancellation] = [:]
    private var pending: [StorePendingWrite] = []
    private var replaying = false
    private var replayWaiters: [CheckedContinuation<Void, Never>] = []
    private var importWaiters: [CheckedContinuation<Void, Never>] = []
    private var bookmarkOverrides: [Int64: Bookmark] = [:]
    private var committedBookmarkAliases: [Int64: Int64] = [:]
    private var bookmarkProjectionVersions: [Int64: UInt64] = [:]
    private var projectionVersion: UInt64 = 0
    private var projectedURLIDs: [String: Int64] = [:]
    private var deletedBookmarkIDs: Set<Int64> = []
    private var deletedProjectedURLs: Set<String> = []
    private var nextProjectedID: Int64 = -1
    private var projectedFolders: [String: BookmarkFolder] = [:]
    private var deletedFolderIDs: Set<String> = []
    package private(set) var lastHistoryError: String?
    private var navigationSaveNoticeShown = false
    private var historyFeedbackOwner: TabStore? {
        guard NSApp != nil, let profileID, let owner = Windows.current,
              owner.profileID == profileID, !owner.isPrivate else { return nil }
        return owner
    }

    package init(path: String? = nil, profileID: UUID? = nil) {
        self.profileID = profileID
        let retired = profileID.map { Self.retiredProfileIDs.contains($0) } ?? false
        let requested = retired ? ":memory:" : (path ?? Self.directory.appendingPathComponent("vane.db").path)
        // Named shared memory lets the worker own its handle without moving the UI handle.
        let path = requested == ":memory:" ? "file:vane-\(UUID())?mode=memory&cache=shared" : requested
        connection = StoreConnection(path: path)
        writer = StoreBulkWriter(path: path)
        suggestionReader = LocalSuggestionReader(path: path)
        historyReader = LocalSuggestionReader(path: path)
        bookmarkReader = requested == ":memory:" ? nil : LocalSuggestionReader(path: path)
        if retired {
            discarding = true
            lifetime.cancel()
            connection.close()
        }
    }

    private var gated: Bool { Self.admissionPaused || imports > 0 || replaying || !pending.isEmpty }

    private func publish() {
        NotificationCenter.default.post(name: Self.wrote, object: self)
        lastHistoryError = connection.lastHistoryError
        if connection.historyDidChange {
            connection.historyDidChange = false
            NotificationCenter.default.post(name: Self.historyChanged, object: self)
        }
    }

    private func mutate<T>(_ optimistic: T, rejected: T, operation: @escaping @Sendable (StoreConnection) -> Bool,
                           immediate: (StoreConnection) -> T) -> T {
        guard !discarding else {
            lastHistoryError = "This profile has been deleted."
            return rejected
        }
        guard !gated else {
            pending.append(StorePendingWrite(operation: operation))
            return optimistic
        }
        let result = immediate(connection)
        publish()
        return result
    }

    /// All queued writes retain their source order. Failed writes and their suffix remain
    /// available for retry; no navigation is discarded after a rollback or disk-full error.
    @discardableResult package func flushPendingWrites() async -> Bool {
        while replaying { await withCheckedContinuation { replayWaiters.append($0) } }
        let hadSaveState = !pending.isEmpty || lastHistoryError != nil
        replaying = true
        var replayed = false
        var rejected: [String] = []
        defer {
            if replayed, let profileID {
                BookmarkManager.refresh(profileID: profileID)
                rebuild()
            }
            replaying = false
            let waiters = replayWaiters; replayWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            if hadSaveState { NotificationCenter.default.post(name: Self.historySaveStateChanged, object: self) }
            if replayed { NotificationCenter.default.post(name: Self.wrote, object: self) }
        }
        while !pending.isEmpty {
            let writes = pending
            pending.removeAll()
            let result = await writer.replay(writes)
            reconcileBookmarkAliases(result.bookmarkAliases)
            replayed = replayed || result.completed > 0
            rejected += result.rejected
            if result.completed < writes.count {
                pending.insert(contentsOf: writes.dropFirst(result.completed), at: 0)
                lastHistoryError = (result.error ?? "Queued browsing changes could not be saved. Try again.")
                    + (rejected.isEmpty ? "" : " " + rejected.joined(separator: " "))
                NSLog("Vane queued history write failed: %@", lastHistoryError!)
                if let owner = historyFeedbackOwner {
                    Toasts.show("Browsing changes are waiting to be saved", action: ("Retry", { [weak self] in
                        Task { _ = await self?.flushPendingWrites() }
                    }), in: owner)
                }
                if result.changed { NotificationCenter.default.post(name: Self.historyChanged, object: self) }
                return false
            }
            if result.changed { NotificationCenter.default.post(name: Self.historyChanged, object: self) }
        }
        bookmarkOverrides.removeAll(); projectedURLIDs.removeAll(); deletedBookmarkIDs.removeAll()
        deletedProjectedURLs.removeAll()
        bookmarkProjectionVersions.removeAll()
        projectedFolders.removeAll(); deletedFolderIDs.removeAll()
        lastHistoryError = rejected.first
        navigationSaveNoticeShown = false
        if !rejected.isEmpty {
            NotificationCenter.default.post(name: Self.historyChanged, object: self)
            if let owner = historyFeedbackOwner {
                Toasts.show("A bookmark change could not be applied: " + rejected[0], in: owner)
            }
        }
        return true
    }

    package var hasPendingWrites: Bool { imports > 0 || replaying || !pending.isEmpty }

    private func waitForImports() async {
        while imports > 0 { await withCheckedContinuation { importWaiters.append($0) } }
    }

    /// Quit and backup must await the import plus the replay log, then refuse to proceed
    /// when a queued write still cannot be committed. Successful enqueue is not durability.
    package static func flushAllPendingWrites() async throws {
        while true {
            await ImportOperations.drain()
            for retirement in Array(retirements.values) { await retirement.value }
            let stores = Array(cache.values)
            for store in stores {
                await store.waitForImports()
                guard await store.flushPendingWrites() else {
                    throw BrowserImport.Failure(store.lastHistoryError ?? "Browsing changes could not be saved.")
                }
            }
            if !hasUnflushedWrites { return }
        }
    }

    /// This connection belongs to the worker for its entire transaction. MainActor never
    /// waits for its SQLite lock; mutations arriving during the import enter the replay log.
    package func importBrowserDataAsync(visits: [(url: URL, title: String, at: Date)],
                                bookmarks: [BookmarkImportItem],
                                admission: ImportOperations.Admission? = nil) async throws
        -> (history: Int, bookmarks: BookmarkImportResult) {
        try Task.checkCancellation()
        guard !discarding else { throw CancellationError() }
        guard !Self.admissionPaused || ImportOperations.isActive(admission) else {
            throw BrowserImport.Failure("Imports are paused while Vane prepares to quit or restore a backup. Try again when that operation finishes.")
        }
        imports += 1
        let identity = UUID()
        let cancellation = StoreImportCancellation()
        activeImports[identity] = cancellation
        let result = await withTaskCancellationHandler {
            await writer.importData(visits: visits, bookmarks: bookmarks, cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
        // Replay is required on both success and rollback, even if the caller cancelled.
        _ = await flushPendingWrites()
        imports -= 1
        activeImports[identity] = nil
        if imports == 0 {
            let waiters = importWaiters; importWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if let value = result.value {
            if value.bookmarks.imported > 0, let profileID { BookmarkManager.refresh(profileID: profileID) }
            if value.history > 0 { NotificationCenter.default.post(name: Self.historyChanged, object: self) }
            return value
        }
        if cancellation.isCancelled { throw CancellationError() }
        lastHistoryError = result.error
        throw BrowserImport.Failure(result.error ?? "Could not save the imported browsing data.")
    }

    package func importBookmarksAsync(_ items: [BookmarkImportItem], admission: ImportOperations.Admission? = nil) async throws -> BookmarkImportResult {
        try await importBrowserDataAsync(visits: [], bookmarks: items, admission: admission).bookmarks
    }

    @discardableResult package func record(_ url: URL, title: String) -> Bool {
        guard url.scheme == "http" || url.scheme == "https" else { return true }
        // Capture the visit time at navigation, rather than after a long import finishes.
        let at = Date.now
        return mutate(true, rejected: false, operation: { $0.record([(url, title, at)]) != nil },
                      immediate: { $0.record(url, title: title) })
    }
    @discardableResult func recordNavigation(_ url: URL, title: String) -> Bool {
        guard url.scheme == "http" || url.scheme == "https" else { return true }
        let at = Date.now
        return saveNavigation { $0.record([(url, title, at)]) != nil }
    }
    @discardableResult func retitleNavigation(_ url: URL, title: String) -> Bool {
        saveNavigation { $0.retitle(url, title: title) }
    }
    /// Navigation callbacks have no user to repeat a failed command. Retain the
    /// original operation in order; normal history commands still report failure
    /// without implicitly retrying a destructive user action.
    private func saveNavigation(_ operation: @escaping @Sendable (StoreConnection) -> Bool) -> Bool {
        guard !discarding else { return false }
        let accepted = mutate(true, rejected: false, operation: operation, immediate: operation)
        guard !accepted else { return true }
        pending.append(StorePendingWrite(operation: operation))
        NotificationCenter.default.post(name: Self.historySaveStateChanged, object: self)
        if !navigationSaveNoticeShown, let owner = historyFeedbackOwner {
            navigationSaveNoticeShown = true
            Toasts.show("Browsing history is waiting to be saved", action: ("Retry Save", { [weak self] in
                Task { _ = await self?.flushPendingWrites() }
            }), in: owner)
        }
        return false
    }
    @discardableResult package func retitle(_ url: URL, title: String) -> Bool {
        mutate(true, rejected: false, operation: { $0.retitle(url, title: title) }, immediate: { $0.retitle(url, title: title) })
    }
    @discardableResult package func record(_ visits: [(url: URL, title: String, at: Date)]) -> Int? {
        mutate(visits.count, rejected: nil, operation: { $0.record(visits) != nil }, immediate: { $0.record(visits) })
    }
    @discardableResult package func deleteVisit(_ id: Int64) -> Bool {
        removing(connection.urlsLeaving("v.id = ?1", [id]),
                 mutate(true, rejected: false, operation: { $0.deleteVisit(id) }, immediate: { $0.deleteVisit(id) }))
    }
    @discardableResult package func forget(url: String) -> Bool {
        removing([url], mutate(true, rejected: false, operation: { $0.forget(url: url) }, immediate: { $0.forget(url: url) }))
    }
    @discardableResult package func clearHistory(since: Date? = nil) -> Bool {
        let urls = since.map { connection.urlsLeaving("v.at >= ?1", [$0.timeIntervalSince1970]) }
        return removing(urls, mutate(true, rejected: false, operation: { $0.clearHistory(since: since) }, immediate: { $0.clearHistory(since: since) }))
    }
    /// `chrome.history.deleteRange`: visits from `start` up to, not including, `end`.
    @discardableResult package func deleteVisits(from start: Date, to end: Date) -> Bool {
        let (from, to) = (start.timeIntervalSince1970, end.timeIntervalSince1970)
        return removing(connection.urlsLeaving("v.at >= ?1 AND v.at < ?2", [from, to]),
                        mutate(true, rejected: false, operation: { $0.deleteVisits([from, to]) }, immediate: { $0.deleteVisits([from, to]) }))
    }
    /// `urls` nil: everything went.
    private func removing(_ urls: [String]?, _ done: Bool) -> Bool {
        if done, urls?.isEmpty != true {
            NotificationCenter.default.post(name: Self.visitsRemoved, object: self, userInfo: urls.map { ["urls": $0] } ?? ["all": true])
        }
        return done
    }
    private func canonicalBookmarkID(_ id: Int64) -> Int64 { committedBookmarkAliases[id] ?? id }

    /// A replay can commit a prefix and retain a later failed write. Publish committed
    /// aliases before any further UI edit or refresh, preserving the newest projected
    /// intent when an edit arrived while that prefix was running on the worker.
    private func reconcileBookmarkAliases(_ aliases: [Int64: Int64]) {
        guard !aliases.isEmpty else { return }
        committedBookmarkAliases.merge(aliases) { _, committed in committed }
        connection.bookmarkAliases = committedBookmarkAliases
        var overrides: [Int64: Bookmark] = [:], deleted: Set<Int64> = []
        var versions: [Int64: UInt64] = [:]
        for (oldID, version) in bookmarkProjectionVersions {
            let id = canonicalBookmarkID(oldID)
            guard versions[id].map({ $0 < version }) ?? true else { continue }
            versions[id] = version
            if deletedBookmarkIDs.contains(oldID) {
                overrides[id] = nil; deleted.insert(id)
            } else if let mark = bookmarkOverrides[oldID] {
                overrides[id] = Bookmark(id: id, url: mark.url, title: mark.title, at: mark.at, folderID: mark.folderID)
                deleted.remove(id)
            }
        }
        bookmarkOverrides = overrides
        deletedBookmarkIDs = deleted
        bookmarkProjectionVersions = versions
        projectedURLIDs.removeAll()
        for (id, _) in versions.sorted(by: { $0.value < $1.value }) {
            if let mark = overrides[id] { projectedURLIDs[mark.url] = id }
        }
    }

    private func projectedBookmark(id: Int64) -> Bookmark? {
        let id = canonicalBookmarkID(id)
        guard !deletedBookmarkIDs.contains(id) else { return nil }
        return bookmarkOverrides[id] ?? connection.bookmark(id: id)
    }

    private func projectedBookmarkID(url: String) -> Int64? {
        if let id = projectedURLIDs[url] { return deletedBookmarkIDs.contains(id) ? nil : id }
        guard !deletedProjectedURLs.contains(url) else { return nil }
        guard let id = connection.bookmarkID(url: url), !deletedBookmarkIDs.contains(id) else { return nil }
        if let changed = bookmarkOverrides[id], changed.url != url { return nil }
        return id
    }

    private func project(_ source: Bookmark) {
        let id = canonicalBookmarkID(source.id)
        let bookmark = Bookmark(id: id, url: source.url, title: source.title, at: source.at, folderID: source.folderID)
        projectionVersion += 1
        bookmarkProjectionVersions[id] = projectionVersion
        if let previous = bookmarkOverrides[bookmark.id], previous.url != bookmark.url {
            projectedURLIDs[previous.url] = nil
            deletedProjectedURLs.insert(previous.url)
        }
        deletedProjectedURLs.remove(bookmark.url)
        bookmarkOverrides[bookmark.id] = bookmark
        projectedURLIDs[bookmark.url] = bookmark.id
        deletedBookmarkIDs.remove(bookmark.id)
    }

    private func projectDeletion(_ sourceID: Int64) {
        let id = canonicalBookmarkID(sourceID)
        projectionVersion += 1
        bookmarkProjectionVersions[id] = projectionVersion
        if let saved = bookmarkOverrides[id] {
            projectedURLIDs[saved.url] = nil
            deletedProjectedURLs.insert(saved.url)
        }
        bookmarkOverrides[id] = nil
        deletedBookmarkIDs.insert(id)
    }

    private func projectedNewBookmark(_ url: URL, title: String, folderID: String?) -> Bookmark {
        let result = Bookmark(id: nextProjectedID, url: url.absoluteString, title: title, at: .now, folderID: folderID)
        nextProjectedID -= 1
        return result
    }

    @discardableResult package func toggleBookmark(_ url: URL, title: String) -> Bool {
        guard !discarding else { return false }
        guard gated else { let result = connection.toggleBookmark(url, title: title); publish(); return result }
        if let id = projectedBookmarkID(url: url.absoluteString) {
            projectDeletion(id)
            return mutate(false, rejected: false, operation: { $0.deleteBookmarks([id]) }, immediate: { _ in false })
        }
        let added = projectedNewBookmark(url, title: title, folderID: nil)
        project(added)
        return mutate(true, rejected: false, operation: { $0.addProjectedBookmarks([added]) }, immediate: { _ in true })
    }
    package func isBookmarked(_ url: URL) -> Bool { projectedBookmarkID(url: url.absoluteString) != nil }
    @discardableResult package func addBookmarks(_ marks: [(url: URL, title: String)]) -> Int { addBookmarks(marks, to: nil) }
    @discardableResult package func addBookmarks(_ marks: [(url: URL, title: String)], to folderID: String?) -> Int {
        guard !discarding else { return 0 }
        guard gated else { defer { publish() }; return connection.addBookmarks(marks, to: folderID) }
        var additions: [Bookmark] = []
        for mark in marks where mark.url.scheme == "http" || mark.url.scheme == "https" {
            guard projectedBookmarkID(url: mark.url.absoluteString) == nil else { continue }
            let added = projectedNewBookmark(mark.url, title: mark.title, folderID: folderID)
            project(added); additions.append(added)
        }
        let accepted = additions
        return mutate(0, rejected: 0, operation: { $0.addProjectedBookmarks(accepted) }, immediate: { _ in 0 })
    }
    package func importBookmarks(_ source: [BookmarkImportItem]) -> BookmarkImportResult? {
        guard !gated else { lastHistoryError = "An import is already in progress."; return nil }
        let result = connection.importBookmarks(source); publish(); return result
    }
    package func importBrowserData(visits: [(url: URL, title: String, at: Date)], bookmarks: [BookmarkImportItem])
        -> (history: Int, bookmarks: BookmarkImportResult)? {
        guard !gated else { lastHistoryError = "An import is already in progress."; return nil }
        let result = connection.importBrowserData(visits: visits, bookmarks: bookmarks); publish(); return result
    }
    package func bookmarkFolders() -> [BookmarkFolder] {
        let saved = connection.bookmarkFolders()
        guard !projectedFolders.isEmpty || !deletedFolderIDs.isEmpty else { return saved }
        var out = saved.filter { !deletedFolderIDs.contains($0.id) }
            .map { projectedFolders[$0.id] ?? $0 }
        let savedIDs = Set(out.map(\.id))
        out += projectedFolders.values.filter { !savedIDs.contains($0.id) && !deletedFolderIDs.contains($0.id) }
        return out.sorted { $0.position < $1.position }
    }
    @discardableResult package func createBookmarkFolder(named rawName: String) -> BookmarkFolder? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !discarding, !name.isEmpty, !bookmarkFolders().contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        let folder = BookmarkFolder(id: UUID().uuidString, name: name, position: (bookmarkFolders().map(\.position).max() ?? -1) + 1)
        if gated { projectedFolders[folder.id] = folder }
        return mutate(folder, rejected: nil, operation: { $0.ensureBookmarkFolder(named: name, id: folder.id) },
                      immediate: { $0.createBookmarkFolder(named: name, id: folder.id) })
    }
    @discardableResult package func renameBookmarkFolder(_ id: String, to rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let folders = bookmarkFolders()
        guard !discarding, !name.isEmpty, let folder = folders.first(where: { $0.id == id }),
              !folders.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return false }
        if gated { projectedFolders[id] = BookmarkFolder(id: id, name: name, position: folder.position) }
        return mutate(true, rejected: false, operation: { $0.renameBookmarkFolder(id, to: name) }, immediate: { $0.renameBookmarkFolder(id, to: name) })
    }
    @discardableResult package func deleteBookmarkFolder(_ id: String) -> Bool {
        if gated { projectedFolders[id] = nil; deletedFolderIDs.insert(id) }
        return mutate(true, rejected: false, operation: { $0.deleteBookmarkFolder(id) }, immediate: { $0.deleteBookmarkFolder(id) })
    }
    @discardableResult package func updateBookmark(_ sourceID: Int64, url: URL, title: String, folderID: String?) -> Bool {
        let id = canonicalBookmarkID(sourceID)
        guard !discarding, url.scheme == "http" || url.scheme == "https",
              let saved = projectedBookmark(id: id),
              projectedBookmarkID(url: url.absoluteString).map({ $0 == id }) ?? true else { return false }
        if gated, iCloudApplies > 0 {
            let changedURL = url.absoluteString != saved.url
            let changedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines) != saved.title
            let changedFolder = folderID != saved.folderID
            project(Bookmark(id: id, url: url.absoluteString, title: title.trimmingCharacters(in: .whitespacesAndNewlines), at: saved.at, folderID: folderID))
            // During a cloud write, a full editor form represents only the fields
            // the user changed. Replay those fields over the committed remote row.
            return mutate(true, rejected: false, operation: { db in
                // Concurrent deletion wins; a late editor cannot recreate its row.
                guard let current = db.bookmark(id: id) else { return true }
                guard let currentURL = URL(string: current.url) else { return false }
                return db.updateBookmark(id, url: changedURL ? url : currentURL,
                    title: changedTitle ? title : current.title,
                    folderID: changedFolder ? folderID : current.folderID)
            }, immediate: { $0.updateBookmark(id, url: url, title: title, folderID: folderID) })
        }
        if gated { project(Bookmark(id: id, url: url.absoluteString, title: title.trimmingCharacters(in: .whitespacesAndNewlines), at: saved.at, folderID: folderID)) }
        return mutate(true, rejected: false, operation: { $0.updateBookmark(id, url: url, title: title, folderID: folderID) },
                      immediate: { $0.updateBookmark(id, url: url, title: title, folderID: folderID) })
    }
    @discardableResult package func moveBookmarks(_ sourceIDs: Set<Int64>, to folderID: String?) -> Bool {
        let ids = Set(sourceIDs.map(canonicalBookmarkID))
        if gated {
            let untouched = ids.subtracting(Set(bookmarkOverrides.keys)).subtracting(deletedBookmarkIDs)
            let rows = connection.bookmarks(ids: untouched) + ids.compactMap { bookmarkOverrides[$0] }
            for saved in rows {
                project(Bookmark(id: saved.id, url: saved.url, title: saved.title, at: saved.at, folderID: folderID))
            }
        }
        return mutate(true, rejected: false, operation: { $0.moveBookmarks(ids, to: folderID) }, immediate: { $0.moveBookmarks(ids, to: folderID) })
    }
    @discardableResult package func deleteBookmarks(_ sourceIDs: Set<Int64>) -> Bool {
        let ids = Set(sourceIDs.map(canonicalBookmarkID))
        if gated { for id in ids { projectDeletion(id) } }
        return mutate(true, rejected: false, operation: { $0.deleteBookmarks(ids) }, immediate: { $0.deleteBookmarks(ids) })
    }
    package func title(for url: URL) -> String? { connection.title(for: url) }
    func lastVisit(to url: URL) -> Date? { connection.lastVisit(to: url) }
    package func recent(limit: Int = 100) -> [Suggestion] { connection.recent(limit: limit) }
    package func history(matching query: String = "", limit: Int = 500, interval: DateInterval? = nil) -> [Visit] {
        connection.history(matching: query, limit: limit, interval: interval)
    }
    package func historyAsync(matching query: String = "", limit: Int = 500, interval: DateInterval? = nil) async -> [Visit] {
        await historyReader.history(query, limit: limit, interval: interval)
    }
    package func bookmarks(limit: Int = 500) -> [Suggestion] { connection.bookmarks(limit: limit) }
    package func managedBookmarks(matching query: String = "", folderID: String? = nil, unfiledOnly: Bool = false, limit: Int = .max) -> [Bookmark] {
        let extra = bookmarkOverrides.count + deletedBookmarkIDs.count
        let readLimit = limit == .max ? Int.max : limit.addingReportingOverflow(extra).overflow ? Int.max : limit + extra
        var saved = connection.managedBookmarks(matching: query, folderID: folderID, unfiledOnly: unfiledOnly, limit: readLimit)
        if unfiledOnly {
            for deleted in deletedFolderIDs {
                saved += connection.managedBookmarks(matching: query, folderID: deleted, limit: readLimit)
            }
        }
        return projectBookmarks(saved, query: query, folderID: folderID, unfiledOnly: unfiledOnly, limit: limit)
    }
    package func managedBookmarksAsync(matching query: String = "", folderID: String? = nil, unfiledOnly: Bool = false, limit: Int = .max) async -> [Bookmark] {
        guard let bookmarkReader else { return managedBookmarks(matching: query, folderID: folderID, unfiledOnly: unfiledOnly, limit: limit) }
        let saved = await bookmarkReader.bookmarks(query, folderID: folderID, unfiledOnly: unfiledOnly, limit: limit)
        return projectBookmarks(saved, query: query, folderID: folderID, unfiledOnly: unfiledOnly, limit: limit)
    }
    private func projectBookmarks(_ saved: [Bookmark], query: String, folderID: String?, unfiledOnly: Bool, limit: Int) -> [Bookmark] {
        guard !bookmarkOverrides.isEmpty || !deletedBookmarkIDs.isEmpty || !deletedProjectedURLs.isEmpty || !deletedFolderIDs.isEmpty else { return saved }
        var rows = saved.filter {
            bookmarkOverrides[$0.id] == nil && !deletedBookmarkIDs.contains($0.id)
                && !deletedProjectedURLs.contains($0.url) && projectedURLIDs[$0.url] == nil
        }
        rows += bookmarkOverrides.values
        let askedQuery: String = SearchMatch.fold(query.trimmingCharacters(in: .whitespaces))
        var matching: [Bookmark] = []
        matching.reserveCapacity(rows.count)
        for original in rows {
            let row: Bookmark
            if deletedFolderIDs.contains(original.folderID ?? "") {
                row = Bookmark(id: original.id, url: original.url, title: original.title,
                               at: original.at, folderID: nil)
            } else {
                row = original
            }
            let matchesFolder: Bool = folderID == nil || row.folderID == folderID
            guard matchesFolder else { continue }
            let matchesUnfiled: Bool = !unfiledOnly || row.folderID == nil
            guard matchesUnfiled else { continue }
            if !askedQuery.isEmpty {
                let matchesURL: Bool = SearchMatch.fold(row.url).contains(askedQuery)
                let matchesQuery: Bool = matchesURL || SearchMatch.fold(row.title).contains(askedQuery)
                guard matchesQuery else { continue }
            }
            matching.append(row)
        }
        let ordered: [Bookmark] = matching.sorted { (left: Bookmark, right: Bookmark) -> Bool in
            left.at > right.at
        }
        let maximum: Int = max(0, limit)
        return Array(ordered.prefix(maximum))
    }
    package func suggest(_ query: String, limit: Int = 8) -> [Suggestion] { connection.suggest(query, limit: limit) }
    // `chrome.history` and `chrome.topSites`; see ExtensionHistory.swift.
    package func historyPages(_ words: [String], from start: Date, to end: Date, limit: Int) -> [HistoryPage] {
        connection.historyPages(words, from: start, to: end, limit: limit)
    }
    package func historyPage(_ url: String) -> HistoryPage? { connection.historyPage(url) }
    package func visits(to url: String) -> [Visit] { connection.visits("url = ?1 ORDER BY at, id", [url]) }
    package func visits(after id: Int64) -> [Visit] { connection.visits("id > ?1 ORDER BY id LIMIT 500", [id]) }
    package func mostVisited(limit: Int) -> [Suggestion] { connection.mostVisited(limit: limit) }
    package func lastVisitID() -> Int64 { connection.visits("1 ORDER BY id DESC LIMIT 1", []).first?.id ?? 0 }
    func suggestAsync(_ query: String, limit: Int = 8, scopedTo engine: SearchEngine? = nil) async -> [Suggestion] {
        await suggestionReader.suggest(query, limit: limit, scopedTo: engine)
    }
}

/// A synchronous connection confined to its owner: Store on MainActor, or StoreBulkWriter
/// on its serial executor. No pointer is passed between those owners.
private final class StoreConnection {
    private var db: OpaquePointer?
    var historyDidChange = false
    var folderAliases: [String: String] = [:]
    var bookmarkAliases: [Int64: Int64] = [:]
    var semanticRejection: String?

    package init(path: String, initialize: Bool = true) {
        sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI, nil)
        exec("PRAGMA secure_delete=ON")
        // Per connection. Under WAL, NORMAL skips an fsync per commit and stays consistent;
        // the store's own connection set WAL, which persists in the file, before any other opens.
        if !initialize { exec("PRAGMA synchronous=NORMAL"); sqlite3_busy_timeout(db, 1_000); return }
        exec("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS visits (
            id INTEGER PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', at REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS visits_at ON visits(at DESC);
        CREATE INDEX IF NOT EXISTS visits_url ON visits(url);
        CREATE INDEX IF NOT EXISTS visits_url_at ON visits(url, at);
        CREATE TABLE IF NOT EXISTS bookmarks (
            id INTEGER PRIMARY KEY, url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT '', at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS bookmark_folders (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL, created_at REAL NOT NULL);
        CREATE UNIQUE INDEX IF NOT EXISTS bookmark_folders_name
            ON bookmark_folders(name COLLATE NOCASE);
        """)
        var hasFolder = false
        run("PRAGMA table_info(bookmarks)", [], {
            if self.text($0, 1) == "folder_id" { hasFolder = true }
        })
        if !hasFolder { exec("ALTER TABLE bookmarks ADD COLUMN folder_id TEXT") }
    }

    deinit { sqlite3_close(db) }

    func close() { sqlite3_close_v2(db); db = nil }

    @discardableResult private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    @discardableResult
    private func run(_ sql: String, _ binds: [Any], _ row: ((OpaquePointer) -> Void)? = nil) -> Bool {
        var st: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &st, nil)
        guard prepared == SQLITE_OK, let st else { return false }
        defer { sqlite3_finalize(st) }
        guard bind(binds, to: st) else { return false }
        var code = sqlite3_step(st)
        while code == SQLITE_ROW {
            row?(st)
            code = sqlite3_step(st)
        }
        return code == SQLITE_DONE
    }

    private func bind(_ values: [Any], to statement: OpaquePointer) -> Bool {
        for (i, value) in values.enumerated() {
            let n = Int32(i + 1)
            let code: Int32
            switch value {
            case let value as String: code = sqlite3_bind_text(statement, n, value, -1, TRANSIENT)
            case let value as Double: code = sqlite3_bind_double(statement, n, value)
            case let value as Int: code = sqlite3_bind_int64(statement, n, Int64(value))
            case let value as Int64: code = sqlite3_bind_int64(statement, n, value)
            default: code = sqlite3_bind_null(statement, n)
            }
            guard code == SQLITE_OK else { return false }
        }
        return true
    }

    /// A failed row or commit rolls the entire import back. Counts describe committed rows.
    private func batch(_ sql: String, rows: [[Any]]) -> Int {
        guard !rows.isEmpty, exec("BEGIN IMMEDIATE") else { return 0 }
        var committed = false
        // SQLITE_FULL can roll back the transaction itself. A redundant ROLLBACK would
        // replace the useful disk-full error with "no transaction is active".
        defer { if !committed && sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK") } }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { return 0 }
        defer { sqlite3_finalize(statement) }
        var count = 0
        for row in rows {
            guard bind(row, to: statement) else { return 0 }
            let code = sqlite3_step(statement)
            guard code == SQLITE_DONE else { return 0 }
            count += Int(sqlite3_changes(db))
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        guard exec("COMMIT") else { return 0 }
        committed = true
        return count
    }

    private func transaction(_ body: () -> Bool) -> Bool {
        guard exec("BEGIN IMMEDIATE") else { return false }
        var committed = false
        defer { if !committed && sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK") } }
        guard body(), exec("COMMIT") else { return false }
        committed = true
        return true
    }

    private func variableChunkSize(reserving reserved: Int = 0) -> Int {
        max(1, min(900, Int(sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, -1)) - reserved))
    }

    private func text(_ st: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
    }

    // MARK: History

    var lastHistoryError: String?

    /// Capture the original error before rollback can replace SQLite's diagnostic.
    @discardableResult private func historyFailure(rollingBack: Bool = false) -> Bool {
        var details = db.map { String(cString: sqlite3_errmsg($0)) }
            ?? lastHistoryError ?? "The history database is unavailable. Restart Vane before trying again."
        if rollingBack, let db, sqlite3_get_autocommit(db) == 0, !exec("ROLLBACK") {
            details += ". Rollback failed: " + String(cString: sqlite3_errmsg(db))
            // An unresolved transaction must never be committed by a later operation.
            sqlite3_close_v2(db)
            self.db = nil
            details += ". Restart Vane before trying again."
        }
        lastHistoryError = details
        NSLog("Vane history write failed: %@", details)
        return false
    }

    private func historyWritten(_ write: () -> Bool) -> Bool {
        guard exec("BEGIN IMMEDIATE") else { return historyFailure() }
        guard write() else { return historyFailure(rollingBack: true) }
        let changed = sqlite3_changes(db) > 0
        guard exec("COMMIT") else { return historyFailure(rollingBack: true) }
        lastHistoryError = nil
        if changed {
            historyDidChange = true
        }
        return true
    }

    @discardableResult func record(_ url: URL, title: String) -> Bool {
        // about:blank, the new-tab page and non-web schemes are not history.
        guard url.scheme == "http" || url.scheme == "https" else { return true }
        return historyWritten { run("INSERT INTO visits (url, title, at) VALUES (?, ?, ?)",
            [url.absoluteString, title, Date.now.timeIntervalSince1970]) }
    }

    /// Titles arrive after the visit row is written, so backfill the newest row for that url.
    @discardableResult func retitle(_ url: URL, title: String) -> Bool {
        guard !title.isEmpty else { return true }
        return historyWritten { run("UPDATE visits SET title = ? WHERE id = (SELECT id FROM visits WHERE url = ? ORDER BY at DESC LIMIT 1) AND title <> ?",
            [title, url.absoluteString, title]) }
    }

    /// The last title this profile saw for a page. For a row that has to be redrawn as a
    /// page it is no longer on — a pinned tab sent back to the url it was pinned at, see
    /// `TabStore.close` — where leaving the wandered page's name on the row would be a lie.
    /// nil for a page never visited, and for one whose title never arrived.
    func title(for url: URL) -> String? {
        var out: String?
        run("SELECT title FROM visits WHERE url = ? AND title <> '' ORDER BY at DESC LIMIT 1",
            [url.absoluteString]) { out = self.text($0, 0) }
        return out
    }

    /// When this profile last visited a page — the folder hover's "1 year ago". nil if never.
    func lastVisit(to url: URL) -> Date? {
        var out: Date?
        run("SELECT MAX(at) FROM visits WHERE url = ?", [url.absoluteString]) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { out = Date(timeIntervalSince1970: sqlite3_column_double($0, 0)) }
        }
        return out
    }

    /// Bulk insert in one checked transaction, keeping each visit's real timestamp.
    /// Returns the committed count, or nil if the entire import failed.
    /// ponytail: the single-row `record` above is one transaction — and one fsync
    /// — per row. That is why importing used to cap at 5000 pages and throw the real dates
    /// away. One BEGIN and one reused statement makes both limits unnecessary.
    @discardableResult func record(_ visits: [(url: URL, title: String, at: Date)]) -> Int? {
        let rows = visits.filter { $0.url.scheme == "http" || $0.url.scheme == "https" }
        guard !rows.isEmpty else { return 0 }
        guard exec("BEGIN IMMEDIATE") else { historyFailure(); return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO visits (url, title, at) VALUES (?, ?, ?)",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            historyFailure(rollingBack: true); return nil
        }
        defer { sqlite3_finalize(statement) }
        var count = 0
        for visit in rows {
            guard bind([visit.url.absoluteString, visit.title, visit.at.timeIntervalSince1970], to: statement),
                  sqlite3_step(statement) == SQLITE_DONE else {
                historyFailure(rollingBack: true); return nil
            }
            count += Int(sqlite3_changes(db))
            guard sqlite3_reset(statement) == SQLITE_OK,
                  sqlite3_clear_bindings(statement) == SQLITE_OK else {
                historyFailure(rollingBack: true); return nil
            }
        }
        guard exec("COMMIT") else { historyFailure(rollingBack: true); return nil }
        lastHistoryError = nil
        if count > 0 { historyDidChange = true }
        return count
    }

    func recent(limit: Int = 100) -> [Suggestion] {
        var out: [Suggestion] = []
        run("SELECT url, title, MAX(at) FROM visits GROUP BY url ORDER BY MAX(at) DESC LIMIT ?", [limit]) {
            out.append(Suggestion(url: self.text($0, 0), title: self.text($0, 1), bookmarked: false))
        }
        return out
    }

    /// Relevance first while searching; chronological when the query is empty.
    func history(matching query: String = "", limit: Int = 500,
                 interval: DateInterval? = nil) -> [Visit] {
        LocalSuggestionReader.readHistory(db, query: query, limit: limit, interval: interval)
    }



    /// ⌫ in the History window: one line, not every visit to that page.
    @discardableResult func deleteVisit(_ id: Int64) -> Bool {
        historyWritten { run("DELETE FROM visits WHERE id = ?", [id]) }
    }

    /// ⌥⌘⌫ on a suggestion in the command bar, which is the opposite gesture: the bar rolls
    /// every visit to a page up into one row, so forgetting that row has to forget them all
    /// or the suggestion comes straight back. Bookmarks are untouched — deleting a
    /// suggestion is not the same as unbookmarking, and the bar does not offer it on one.
    @discardableResult func forget(url: String) -> Bool {
        historyWritten { run("DELETE FROM visits WHERE url = ?", [url]) }
    }

    /// `since: nil` is "all time", which is a DELETE with no WHERE rather than a very old
    /// date — a stored visit with a broken timestamp must not survive "clear everything".
    @discardableResult func clearHistory(since: Date? = nil) -> Bool {
        guard let since else {
            guard historyWritten({ exec("DELETE FROM visits") }) else { return false }
            // DELETE scrubs current pages; old WAL frames still hold earlier copies.
            // The C API reports SQLITE_BUSY when a reader prevents truncation, unlike
            // sqlite3_exec on the checkpoint PRAGMA, which can succeed with a busy row.
            // A brief reader (autocomplete) must not turn a committed clear into a failure.
            sqlite3_busy_timeout(db, 500)
            defer { sqlite3_busy_timeout(db, 0) }
            guard sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else {
                return historyFailure()
            }
            return true
        }
        return historyWritten { run("DELETE FROM visits WHERE at >= ?", [since.timeIntervalSince1970]) }
    }

    @discardableResult func deleteVisits(_ range: [Any]) -> Bool {
        historyWritten { run("DELETE FROM visits WHERE at >= ? AND at < ?", range) }
    }

    /// The pages a delete matching `condition` (over `visits v`) leaves with no visit at all.
    func urlsLeaving(_ condition: String, _ binds: [Any]) -> [String] {
        var out: [String] = []
        run("""
            SELECT DISTINCT v.url FROM visits v WHERE \(condition)
            AND NOT EXISTS (SELECT 1 FROM visits o WHERE o.url = v.url AND o.id NOT IN (SELECT v.id FROM visits v WHERE \(condition)))
            """, binds) { out.append(self.text($0, 0)) }
        return out
    }

    /// One row per page, last visited first; every word in its address or title.
    func historyPages(_ words: [String], from start: Date, to end: Date, limit: Int) -> [HistoryPage] {
        let escaped = words.map { "%" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%" }
        let match = escaped.map { _ in " AND (url LIKE ? ESCAPE '\\' OR title LIKE ? ESCAPE '\\')" }.joined()
        var out: [HistoryPage] = []
        // One statement, each page's whole-history fields (as `historyPage`) by the url index.
        // ponytail: on the calling thread; `maxResults: 0` over a huge history is one long query.
        run("""
            SELECT url, MAX(at) AS m,
              (SELECT title FROM visits o WHERE o.url = v.url ORDER BY o.at DESC LIMIT 1),
              (SELECT MAX(at) FROM visits o WHERE o.url = v.url),
              (SELECT MIN(id) FROM visits o WHERE o.url = v.url),
              (SELECT COUNT(*) FROM visits o WHERE o.url = v.url)
            FROM visits v WHERE at >= ? AND at < ?\(match)
            GROUP BY url ORDER BY m DESC LIMIT ?
            """, [start.timeIntervalSince1970, end.timeIntervalSince1970] + escaped.flatMap { [$0, $0] } + [limit]) {
            out.append(HistoryPage(id: sqlite3_column_int64($0, 4), url: self.text($0, 0), title: self.text($0, 2),
                                   last: Date(timeIntervalSince1970: sqlite3_column_double($0, 3)),
                                   count: Int(sqlite3_column_int64($0, 5))))
        }
        return out
    }

    /// Chrome's URL row: its id is the page's first surviving visit.
    func historyPage(_ url: String) -> HistoryPage? {
        var page: HistoryPage?
        run("SELECT title, MAX(at), (SELECT MIN(id) FROM visits WHERE url = ?1), COUNT(*) FROM visits WHERE url = ?1", [url]) {
            guard sqlite3_column_type($0, 1) != SQLITE_NULL else { return }
            page = HistoryPage(id: sqlite3_column_int64($0, 2), url: url, title: self.text($0, 0),
                               last: Date(timeIntervalSince1970: sqlite3_column_double($0, 1)), count: Int(sqlite3_column_int64($0, 3)))
        }
        return page
    }

    func visits(_ condition: String, _ binds: [Any]) -> [Visit] {
        var out: [Visit] = []
        run("SELECT id, url, title, at FROM visits WHERE \(condition)", binds) {
            out.append(Visit(id: sqlite3_column_int64($0, 0), url: self.text($0, 1), title: self.text($0, 2),
                             at: Date(timeIntervalSince1970: sqlite3_column_double($0, 3))))
        }
        return out
    }

    func mostVisited(limit: Int) -> [Suggestion] {
        var out: [Suggestion] = []
        run("SELECT url, title, MAX(at) FROM visits GROUP BY url ORDER BY COUNT(*) DESC, MAX(at) DESC LIMIT ?", [limit]) {
            out.append(Suggestion(url: self.text($0, 0), title: self.text($0, 1), bookmarked: false))
        }
        return out
    }

    // MARK: Bookmarks

    @discardableResult
    func toggleBookmark(_ url: URL, title: String) -> Bool {
        if isBookmarked(url) {
            run("DELETE FROM bookmarks WHERE url = ?", [url.absoluteString])
            return false
        }
        return run("INSERT OR REPLACE INTO bookmarks (url, title, at) VALUES (?, ?, ?)",
            [url.absoluteString, title, Date.now.timeIntervalSince1970])
    }

    func isBookmarked(_ url: URL) -> Bool {
        var found = false
        run("SELECT 1 FROM bookmarks WHERE url = ? LIMIT 1", [url.absoluteString]) { _ in found = true }
        return found
    }

    @discardableResult
    func addBookmarks(_ marks: [(url: URL, title: String)], to folderID: String?) -> Int {
        let now = Date.now.timeIntervalSince1970
        let folder: Any = folderID.map { (folderAliases[$0] ?? $0) as Any } ?? NSNull()
        return batch("INSERT OR IGNORE INTO bookmarks (url, title, at, folder_id) VALUES (?, ?, ?, ?)",
                     rows: marks.filter { $0.url.scheme == "http" || $0.url.scheme == "https" }
                        .map { [$0.url.absoluteString, $0.title, now, folder] })
    }

    /// One all-or-nothing folder-aware import. The first occurrence of a URL in source
    /// order wins; bookmarks already in this profile are left exactly where they are.
    func importBookmarks(_ source: [BookmarkImportItem]) -> BookmarkImportResult? {
        importBrowserData(visits: [], bookmarks: source)?.bookmarks
    }

    /// A browser profile import has one destination transaction across both categories.
    /// Only imported history is deduplicated: URL + exact timestamp identifies a visit;
    /// ordinary browsing still records every navigation via record().
    func importBrowserData(visits: [(url: URL, title: String, at: Date)],
                           bookmarks: [BookmarkImportItem], cancelled: () -> Bool = { false })
        -> (history: Int, bookmarks: BookmarkImportResult)? {
        guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
        guard exec("BEGIN IMMEDIATE") else { historyFailure(); return nil }
        var committed = false
        defer {
            if !committed {
                if cancelled() {
                    lastHistoryError = "Import cancelled."
                    if sqlite3_get_autocommit(db) == 0, !exec("ROLLBACK") { historyFailure(rollingBack: true) }
                } else { historyFailure(rollingBack: true) }
            }
        }
        // Imports deduplicate exact visits. Normal initialization supplies this index;
        // keep the worker fallback for connections opened without schema initialization.
        if !visits.isEmpty, !exec("CREATE INDEX IF NOT EXISTS visits_url_at ON visits(url, at)") { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            INSERT INTO visits (url, title, at) SELECT ?, ?, ?
            WHERE NOT EXISTS (SELECT 1 FROM visits WHERE url = ? AND at = ?)
            """, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var count = 0
        for visit in visits {
            guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
            let at = visit.at.timeIntervalSince1970
            guard at.isFinite,
                  bind([visit.url.absoluteString, visit.title, at, visit.url.absoluteString, at], to: statement),
                  sqlite3_step(statement) == SQLITE_DONE else { return nil }
            count += Int(sqlite3_changes(db))
            guard sqlite3_reset(statement) == SQLITE_OK, sqlite3_clear_bindings(statement) == SQLITE_OK else { return nil }
        }
        guard let marks = insertBookmarks(bookmarks, cancelled: cancelled), !cancelled(), exec("COMMIT") else { return nil }
        committed = true
        lastHistoryError = nil
        if count > 0 { historyDidChange = true }
        return (count, marks)
    }

    private func insertBookmarks(_ source: [BookmarkImportItem], cancelled: () -> Bool = { false }) -> BookmarkImportResult? {
        var seen = Set<String>()
        let rows = source.filter {
            ["http", "https"].contains($0.url.scheme?.lowercased() ?? "")
                && $0.url.host?.isEmpty == false
                && seen.insert($0.url.absoluteString).inserted
        }
        var existing = Set<String>()
        let urls = rows.map { $0.url.absoluteString }
        for chunk in urls.chunked(max: variableChunkSize()) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard run("SELECT url FROM bookmarks WHERE url IN (\(placeholders))", chunk, {
                existing.insert(self.text($0, 0))
            }) else { return nil }
        }
        let fresh = rows.filter { !existing.contains($0.url.absoluteString) }
        let fallbackDate = Date.now
        var folders: [String: BookmarkFolder] = [:]
        guard run("SELECT id, name, position FROM bookmark_folders ORDER BY position", [], { st in
            let folder = BookmarkFolder(id: self.text(st, 0), name: self.text(st, 1),
                                        position: Int(sqlite3_column_int64(st, 2)))
            folders[folder.name.lowercased()] = folder
        }) else { return nil }
        var imported = 0, made = 0
        var nextPosition = (folders.values.map(\.position).max() ?? -1) + 1
        for (index, item) in fresh.enumerated() {
            guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
            let name = item.folder?.trimmingCharacters(in: .whitespacesAndNewlines)
            var folderID: String?
            if let name, !name.isEmpty {
                let key = name.lowercased()
                if let folder = folders[key] { folderID = folder.id }
                else {
                    let folder = BookmarkFolder(id: UUID().uuidString, name: name, position: nextPosition)
                    guard run("INSERT INTO bookmark_folders (id, name, position, created_at) VALUES (?, ?, ?, ?)",
                              [folder.id, folder.name, folder.position, Date.now.timeIntervalSince1970]) else { return nil }
                    nextPosition += 1
                    folders[key] = folder; folderID = folder.id; made += 1
                }
            }
            let folder: Any = folderID.map { (folderAliases[$0] ?? $0) as Any } ?? NSNull()
            let date = item.at ?? fallbackDate.addingTimeInterval(-Double(index))
            guard run("INSERT INTO bookmarks (url, title, at, folder_id) VALUES (?, ?, ?, ?)",
                      [item.url.absoluteString, item.title, date.timeIntervalSince1970, folder]),
                  sqlite3_changes(db) == 1 else { return nil }
            imported += 1
        }
        return BookmarkImportResult(imported: imported, folders: made)
    }

    func bookmarks(limit: Int = 500) -> [Suggestion] {
        var out: [Suggestion] = []
        run("SELECT url, title FROM bookmarks ORDER BY at DESC LIMIT ?", [limit]) {
            out.append(Suggestion(url: self.text($0, 0), title: self.text($0, 1), bookmarked: true))
        }
        return out
    }

    /// The manager's full-fidelity bookmark read. Search is done in SQLite so imported
    /// libraries do not have to be loaded before they can be narrowed.
    func managedBookmarks(matching query: String = "", folderID: String? = nil,
                          unfiledOnly: Bool = false, limit: Int = .max) -> [Bookmark] {
        LocalSuggestionReader.readBookmarks(db, query: query, folderID: folderID,
                                           unfiledOnly: unfiledOnly, limit: limit)
    }

    func bookmarkFolders() -> [BookmarkFolder] {
        var out: [BookmarkFolder] = []
        run("SELECT id, name, position FROM bookmark_folders ORDER BY position, name COLLATE NOCASE", []) {
            out.append(BookmarkFolder(id: self.text($0, 0), name: self.text($0, 1),
                                      position: Int(sqlite3_column_int64($0, 2))))
        }
        return out
    }

    @discardableResult func createBookmarkFolder(named rawName: String, id: String = UUID().uuidString) -> BookmarkFolder? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var collision = false
        guard run("SELECT 1 FROM bookmark_folders WHERE name = ? COLLATE NOCASE LIMIT 1",
                  [name], { _ in collision = true }), !collision else { return nil }
        let position = (bookmarkFolders().map(\.position).max() ?? -1) + 1
        guard run("INSERT INTO bookmark_folders (id, name, position, created_at) VALUES (?, ?, ?, ?)",
                  [id, name, position, Date.now.timeIntervalSince1970]) else { return nil }
        return BookmarkFolder(id: id, name: name, position: position)
    }

    func ensureBookmarkFolder(named name: String, id: String) -> Bool {
        if let existing = bookmarkFolders().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            folderAliases[id] = existing.id
            return true
        }
        return createBookmarkFolder(named: name, id: id) != nil
    }

    /// Folder names are unique, so another Mac's folder can arrive under a name a local
    /// folder already has. Both Macs keep the smaller identity, so the two records settle
    /// on one folder instead of each Mac filing the other's bookmarks back under its own.
    /// Runs inside the caller's transaction.
    func mergeICloudBookmarkFolder(named name: String, id: String) -> Bool {
        guard let existing = bookmarkFolders().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return createBookmarkFolder(named: name, id: id) != nil
        }
        var taken = false
        guard run("SELECT 1 FROM bookmark_folders WHERE id = ?", [id], { _ in taken = true }) else { return false }
        if taken || existing.id <= id { return ensureBookmarkFolder(named: name, id: id) }
        guard run("UPDATE bookmark_folders SET id = ? WHERE id = ?", [id, existing.id]),
              run("UPDATE bookmarks SET folder_id = ? WHERE folder_id = ?", [id, existing.id]) else { return false }
        for (alias, owner) in folderAliases where owner == existing.id { folderAliases[alias] = id }
        folderAliases[existing.id] = id
        folderAliases[id] = nil
        return true
    }

    @discardableResult func renameBookmarkFolder(_ id: String, to rawName: String) -> Bool {
        let id = folderAliases[id] ?? id
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return rejectSemantic("A bookmark folder needs a name.") }
        var collision = false
        guard run("SELECT 1 FROM bookmark_folders WHERE name = ? COLLATE NOCASE AND id <> ? LIMIT 1",
                  [name, id], { _ in collision = true }) else { return false }
        guard !collision else { return rejectSemantic("A bookmark folder already has that name.") }
        return run("UPDATE bookmark_folders SET name = ? WHERE id = ?", [name, id])
    }

    /// Removing a folder keeps its pages and returns them to Unfiled.
    @discardableResult func deleteBookmarkFolder(_ id: String) -> Bool {
        let id = folderAliases[id] ?? id
        guard exec("BEGIN IMMEDIATE") else { return false }
        var committed = false
        defer { if !committed && sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK") } }
        guard run("UPDATE bookmarks SET folder_id = NULL WHERE folder_id = ?", [id]),
              run("DELETE FROM bookmark_folders WHERE id = ?", [id]), exec("COMMIT") else { return false }
        committed = true
        return true
    }

    @discardableResult func updateBookmark(_ id: Int64, url: URL, title: String,
                                           folderID: String?) -> Bool {
        let id = bookmarkAliases[id] ?? id
        guard url.scheme == "http" || url.scheme == "https" else { return rejectSemantic("The bookmark URL is not a web address.") }
        var collision = false
        guard run("SELECT 1 FROM bookmarks WHERE url = ? AND id <> ? LIMIT 1",
                  [url.absoluteString, id], { _ in collision = true }) else { return false }
        guard !collision else { return rejectSemantic("That URL is already bookmarked.") }
        let folder: Any = folderID.map { (folderAliases[$0] ?? $0) as Any } ?? NSNull()
        return run("UPDATE bookmarks SET url = ?, title = ?, folder_id = ? WHERE id = ?",
                   [url.absoluteString, title.trimmingCharacters(in: .whitespacesAndNewlines),
                    folder, id])
    }

    @discardableResult func moveBookmarks(_ ids: Set<Int64>, to folderID: String?) -> Bool {
        guard !ids.isEmpty else { return true }
        let marks = ids.map { bookmarkAliases[$0] ?? $0 }.sorted()
        let folder: Any = folderID.map { (folderAliases[$0] ?? $0) as Any } ?? NSNull()
        return transaction {
            for chunk in marks.chunked(max: self.variableChunkSize(reserving: 1)) {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                guard self.run("UPDATE bookmarks SET folder_id = ? WHERE id IN (\(placeholders))",
                               [folder] + chunk.map { $0 as Any }) else { return false }
            }
            return true
        }
    }

    @discardableResult func deleteBookmarks(_ ids: Set<Int64>) -> Bool {
        guard !ids.isEmpty else { return true }
        let marks = ids.map { bookmarkAliases[$0] ?? $0 }.sorted()
        return transaction {
            for chunk in marks.chunked(max: self.variableChunkSize()) {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                guard self.run("DELETE FROM bookmarks WHERE id IN (\(placeholders))",
                               chunk.map { $0 as Any }) else { return false }
            }
            return true
        }
    }

    func bookmarkID(url: String) -> Int64? {
        var result: Int64?
        run("SELECT id FROM bookmarks WHERE url = ? LIMIT 1", [url]) { result = sqlite3_column_int64($0, 0) }
        return result
    }

    func bookmark(id: Int64) -> Bookmark? { bookmark(whereSQL: "id = ?", binds: [bookmarkAliases[id] ?? id]) }
    func bookmark(url: String) -> Bookmark? { bookmark(whereSQL: "url = ?", binds: [url]) }
    private func bookmark(whereSQL: String, binds: [Any]) -> Bookmark? {
        var result: Bookmark?
        run("SELECT id, url, title, at, folder_id FROM bookmarks WHERE \(whereSQL) LIMIT 1", binds) { st in
            result = Bookmark(id: sqlite3_column_int64(st, 0), url: self.text(st, 1), title: self.text(st, 2),
                              at: Date(timeIntervalSince1970: sqlite3_column_double(st, 3)),
                              folderID: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : self.text(st, 4))
        }
        return result
    }

    func bookmarks(ids: Set<Int64>) -> [Bookmark] {
        var result: [Bookmark] = []
        for chunk in ids.sorted().chunked(max: variableChunkSize()) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            run("SELECT id, url, title, at, folder_id FROM bookmarks WHERE id IN (\(placeholders))", chunk.map { $0 as Any }) { st in
                result.append(Bookmark(id: sqlite3_column_int64(st, 0), url: self.text(st, 1), title: self.text(st, 2),
                                       at: Date(timeIntervalSince1970: sqlite3_column_double(st, 3)),
                                       folderID: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : self.text(st, 4)))
            }
        }
        return result
    }

    private func rejectSemantic(_ message: String) -> Bool { semanticRejection = message; return false }

    func addProjectedBookmarks(_ bookmarks: [Bookmark]) -> Bool {
        transaction {
            for mark in bookmarks {
                let folder: Any = mark.folderID.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull()
                guard self.run("INSERT OR IGNORE INTO bookmarks (url, title, at, folder_id) VALUES (?, ?, ?, ?)",
                               [mark.url, mark.title, mark.at.timeIntervalSince1970, folder]),
                      let saved = self.bookmark(url: mark.url) else { return false }
                self.bookmarkAliases[mark.id] = saved.id
            }
            return true
        }
    }

    // MARK: Address bar

    /// Relevance first; bookmarks, visit count, and recency break ties. URLs are unique.
    func suggest(_ query: String, limit: Int = 8) -> [Suggestion] {
        LocalSuggestionReader.read(db, query: query, limit: limit)
    }

    /// The address bar uses its own read-only connection, away from the input thread.

}

private struct StorePendingWrite: Sendable {
    let operation: @Sendable (StoreConnection) -> Bool
}

package final class StoreImportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    package init() {}
    package func cancel() { lock.withLock { cancelled = true } }
    package var isCancelled: Bool { lock.withLock { cancelled } }
}

private actor StoreBulkWriter {
    private let path: String
    private var folderAliases: [String: String] = [:]
    private var bookmarkAliases: [Int64: Int64] = [:]
    package init(path: String) { self.path = path }

    struct ImportResult: Sendable {
        let value: (history: Int, bookmarks: BookmarkImportResult)?
        let error: String?
    }

    func importData(visits: [(url: URL, title: String, at: Date)], bookmarks: [BookmarkImportItem],
                    cancellation: StoreImportCancellation) -> ImportResult {
        guard !cancellation.isCancelled else { return ImportResult(value: nil, error: "Import cancelled.") }
        let db = StoreConnection(path: path, initialize: false)
        db.folderAliases = folderAliases
        db.bookmarkAliases = bookmarkAliases
        defer { folderAliases = db.folderAliases; bookmarkAliases = db.bookmarkAliases }
        db.historyDidChange = false
        let result = db.importBrowserData(visits: visits, bookmarks: bookmarks, cancelled: { cancellation.isCancelled })
        return ImportResult(value: result, error: db.lastHistoryError)
    }

    struct ReplayResult: Sendable {
        let completed: Int
        let changed: Bool
        let error: String?
        let rejected: [String]
        let bookmarkAliases: [Int64: Int64]
    }
    func replay(_ writes: [StorePendingWrite]) -> ReplayResult {
        let db = StoreConnection(path: path, initialize: false)
        db.folderAliases = folderAliases
        db.bookmarkAliases = bookmarkAliases
        defer { folderAliases = db.folderAliases; bookmarkAliases = db.bookmarkAliases }
        db.historyDidChange = false
        var rejected: [String] = []
        for (index, write) in writes.enumerated() {
            db.semanticRejection = nil
            let committedAliases = db.bookmarkAliases
            let committedFolderAliases = db.folderAliases
            guard write.operation(db) else {
                // Mapping generated inside a rolled-back operation is not committed state.
                db.bookmarkAliases = committedAliases
                db.folderAliases = committedFolderAliases
                if let semantic = db.semanticRejection { rejected.append(semantic); continue }
                return ReplayResult(completed: index, changed: db.historyDidChange, error: db.lastHistoryError, rejected: rejected, bookmarkAliases: db.bookmarkAliases)
            }
        }
        return ReplayResult(completed: writes.count, changed: db.historyDidChange, error: nil, rejected: rejected, bookmarkAliases: db.bookmarkAliases)
    }
}

private extension Array {
    func chunked(max size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        var chunks: [[Element]] = []
        var start = 0
        while start < count {
            let end = Swift.min(start + size, count)
            chunks.append(Array(self[start..<end]))
            start = end
        }
        return chunks
    }
}

/// Where every preference goes.
///
/// `Store.directory` already sends a test instance's *files* somewhere of its own, but a
/// preference is not a file the app names: the standard defaults are the *process's* own
/// domain, so a debug build launched with `VANE_DATA_DIR` still read — and worse, wrote —
/// the user's pinned rows, favourites, last Space and every Settings toggle. That is not an
/// isolated instance; it is the same browser with a different history file.
///
/// ponytail: one `static let` and a rename at every call site, rather than an injected store
/// threaded through eighty of them. With the variable unset — normal use — this *is* the
/// standard defaults, so nothing about the shipping app changes. Ceiling: a suite plist is
/// left in `~/Library/Preferences` per test dir; `defaults delete <suite>` clears it.
extension UserDefaults {
    // `nonisolated(unsafe)` for the same reason the standard defaults are: the object is
    // made once and `UserDefaults` is thread-safe by contract — it simply predates Sendable.
    package nonisolated(unsafe) static let vane: UserDefaults = {
        guard let dir = Store.overrideDirectory else { return .standard }
        return UserDefaults(suiteName: suiteName(forDataDir: dir)) ?? .standard
    }()

    /// The same preferences as `vane`, through a second object. SwiftUI's `@AppStorage`
    /// observes `vane` and answers each write to it with a synchronous update of every
    /// window, which lands inside whatever is animating: a folder's disclosure writing its
    /// shape paid about 30 ms for it. State the views never read is written through here.
    /// Follows `vane`: the standard domain when it is that, else its data-dir suite.
    nonisolated(unsafe) static let vaneState: UserDefaults = {
        guard vane !== UserDefaults.standard, let dir = Store.overrideDirectory else { return UserDefaults() }
        return UserDefaults(suiteName: suiteName(forDataDir: dir)) ?? vane
    }()

    /// A suite name derived from the data dir, so two test instances on two dirs keep their
    /// preferences apart and one dir keeps its own across launches. djb2 rather than
    /// `hashValue`: Swift's string hashing is seeded per process and would hand the same
    /// directory a different suite on every launch.
    package nonisolated static func suiteName(forDataDir dir: String) -> String {
        var h: UInt64 = 5381
        for byte in dir.utf8 { h = h &* 33 &+ UInt64(byte) }
        return "vane.datadir." + String(h, radix: 36)
    }

    /// The file `UserDefaults` keeps a suite in. Pure, so `selfcheck --pure` can prove the
    /// arithmetic without deleting anything.
    package nonisolated static func suitePlist(_ suite: String, home: String) -> String {
        home + "/Library/Preferences/" + suite + ".plist"
    }

    /// Empty a suite this process made for itself, and note it down for the sweep.
    ///
    /// `removePersistentDomain` empties the suite but leaves the plist behind, so every
    /// `check()` that wanted a defaults suite of its own was leaving one file per run in
    /// `~/Library/Preferences` — twelve thousand of them on the machine that noticed.
    /// Unlinking it here is worth the one line, but it is not the end of the story: see
    /// `sweepScratchSuites`. Only ever call this on a scratch suite — a suite somebody's real
    /// preferences are in is not this function's business.
    package nonisolated static func dropScratchSuite(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        droppedSuites.append(suite)
        unlinkSuitePlist(suite)
    }

    // Every suite `dropScratchSuite` has emptied. `nonisolated(unsafe)` for the same reason
    // the defaults above are: this is only ever touched by `check()` bodies, which the
    // selfcheck runs one after another on one thread.
    nonisolated(unsafe) private static var droppedSuites: [String] = []

    /// Delete every dropped suite's plist for good, once this process is gone.
    ///
    /// Unlinking the file while the process is alive does not keep it gone: cfprefsd holds the
    /// domain in memory and writes an empty 42-byte plist back over the missing path whenever
    /// it next gets round to it — including once more when the process it belonged to dies.
    /// Whoever deletes it last wins, and that cannot be us.
    ///
    /// So the last word goes to somebody who outlives us: the same detached `/bin/sh` that
    /// waits on this pid in `Updater.restart`, sleeping past cfprefsd's parting write and
    /// then removing the files. Called at the end of a check run and nowhere else.
    ///
    /// ponytail: a shell that deletes for half a minute, rather than anything that tries to
    /// make cfprefsd forget a domain. These files are a check's litter; nobody reads them.
    package nonisolated static func sweepScratchSuites() {
        let homes = Set([NSHomeDirectory(), UpdaterHooks.realHome])
        let paths = droppedSuites.flatMap { s in homes.map { suitePlist(s, home: $0) } }
        guard !paths.isEmpty else { return }
        let quoted = paths.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let reaper = Process()
        reaper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Waits this process out, then keeps deleting for half a minute: cfprefsd settles the
        // domain a few seconds *after* its client is gone, and that write is the one that put
        // the file back. Measured — the plists reappeared between two and ten seconds later.
        reaper.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; "
            + "for i in 1 2 3 4 5 6 7 8 9 10; do sleep 3; rm -f "
            + quoted.joined(separator: " ") + "; done"]
        // Detached from our pipes too: a shell holding stdout open keeps `selfcheck | tail`
        // waiting the whole half minute for it.
        reaper.standardInput = FileHandle.nullDevice
        reaper.standardOutput = FileHandle.nullDevice
        reaper.standardError = FileHandle.nullDevice
        try? reaper.run()
    }

    nonisolated private static func unlinkSuitePlist(_ suite: String) {
        for home in Set([NSHomeDirectory(), UpdaterHooks.realHome]) {
            try? FileManager.default.removeItem(atPath: suitePlist(suite, home: home))
        }
    }
}

extension Store {
    /// `identitiesOnly` reads just the sync identities rows already have, with no fields,
    /// and writes nothing (`ICloudApplyContext.identitiesOnly`).
    package func captureICloud(_ enabled: Set<ICloudCategory>, profile: UUID, namespace: String = "",
                       identitiesOnly: Bool = false) async throws -> [ICloudItem] {
        await waitForImports()
        guard await flushPendingWrites(), !discarding else { throw CocoaError(.fileWriteUnknown) }
        imports += 1
        defer { finishICloudOperation() }
        do {
            let result = try await writer.captureICloud(enabled, profile: profile, namespace: namespace, identitiesOnly: identitiesOnly)
            guard await flushPendingWrites(), !discarding else { throw CocoaError(.fileWriteUnknown) }
            return result
        } catch {
            _ = await flushPendingWrites()
            throw error
        }
    }

    package func applyICloud(_ item: ICloudItem, deleting: Bool, namespace: String = "") async throws {
        let admission = ICloudApplyContext.admission
        let baseline = ICloudApplyContext.baseline
        try ICloudApplyContext.check()
        await waitForImports()
        try ICloudApplyContext.check()
        guard await flushPendingWrites(), !discarding, !Self.admissionPaused else { throw CocoaError(.fileWriteUnknown) }
        try ICloudApplyContext.check()
        imports += 1; iCloudApplies += 1
        defer { iCloudApplies -= 1; finishICloudOperation() }
        do {
            try await writer.applyICloud(item, deleting: deleting, namespace: namespace, admission: admission, baseline: baseline, lifetime: lifetime)
            guard await flushPendingWrites(), !discarding else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            _ = await flushPendingWrites()
            throw error
        }
        if item.category == .history { NotificationCenter.default.post(name: Self.historyChanged, object: self) }
        if let profileID, item.category == .bookmarks { BookmarkManager.refresh(profileID: profileID) }
    }

    private func finishICloudOperation() {
        imports -= 1
        if imports == 0 {
            let waiting = importWaiters; importWaiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }
}

private extension StoreConnection {
    func iCloudTimestamp(_ row: OpaquePointer, _ column: Int32) throws -> Double {
        let value = sqlite3_column_double(row, column)
        guard [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(row, column)), value.isFinite else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
    func prepareICloudIdentities(namespace: String) -> Bool {
        guard namespace.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        let aliasTable = "icloud_bookmark_aliases" + namespace
        guard exec("CREATE TABLE IF NOT EXISTS \(aliasTable)(alias TEXT PRIMARY KEY, canonical TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0)") else { return false }
        for table in ["bookmarks", "visits"] {
            var exists = false
            guard run("PRAGMA table_info(\(table))", [], { if self.text($0, 1) == "sync_id" { exists = true } }) else { return false }
            if !exists && !exec("ALTER TABLE \(table) ADD COLUMN sync_id TEXT") { return false }
        }
        return true
    }

    func captureICloud(_ enabled: Set<ICloudCategory>, profile: UUID, namespace: String = "", identitiesOnly: Bool = false) throws -> [ICloudItem] {
        if !identitiesOnly { guard prepareICloudIdentities(namespace: namespace) else { throw CocoaError(.fileReadCorruptFile) } }
        var result: [ICloudItem] = []
        var serializationError: Error?
        guard transaction({
            for (category, table) in [(ICloudCategory.bookmarks, "bookmarks"), (.history, "visits")] where enabled.contains(category) {
                if identitiesOnly {
                    // A library that never synced has no identities to read.
                    var exists = false
                    guard self.run("PRAGMA table_info(\(table))", [], { if self.text($0, 1) == "sync_id" { exists = true } }) else { return false }
                    if !exists { continue }
                    guard self.run("SELECT sync_id FROM \(table) WHERE sync_id IS NOT NULL", [], { row in
                        result.append(ICloudItem(category: category, id: self.text(row, 0), profileID: profile, parentID: nil, fields: [:]))
                    }) else { return false }
                } else {
                    var missing: [Int64] = []
                    guard self.run("SELECT id FROM \(table) WHERE sync_id IS NULL", [], { missing.append(sqlite3_column_int64($0, 0)) }) else { return false }
                    for row in missing {
                        guard self.run("UPDATE \(table) SET sync_id = ? WHERE id = ?", [UUID().uuidString, row]) else { return false }
                    }
                    let folder = category == .bookmarks ? "folder_id" : "NULL"
                    guard self.run("SELECT sync_id,url,title,at,\(folder) FROM \(table)", [], { row in
                        do {
                            let fields: [String: Any] = ["url": self.text(row, 1), "title": self.text(row, 2), "at": try self.iCloudTimestamp(row, 3), "kind": "page", "folderID": sqlite3_column_type(row, 4) == SQLITE_NULL ? NSNull() : self.text(row, 4)]
                            let encoded = try fields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
                            result.append(ICloudItem(category: category, id: self.text(row, 0), profileID: profile, parentID: nil, fields: encoded))
                        } catch { serializationError = error }
                    }), serializationError == nil else { return false }
                }
                if category == .bookmarks {
                    guard self.run("SELECT id,name,position FROM bookmark_folders", [], { row in
                        let fields: [String: Any] = ["name": self.text(row, 1), "position": Int(sqlite3_column_int64(row, 2)), "kind": "folder"]
                        do {
                            let encoded = try fields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
                            result.append(ICloudItem(category: .bookmarks, id: "folder:" + self.text(row, 0), profileID: profile, parentID: nil, fields: encoded))
                        } catch { serializationError = error }
                    }), serializationError == nil else { return false }
                }
            }
            return true
        }) else { throw serializationError ?? CocoaError(.fileWriteUnknown) }
        return result
    }

    func applyICloud(_ source: ICloudItem, deleting: Bool, namespace: String,
                     admission: ICloudAdmission?, baseline: [String: ICloudItem], lifetime: StoreImportCancellation) throws {
        func check() throws {
            try Task.checkCancellation(); try admission?.check()
            if lifetime.isCancelled { throw CancellationError() }
        }
        try check()
        guard exec("BEGIN IMMEDIATE") else { try check(); throw CocoaError(.fileWriteUnknown) }
        var committed = false
        defer { if !committed && sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK") } }
        // BEGIN may wait for another writer. Revoke is checked after obtaining the
        // actual write lock, and again immediately before publishing the transaction.
        try check()
        try ICloudApplyContext.$baseline.withValue(baseline) {
            try applyICloudBody(source, deleting: deleting, namespace: namespace)
        }
        try check()
        guard exec("COMMIT") else { throw CocoaError(.fileWriteUnknown) }
        committed = true
    }

    func applyICloudBody(_ source: ICloudItem, deleting: Bool, namespace: String) throws {
        var item = source
        let aliasTable = "icloud_bookmark_aliases" + namespace
        guard prepareICloudIdentities(namespace: namespace) else { throw CocoaError(.fileWriteUnknown) }
        if item.category == .bookmarks, !item.id.hasPrefix("folder:") {
            var canonical: String?, retired = false
            guard run("SELECT canonical,deleted FROM \(aliasTable) WHERE alias = ?", [item.id], { row in
                canonical = self.text(row, 0); retired = sqlite3_column_int64(row, 1) != 0
            }) else { throw CocoaError(.fileReadCorruptFile) }
            if retired && !deleting { return }
            if let canonical, deleting, canonical != item.id {
                // A journal retires losing duplicate identities separately. Their
                // tombstones must never delete the deterministic surviving bookmark.
                guard run("UPDATE \(aliasTable) SET deleted=1 WHERE alias=?", [item.id]) else { throw CocoaError(.fileWriteUnknown) }
                return
            }
            if let canonical { item.id = canonical }
        }
        if !deleting, !item.id.hasPrefix("folder:") {
            let table = item.category == .bookmarks ? "bookmarks" : "visits"
            let folder = item.category == .bookmarks ? "folder_id" : "NULL"
            var previous: [String: Data] = [:]
            var serializationError: Error?
            guard run("SELECT url,title,at,\(folder) FROM \(table) WHERE sync_id = ?", [item.id], { row in
                do {
                    let object: [String: Any] = ["url": self.text(row, 0), "title": self.text(row, 1), "at": try self.iCloudTimestamp(row, 2), "folderID": sqlite3_column_type(row, 3) == SQLITE_NULL ? NSNull() : self.text(row, 3)]
                    previous = try object.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
                } catch { serializationError = error }
            }) else { throw CocoaError(.fileReadCorruptFile) }
            if let serializationError { throw serializationError }
            if previous.isEmpty, ICloudApplyContext.baseline[source.key] != nil { return }
            let patch = ICloudApplyContext.reconcile(source, current: previous)
            item.fields = previous.merging(patch.fields) { _, incoming in incoming }
        }
        func value<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            guard let bytes = item.fields[key] else { throw CocoaError(.fileReadCorruptFile) }
            return try JSONDecoder().decode(type, from: bytes)
        }
        if item.id.hasPrefix("folder:") {
            let id = String(item.id.dropFirst(7))
            let ok: Bool
            if deleting {
                if let ownedID = folderAliases[id], ownedID != id {
                    // The identity that lost a same-name merge retires; the folder stays.
                    folderAliases[id] = nil
                    ok = true
                } else {
                    ok = run("UPDATE bookmarks SET folder_id = NULL WHERE folder_id = ?", [id])
                        && run("DELETE FROM bookmark_folders WHERE id = ?", [id])
                }
            } else {
                var current: [String: Data] = [:]
                var serializationError: Error?
                guard run("SELECT name,position FROM bookmark_folders WHERE id = ?", [folderAliases[id] ?? id], { row in
                    do {
                        current = ["name": try JSONEncoder().encode(self.text(row, 0)), "position": try JSONEncoder().encode(Int(sqlite3_column_int64(row, 1))), "kind": try JSONEncoder().encode("folder")]
                    } catch { serializationError = error }
                }) else { throw CocoaError(.fileReadCorruptFile) }
                if let serializationError { throw serializationError }
                if current.isEmpty, ICloudApplyContext.baseline[source.key] != nil { return }
                item.fields = current.merging(ICloudApplyContext.reconcile(source, current: current).fields) { _, incoming in incoming }
                let name = try value("name", String.self)
                let position = try value("position", Int.self)
                // Existing same-name folders retain the deterministic surviving identity.
                ok = run("INSERT INTO bookmark_folders(id,name,position,created_at) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,position=excluded.position", [id, name, position, Date.now.timeIntervalSince1970])
                    || mergeICloudBookmarkFolder(named: name, id: id)
            }
            guard ok else { throw CocoaError(.fileWriteUnknown) }; return
        }
        let table = item.category == .bookmarks ? "bookmarks" : "visits"
        if deleting {
            let removed: Bool = {
                if item.category == .bookmarks {
                    guard self.run("INSERT INTO \(aliasTable)(alias,canonical,deleted) VALUES(?,?,1) ON CONFLICT(alias) DO UPDATE SET deleted=1", [item.id,item.id]),
                          self.run("UPDATE \(aliasTable) SET deleted=1 WHERE canonical = ?", [item.id]) else { return false }
                }
                return self.run("DELETE FROM \(table) WHERE sync_id = ?", [item.id])
            }()
            guard removed else { throw CocoaError(.fileWriteUnknown) }
            if item.category == .history { historyDidChange = true }
            return
        }
        let url = try value("url", String.self), title = try value("title", String.self), at = try value("at", Double.self)
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), at.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        let folder = try item.fields["folderID"].flatMap { try JSONDecoder().decode(String?.self, from: $0) }
        let written: Bool = {
            if item.category == .bookmarks {
                var collision: String?
                guard self.run("SELECT sync_id FROM bookmarks WHERE url = ?", [url], { collision = self.text($0, 0) }) else { return false }
                if let collision, !collision.isEmpty {
                    let surviving = min(collision, item.id)
                    for alias in Set([collision, item.id, source.id]) {
                        guard self.run("INSERT INTO \(aliasTable)(alias,canonical,deleted) VALUES(?,?,0) ON CONFLICT(alias) DO UPDATE SET canonical=excluded.canonical", [alias,surviving]) else { return false }
                    }
                    guard self.run("UPDATE \(aliasTable) SET canonical=? WHERE canonical IN (?,?)", [surviving,collision,item.id]) else { return false }
                    return self.run("UPDATE bookmarks SET title=?,at=?,folder_id=?,sync_id=? WHERE url=?", [title, at, folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(), min(collision, item.id), url])
                }
            }
            var rowID: Int64?
            guard self.run("SELECT id FROM \(table) WHERE sync_id = ?", [item.id], { rowID = sqlite3_column_int64($0, 0) }) else { return false }
            if let rowID {
                if item.category == .bookmarks { return self.run("UPDATE bookmarks SET url=?,title=?,at=?,folder_id=? WHERE id=?", [url,title,at,folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(),rowID]) }
                return self.run("UPDATE visits SET url=?,title=?,at=? WHERE id=?", [url,title,at,rowID])
            }
            if item.category == .bookmarks { return self.run("INSERT INTO bookmarks(url,title,at,folder_id,sync_id) VALUES(?,?,?,?,?)", [url,title,at,folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(),item.id]) }
            // The same visit under another identity, as when a backup restore brought back
            // a visit that had no identity yet and capture gave it a new one: one row, and
            // every Mac settles on the lower identity. The journal retires the other
            // (`ICloudJournal.markApplied`), so no visit shows twice anywhere.
            var twin: (row: Int64, id: String?)?
            guard self.run("SELECT id,sync_id FROM visits WHERE url = ? AND at = ? ORDER BY id LIMIT 1", [url, at], { row in
                twin = (sqlite3_column_int64(row, 0), sqlite3_column_type(row, 1) == SQLITE_NULL ? nil : self.text(row, 1))
            }) else { return false }
            if let twin {
                guard twin.id.map({ item.id < $0 }) ?? true else { return true }
                return self.run("UPDATE visits SET sync_id=? WHERE id=?", [item.id, twin.row])
            }
            return self.run("INSERT INTO visits(url,title,at,sync_id) VALUES(?,?,?,?)", [url,title,at,item.id])
        }()
        guard written else { throw CocoaError(.fileWriteUnknown) }
        if item.category == .history { historyDidChange = true }
    }
}

extension Store {
    /// Two Macs' same-name bookmark folders settle on one identity. Scratch database only.
    package static func iCloudFolderCheck() -> [(String, Bool)] { StoreConnection.iCloudFolderCheck() }
    /// One visit under two sync identities settles on one row and one identity, and a
    /// read-only capture assigns none. Scratch database only.
    package static func iCloudVisitCheck() -> [(String, Bool)] { StoreConnection.iCloudVisitCheck() }
}

private extension StoreConnection {
    package static func iCloudVisitCheck() -> [(String, Bool)] {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vane-visit-check-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let db = StoreConnection(path: path), profile = UUID(), url = "https://visited.example/", at = 1_700_000_000.25
        func visit(_ id: String, at time: Double = at) -> Bool {
            guard let fields = try? (["url": url, "title": "Visited", "at": time, "kind": "page", "folderID": NSNull()] as [String: Any]).mapValues({
                try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys])
            }) else { return false }
            let item = ICloudItem(category: .history, id: id, profileID: profile, parentID: nil, fields: fields)
            return (try? db.applyICloud(item, deleting: false, namespace: "", admission: nil, baseline: [:],
                                        lifetime: StoreImportCancellation())) != nil
        }
        func rows() -> [String?] {
            var out: [String?] = []
            _ = db.run("SELECT sync_id FROM visits ORDER BY id", []) { out.append(sqlite3_column_type($0, 0) == SQLITE_NULL ? nil : db.text($0, 0)) }
            return out
        }
        // A visit recorded while History sync was off: no identity yet.
        let prepared = db.prepareICloudIdentities(namespace: "")
            && db.run("INSERT INTO visits(url,title,at) VALUES(?,?,?)", [url, "Visited", at])
        let unread = (try? db.captureICloud([.history], profile: profile, identitiesOnly: true)) ?? [ICloudItem(category: .history, id: "x", profileID: nil, parentID: nil, fields: [:])]
        return [
            ("a read-only capture reads no visit without an identity, and gives it none", prepared && unread.isEmpty && rows() == [nil]),
            ("a synced visit matching one with no identity adopts it, not a second row", visit("m") && rows() == ["m"]),
            ("…a higher identity for the same visit adds nothing", visit("z") && rows() == ["m"]),
            ("…a lower one takes its place", visit("a") && rows() == ["a"]),
            ("a visit at another time is its own row", visit("n", at: at + 1) && rows() == ["a", "n"]),
        ]
    }

    package static func iCloudFolderCheck() -> [(String, Bool)] {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vane-folder-check-\(UUID().uuidString).db").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let db = StoreConnection(path: path), profile = UUID()
        func folder(_ id: String, deleting: Bool = false) -> Bool {
            guard let fields = try? ["name": "Work", "position": 0, "kind": "folder"].mapValues({
                try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed])
            }) else { return false }
            let item = ICloudItem(category: .bookmarks, id: "folder:" + id, profileID: profile, parentID: nil, fields: fields)
            return (try? db.applyICloud(item, deleting: deleting, namespace: "", admission: nil, baseline: [:],
                                        lifetime: StoreImportCancellation())) != nil
        }
        func folders() -> [String] { db.bookmarkFolders().map(\.id) }
        func filed() -> [String] {
            var out: [String] = []
            _ = db.run("SELECT folder_id FROM bookmarks", []) { out.append(db.text($0, 0)) }
            return out
        }
        _ = db.createBookmarkFolder(named: "Work", id: "m")
        _ = db.addBookmarks([(URL(string: "https://work.example")!, "Work")], to: "m")
        return [
            ("a same-name folder with a larger identity files into the local one", folder("z") && folders() == ["m"]),
            ("a same-name folder with a smaller identity takes over the local one",
             folder("a") && folders() == ["a"] && filed() == ["a"]),
            ("the identity that lost the merge retires without deleting the folder",
             folder("m", deleting: true) && folders() == ["a"] && filed() == ["a"]),
            ("deleting the surviving identity deletes the folder", folder("a", deleting: true) && folders().isEmpty),
        ]
    }
}

private extension StoreBulkWriter {
    func captureICloud(_ enabled: Set<ICloudCategory>, profile: UUID, namespace: String = "", identitiesOnly: Bool = false) throws -> [ICloudItem] {
        let db = StoreConnection(path: path, initialize: false)
        return try db.captureICloud(enabled, profile: profile, namespace: namespace, identitiesOnly: identitiesOnly)
    }
    func applyICloud(_ item: ICloudItem, deleting: Bool, namespace: String,
                     admission: ICloudAdmission?, baseline: [String: ICloudItem], lifetime: StoreImportCancellation) throws {
        try Task.checkCancellation(); try admission?.check()
        if lifetime.isCancelled { throw CancellationError() }
        let db = StoreConnection(path: path, initialize: false)
        db.folderAliases = folderAliases
        db.bookmarkAliases = bookmarkAliases
        try db.applyICloud(item, deleting: deleting, namespace: namespace, admission: admission, baseline: baseline, lifetime: lifetime)
        folderAliases = db.folderAliases; bookmarkAliases = db.bookmarkAliases
    }
}
