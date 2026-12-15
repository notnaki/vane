import AppKit
import WebKit
import CryptoKit
import ImageIO
import Darwin

/// ponytail: WKDownload still does the transfer, the resume data and the progress
/// reporting. What it does not do is remember anything across a launch, so this file is
/// the destination policy, a JSON list on disk per profile, and the pause/resume plumbing.
@MainActor package final class Downloads: NSObject, ObservableObject, WKDownloadDelegate {

    fileprivate static var cache: [UUID: Downloads] = [:]

    package static func manager(for id: UUID) -> Downloads {
        if let hit = cache[id] { return hit }
        let fresh = Downloads(profileID: id, directory: Store.directory)
        cache[id] = fresh
        return fresh
    }

    /// Drop the list and both on-disk files. Call this when a profile is deleted.
    package static func forget(_ id: UUID, in dir: URL = Store.directory) {
        if let manager = cache[id] {
            manager.invalidated = true
            manager.destinationRefreshGeneration &+= 1
            manager.destinationRefresh?.cancel()
            manager.destinationRefresh = nil
            manager.destinationRefreshRequested = false
            for download in manager.pendingDownloads.values {
                download.delegate = nil
                download.cancel { _ in }
            }
            manager.pendingDownloads = [:]
            for request in manager.extensionRequests.values { request.done(.failure(ExtensionHost.Failure("Download canceled."))) }
            manager.extensionRequests = [:]
            manager.privateSources = [:]
            manager.origins = [:]
            for item in manager.items {
                if item.status.isLive { manager.cancel(item) }
                item.operation = UUID()
                item.privateStore = nil
                item.privateResumer?.stopLoading()
                item.privateResumer = nil
                item.sourceWeb = nil
                manager.deleteResume(item)
                ScopedPaths.releaseBookmark(owner: item.scopeOwner)
                item.destinationLease = nil
            }
            manager.items = []
            manager.retryOrigins = [:]
            manager.resuming = [:]
            manager.saveAsDownloads = [:]
            manager.privateResumeData = [:]
            manager.resumer?.stopLoading()
            manager.resumer = nil
        }
        cache[id] = nil
        try? FileManager.default.removeItem(at: listURL(for: id, in: dir))
        SnapshotPersistence.removeUnreadableCopies(of: listURL(for: id, in: dir))
        try? FileManager.default.removeItem(at: resumeDir(for: id, in: dir))
        try? FileManager.default.removeItem(at: captureDirectory(for: id, in: dir))
    }

    /// Retention policy: the newest 200 *finished* entries per profile (done, missing or
    /// failed-for-good). Anything running or paused is exempt from the cap — the list is
    /// the only handle on those, so evicting one would strand a transfer the user can
    /// still finish. Trimming happens on every save, so it is bounded, not swept.
    static let historyLimit = 200

    package let profileID: UUID
    let directory: URL
    /// A sandboxed instance never registers for app notifications and never builds a
    /// WKWebView. `check()` uses one.
    private let sandboxed: Bool
    /// Nil for ordinary isolated checks; production uses .vane and a focused check can
    /// supply a throwaway suite to exercise preference migration.
    private let locationDefaults: UserDefaults?
    private var privateResumeData: [UUID: Data] = [:]
    private var invalidated = false
    private var destinationRefresh: Task<Void, Never>?
    private var destinationRefreshGeneration: UInt64 = 0
    private var destinationRefreshRequested = false
    private let destinationProbe: @Sendable (DestinationRequest) -> DestinationResult
    private let asynchronousDestinationInspection: Bool
    private var pendingDownloads: [ObjectIdentifier: WKDownload] = [:]
    /// Reservations span profiles until WebKit creates a file that the filesystem can
    /// protect. They never create placeholder files, which WKDownload rejects.
    private static var pendingDestinations: [UUID: URL] = [:]

    #if DEBUG
    enum NativeCallbackKind: Hashable { case retry, resume }
    struct NativeCallbackIdentity: Hashable {
        let kind: NativeCallbackKind
        let itemID: UUID
        let operation: UUID
    }
    enum NativeCallbackPhase { case arrived, cancelled }
    // Fixtures may delay the real SDK callback, and observe its native cancel ack.
    // Only primitive operation metadata is exposed; the default delivery is immediate.
    var nativeCallbackGate: ((NativeCallbackIdentity, @escaping @MainActor () -> Void) -> Void)?
    var nativeCallbackObserver: ((NativeCallbackIdentity, NativeCallbackPhase) -> Void)?
    #endif

    @Published package var items: [Item] = []

    /// Where finished files land: the profile's own folder, unless a harness has pointed
    /// this instance somewhere else.
    package var destinationDirectory: URL {
        get { override ?? DownloadLocation.directory(for: profileID) }
        set { override = newValue }
    }
    private var override: URL?

    package init(profileID: UUID = ProfileManager.defaultID,
         directory: URL = Store.directory,
         sandboxed: Bool = false,
         locationDefaults: UserDefaults? = nil,
         destinationProbe: (@Sendable (DestinationRequest) -> DestinationResult)? = nil) {
        self.profileID = profileID
        self.directory = directory
        self.sandboxed = sandboxed
        self.destinationProbe = destinationProbe ?? Self.inspectDestination
        self.asynchronousDestinationInspection = !sandboxed || destinationProbe != nil
        self.locationDefaults = profileID == Profile.incognito.id ? nil
            : locationDefaults ?? (sandboxed ? nil : .vane)
        super.init()
        // History, resumed transfers and Finder actions inspect saved destination URLs
        // before the next download asks for a destination. Reopen the folder's sandbox
        // grant before `load()` decides that a finished file has gone missing.
        if sandboxed, let locationDefaults = self.locationDefaults {
            _ = DownloadLocation.directory(for: profileID, defaults: locationDefaults)
        }
        load()
        guard !sandboxed else { return }
        // Quitting mid-download is the interruption people actually hit; see `pauseAll`.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pauseAll() }
        }
    }

    // MARK: The list

    /// The row as it is shown and as it is stored. `state` is deliberately still the three
    /// cases it always had, because UI.swift switches over it exhaustively and I cannot
    /// edit that file; `status` is the honest one. ponytail: two fields beat forking the UI.
    @MainActor package final class Item: ObservableObject, Identifiable {
        package let id: UUID
        /// Retained across launches so downloads from different profiles have one order.
        package let started: Date
        /// Distinct per loaded instance, since a check or another manager can open the
        /// same record ID while this manager still holds its grant.
        fileprivate let scopeOwner = UUID()
        /// nil for a restored row and for anything interrupted — the WKDownload died with
        /// the process, or with the connection, that owned it.
        package private(set) var download: WKDownload?
        @Published package var name: String
        /// Destination on disk. Kept spelled `url` because UI.swift and `reveal` read it.
        @Published package var url: URL?
        @Published package var source: URL?
        /// The last redirect target the transfer followed; resume data replays it.
        package fileprivate(set) var transfer: URL?
        /// Which extension asked for this row (`chrome.downloads`), and the URL it named:
        /// not saved, as Chrome's ids are not.
        package fileprivate(set) var byExtension: (id: String, name: String, url: String)?
        /// `conflictAction: 'overwrite'`: the name in this folder the finished file takes.
        // ponytail: not saved, so an overwrite a quit interrupts finishes, once resumed,
        // under the stand-in name. Save it in the record if anyone notices.
        fileprivate var replaces: String?
        /// A Save panel's Replace: the chosen file the finished download takes the place of.
        /// Saved, so a download resumed after a relaunch still leaves macOS's temporary folder.
        fileprivate var replacesFile: URL?
        /// The extension gave the path, so Tidy Downloads leaves the name alone.
        fileprivate var namedByExtension = false
        /// A paused row's reason the destination check's own covers for now.
        fileprivate var reasonBeforeCheck: String?
        fileprivate var sourceMethod: String?
        @Published fileprivate(set) var retryPending = false
        fileprivate weak var sourceWeb: WKWebView?
        fileprivate var privateStore: WKWebsiteDataStore?
        fileprivate var privateResumer: WKWebView?
        fileprivate var resumePending = false
        fileprivate var destinationResumeOperation: UUID?
        fileprivate var partialIdentity: FileIdentity?
        @Published var fraction = 0.0
        @Published package var state: State = .running
        @Published package var received: Int64 = 0
        @Published package var total: Int64 = 0
        @Published package var completed: Date?
        @Published package var status: Status = .running
        /// How fast bytes are arriving, smoothed. Zero until two samples are in — an ETA
        /// off the first tick of a transfer is a number made up.
        @Published var bytesPerSecond: Double = 0

        /// The last rate sample: when it was taken and how many bytes had arrived by then.
        private var sampledAt: Date?
        private var sampledBytes: Int64 = 0

        /// Basename of the resume blob, or nil when there is nothing to resume from.
        fileprivate var resumeFile: String?
        fileprivate var resumeChecksum: String?
        /// Grant for the destination folder, or for the file chosen in a Save panel.
        /// The profile may choose a different folder before this row is opened or resumed.
        fileprivate var destinationBookmark: Data?
        /// Save panels grant the selected file, not its containing directory.
        fileprivate var destinationBookmarkIsFile: Bool?
        /// A screenshot listed in Media, not something Vane downloaded.
        package fileprivate(set) var screenshot = false
        fileprivate var destinationLease: DownloadDestinationLease?
        @Published fileprivate(set) var inspectedDestination: DestinationRequest?
        @Published fileprivate(set) var resumeEligibility = ResumeEligibility.pending
        /// Distinguishes "the user pressed pause" from "the network fell over" — the two
        /// need different words when the resume data turns out not to exist.
        fileprivate var pausedByUser = false
        fileprivate var operation = UUID()
        fileprivate var onProgress: (() -> Void)?
        private var obs: [NSKeyValueObservation] = []

        enum ResumeEligibility: Equatable { case pending, available, unavailable }
        package enum State: Equatable { case running, done, failed(String) }
        package enum Status: Equatable {
            case running, paused, done, missing, failed
            /// Paused and interrupted rows are the ones a resume can be offered for.
            package var isLive: Bool { self == .running || self == .paused }
        }

        init(_ download: WKDownload, name: String) {
            self.id = UUID()
            self.started = .now
            self.name = Downloads.filenameWithoutBidiControls(name)
            watch(download)
        }

        fileprivate init(record: Record) {
            id = record.id
            started = record.started ?? record.completed ?? .distantPast
            name = Downloads.filenameWithoutBidiControls(record.name)
            url = record.destination
            source = record.source
            sourceMethod = record.sourceMethod
            transfer = record.transfer
            partialIdentity = record.partialIdentity
            total = record.total
            received = record.received
            completed = record.completed
            resumeFile = record.resumeFile
            resumeChecksum = record.resumeChecksum
            destinationBookmark = record.destinationBookmark
            destinationBookmarkIsFile = record.destinationBookmarkIsFile
            replacesFile = record.replacesFile
            screenshot = record.screenshot == true
            fraction = record.total > 0 ? min(1, Double(record.received) / Double(record.total)) : 0
            switch record.state {
            case "running": status = .running; state = .running
            case "done":    status = .done;    state = .done
            case "paused":  status = .paused;  state = .failed(record.reason.isEmpty ? "Paused" : record.reason)
            case "missing": status = .missing; state = .failed(Downloads.missingText)
            default:        status = .failed;  state = .failed(record.reason.isEmpty ? "Failed" : record.reason)
            }
        }

        fileprivate var record: Record {
            var reason = ""
            if case .failed(let why) = state { reason = why }
            let name: String
            switch status {
            case .running: name = "running"
            case .paused:  name = "paused"
            case .done:    name = "done"
            case .missing: name = "missing"
            case .failed:  name = "failed"
            }
            return Record(id: id, name: self.name, destination: url, source: source,
                          total: total, received: received, state: name, reason: reason,
                          completed: completed, resumeFile: resumeFile,
                          destinationBookmark: destinationBookmark,
                          destinationBookmarkIsFile: destinationBookmarkIsFile,
                          started: started, sourceMethod: sourceMethod, partialIdentity: partialIdentity,
                          resumeChecksum: resumeChecksum, transfer: transfer, screenshot: screenshot ? true : nil,
                          replacesFile: replacesFile)
        }

        fileprivate func watch(_ d: WKDownload) {
            download = d
            obs = [
                d.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] p, _ in
                    MainActor.assumeIsolated { self?.updateProgress(p) }
                },
                // Indeterminate transfers do not change fractionCompleted as bytes
                // arrive. Observe their actual written count for persistence/cleanup.
                d.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] p, _ in
                    MainActor.assumeIsolated { self?.updateProgress(p) }
                }
            ]
        }

        func updateProgress(_ progress: Progress) {
            // WebKit can notify both observed keys for the same sample. @Published
            // emits even for equal assignments, which also invalidates the combined
            // Library. Keep exact byte values and skip only redundant publications.
            if fraction != progress.fractionCompleted { fraction = progress.fractionCompleted }
            if received != progress.completedUnitCount { received = progress.completedUnitCount }
            if progress.totalUnitCount > 0, total != progress.totalUnitCount { total = progress.totalUnitCount }
            sample()
            onProgress?()
        }

        /// One rate sample every half second, folded into the last one. Sampling on every
        /// progress tick instead would read whatever the last packet happened to be, and an
        /// ETA that jumps between "2 seconds" and "4 minutes" is worse than none.
        private func sample(now: Date = .now) {
            guard let then = sampledAt else {
                sampledAt = now
                sampledBytes = received
                return
            }
            let elapsed = now.timeIntervalSince(then)
            guard elapsed >= 0.5 else { return }
            let rate = Downloads.smoothed(previous: bytesPerSecond,
                                          bytes: received - sampledBytes, over: elapsed)
            if bytesPerSecond != rate { bytesPerSecond = rate }
            sampledAt = now
            sampledBytes = received
        }

        /// Stop observing and forget the WKDownload. Anything that ends a transfer calls
        /// this, so `items.first { $0.download === d }` can never match a dead download.
        fileprivate func unwatch() {
            obs = []
            download = nil
        }
    }

    /// One row on disk. Filename, destination, source, size, bytes received, state and
    /// completion date, per the brief; plus the name of the resume blob in `resumeDir`
    /// and a folder bookmark so this row remains accessible after the profile moves on.
    package struct Record: Codable, Equatable, Sendable {
        package var id = UUID()
        package var name: String
        var destination: URL?
        package var source: URL?
        package var total: Int64 = 0
        var received: Int64 = 0
        /// running | paused | done | missing | failed. A string, not the enum, so a future
        /// state cannot make an old JSON file undecodable.
        package var state: String
        var reason: String = ""
        package var completed: Date?
        var resumeFile: String?
        var destinationBookmark: Data?
        var destinationBookmarkIsFile: Bool?
        var started: Date?
        var sourceMethod: String?
        var partialIdentity: FileIdentity?
        var resumeChecksum: String?
        var transfer: URL?
        var screenshot: Bool?
        var replacesFile: URL?

        /// A synthetic row for checks in feature modules, which cannot see the memberwise init.
        package static func synthetic(name: String, destination: URL?, source: URL? = nil,
                                      state: String, completed: Date? = nil) -> Record {
            Record(name: name, destination: destination, source: source, state: state, completed: completed)
        }
    }

    struct FileIdentity: Codable, Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        nonisolated static func at(_ url: URL) -> FileIdentity? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
            return FileIdentity(device: device.uint64Value, inode: inode.uint64Value)
        }
    }

    static let missingText = "The file was moved or deleted."

    /// A path existing is insufficient: a folder, unreadable file, or truncated finished
    /// file cannot be opened as a successful download.
    nonisolated static func validFileSize(_ url: URL, expected: Int64? = nil) -> Int64? {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize,
              FileManager.default.isReadableFile(atPath: url.path),
              expected == nil || Int64(size) == expected else { return nil }
        return Int64(size)
    }


    // MARK: Paths

    package nonisolated static func listURL(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("downloads\(ProfileManager.suffix(id)).json")
    }

    /// Resume blobs get their own directory, one file per download, rather than a base64
    /// field in the index. WebKit's resume data carries the whole partial-response
    /// bookkeeping and runs from tens of kilobytes into megabytes; inlining it would mean
    /// rewriting (and inflating by a third) the entire list on every progress tick, and
    /// would make the index unreadable by eye. The blob is deleted the moment the download
    /// finishes, is cleared, or is proven stale.
    nonisolated static func resumeDir(for id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("downloads-resume\(ProfileManager.suffix(id))", isDirectory: true)
    }

    // MARK: Load and save

    /// The index exists but could not be read; the first save copies it aside first.
    private var listUnreadable = false

    private func load() {
        guard profileID != Profile.incognito.id else { return }
        let url = Self.listURL(for: profileID, in: directory)
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            listUnreadable = SnapshotPersistence.isFile(url)
            return
        }
        var upgraded = false
        items = records.map { r in
            var r = r
            // "running" on disk means the process died mid-transfer. There is no WKDownload
            // to adopt, so it is interrupted: resumable if a blob survived, dead if not.
            if r.state == "running" {
                r.state = r.resumeFile == nil ? "failed" : "paused"
                if r.reason.isEmpty { r.reason = r.resumeFile == nil ? "Interrupted by quitting" : "Paused" }
            }
            // History whose file the user has since deleted or moved must not offer a
            // broken "Show in Finder".
            let item = Item(record: r)
            if !sandboxed { return item }
            // Older indexes have no row bookmark. While the current folder's grant is
            // still available, give those rows their own copy before the user changes it.
            if item.destinationBookmark == nil, item.destinationBookmarkIsFile != true,
               let target = item.url,
               let locationDefaults,
               let grant = DownloadLocation.bookmark(for: target, profileID: profileID,
                                                     defaults: locationDefaults) {
                item.destinationBookmark = grant
                upgraded = true
            }
            let destination = restoredDestination(item)
            if item.status == .paused {
                if item.destinationBookmark != nil && destination == nil {
                    item.state = .failed("Download folder unavailable. Reconnect it to resume.")
                } else if let why = resumeProblem(item) {
                    item.status = .failed
                    item.state = .failed(why)
                    deleteResume(item)
                    removePartial(item)
                    upgraded = true
                }
            }
            if r.state == "done", let d = destination,
               Self.validFileSize(d) != nil { return item }
            if r.state == "done" {
                item.status = .missing
                item.state = .failed(Self.missingText)
            }
            return item
        }
        for i in items {
            i.onProgress = { [weak self, weak i] in
                if let i { self?.capturePartialIdentity(i) }
                self?.throttledSave()
            }
        }
        if !sandboxed {
            refreshMissing()
            return
        }
        if backfillPendingRows() {
            upgraded = true
            for item in items where item.status == .missing {
                if let destination = restoredDestination(item),
                   Self.validFileSize(destination) != nil {
                    item.status = .done
                    item.state = .done
                }
            }
        }
        if upgraded { save() }
    }

    /// A previous preference bookmark can be kept here when its volume is absent and
    /// even its path cannot be resolved during a Settings change. Try again on load and
    /// whenever the downloads list refreshes after a volume returns.
    private func backfillPendingRows() -> Bool {
        guard let defaults = locationDefaults else { return false }
        let key = DownloadLocation.pendingDirectoryKey(profileID)
        let pending = (defaults.array(forKey: key) as? [Data]) ?? []
        var unresolved: [Data] = []
        var changed = false
        for grant in pending {
            guard let folder = ScopedPaths.bookmarkedURL(grant) else {
                unresolved.append(grant)
                continue
            }
            let selected = folder.resolvingSymlinksInPath().path
            var attached = items.contains { $0.destinationBookmark == grant }
            for item in items where item.destinationBookmark == nil
                && item.destinationBookmarkIsFile != true {
                guard item.url?.deletingLastPathComponent().resolvingSymlinksInPath().path
                    == selected else { continue }
                item.destinationBookmark = grant
                changed = true
                attached = true
            }
            if !attached { unresolved.append(grant) }
        }
        if unresolved.count != pending.count {
            if unresolved.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(unresolved, forKey: key) }
        }
        return changed
    }

    /// A folder may have been inaccessible when this manager loaded. Once the user
    /// chooses it again, repair the rows already in memory and persist their grants.
    fileprivate static func backfillCachedRows(for id: UUID, folder: URL, grant: Data) {
        guard let manager = cache[id] else { return }
        var changed = false
        let selected = folder.resolvingSymlinksInPath().path
        for item in manager.items where item.destinationBookmark == nil
            && item.destinationBookmarkIsFile != true {
            guard item.url?.deletingLastPathComponent().resolvingSymlinksInPath().path == selected else {
                continue
            }
            item.destinationBookmark = grant
            changed = true
        }
        if changed {
            manager.refreshMissing()
            manager.save()
        }
    }

    /// Settings can be opened before the downloads manager. Upgrade old JSON rows while
    /// the previous folder's extension is still active, before replacing that choice.
    fileprivate static func backfillPersistedRows(for id: UUID, in directory: URL,
                                                  folder: URL, grant: Data) {
        let list = listURL(for: id, in: directory)
        guard let data = try? Data(contentsOf: list),
              var records = try? JSONDecoder().decode([Record].self, from: data) else { return }
        let selected = folder.resolvingSymlinksInPath().path
        var changed = false
        for index in records.indices where records[index].destinationBookmark == nil
            && records[index].destinationBookmarkIsFile != true {
            guard records[index].destination?.deletingLastPathComponent()
                .resolvingSymlinksInPath().path == selected else { continue }
            records[index].destinationBookmark = grant
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(records) {
            try? encoded.write(to: list, options: .atomic)
        }
    }

    /// Trims to the cap and writes the index. Called on every state change and, throttled,
    /// while bytes are arriving.
    package func save() {
        guard !invalidated else { return }
        changed()
        lastSave = .now
        lastIndexWrite = .now
        var keep: [Item] = []
        var evicted: [Item] = []
        var finished = 0
        for i in items {
            if i.status.isLive { keep.append(i); continue }
            finished += 1
            if finished <= Self.historyLimit { keep.append(i) } else { evicted.append(i) }
        }
        for e in evicted {
            deleteResume(e)
            ScopedPaths.releaseBookmark(owner: e.scopeOwner)
            e.destinationLease = nil
        }
        if !evicted.isEmpty { items = keep }
        guard profileID != Profile.incognito.id else { return }
        guard let data = try? JSONEncoder().encode(keep.map(\.record)) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = Self.listURL(for: profileID, in: directory)
        if listUnreadable {
            guard SnapshotPersistence.keepUnreadable(url) != nil else { return }
            listUnreadable = false
        }
        try? data.write(to: url, options: .atomic)
    }

    private var lastSave = Date.distantPast
    /// Whoever waits in `nextChange`, woken on every save, so `chrome.downloads` hears
    /// of changes without a clock.
    private var changeWaiters: [UUID: (waiter: CheckedContinuation<Void, Never>, timer: Task<Void, Never>)] = [:]

    private func changed() {
        let waiters = changeWaiters.values
        changeWaiters = [:]
        for waiter in waiters { waiter.timer.cancel(); waiter.waiter.resume() }
    }

    /// Returns at the next save (or other change an extension can see), or after `limit`.
    package func nextChange(within limit: Duration) async {
        let id = UUID()
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let timer = Task { [weak self] in
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                self?.changeWaiters.removeValue(forKey: id)?.waiter.resume()
            }
            changeWaiters[id] = (waiter, timer)
        }
    }

    /// Bytes arrive dozens of times a second; the index does not need to. One write a
    /// second keeps a hard quit's record within a second of the truth.
    ///
    /// Byte counts alone (nothing resumes from them) reach the index every 30 s at most;
    /// `chrome.downloads` still hears of them every second. State changes save at once, and
    /// so does a newly captured file identity or grant: a crash must not orphan the partial.
    private func throttledSave() {
        guard Date.now.timeIntervalSince(lastSave) > 1 else { return }
        guard identityPending || Date.now.timeIntervalSince(lastIndexWrite) > 30 else {
            lastSave = .now
            changed()
            return
        }
        identityPending = false
        save()
    }
    private var lastIndexWrite = Date.distantPast
    private var identityPending = false

    /// Insert a row that has no WKDownload behind it — a seam for `check()`, and the only
    /// way to put a synthetic record into the list.
    @discardableResult
    package func add(_ record: Record) -> Item {
        var record = record
        if record.started == nil { record.started = record.completed ?? .now }
        let item = Item(record: record)
        if item.partialIdentity == nil, item.received > 0, item.status.isLive, let url = item.url {
            item.partialIdentity = FileIdentity.at(url)
        }
        item.onProgress = { [weak self, weak item] in
            if let item { self?.capturePartialIdentity(item) }
            self?.throttledSave()
        }
        items.insert(item, at: 0)
        save()
        return item
    }

    enum CaptureSaveError: LocalizedError {
        case unavailable, invalid
        var errorDescription: String? {
            switch self {
            case .unavailable: "This capture cannot be saved to Media right now. Private captures stay temporary."
            case .invalid: "The captured image is invalid or too large. Try capturing a smaller region."
            }
        }
    }

    nonisolated static func captureDirectory(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("captures-\(id.uuidString)", isDirectory: true)
    }

    /// Captures are saved files in the existing Media pipeline, not a second library.
    /// Publish only after both the PNG and the shared saved-file index are durable.
    @discardableResult package func saveCapture(_ png: Data, title: String, source: URL?) async throws -> Item {
        guard !invalidated, profileID != Profile.incognito.id,
              !AppLifecycle.shared.persistenceExitInProgress else { throw CaptureSaveError.unavailable }
        let root = directory
        let folder = Self.captureDirectory(for: profileID, in: root)
        let id = UUID()
        let cleaned = title.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:")))
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = cleaned.isEmpty ? "Vane Capture" : String(decoding: cleaned.utf8.prefix(100), as: UTF8.self)
        let name = "\(prefix) – \(id.uuidString.prefix(8)).png"
        let file = folder.appendingPathComponent(name)
        do {
            try await Task.detached(priority: .userInitiated) {
                guard !png.isEmpty, png.count <= 32 * 1024 * 1024,
                      png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                      let image = CGImageSourceCreateWithData(png as CFData, nil),
                      CGImageSourceGetStatus(image) == .statusComplete else { throw CaptureSaveError.invalid }
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try BackupIO.directory(folder)
                try BackupIO.write(png, file)
            }.value
            guard !invalidated, !AppLifecycle.shared.persistenceExitInProgress else { throw CaptureSaveError.unavailable }
            let list = Self.listURL(for: profileID, in: directory)
            if FileManager.default.fileExists(atPath: list.path) {
                // Never turn an unreadable existing index into an apparently empty list.
                _ = try JSONDecoder().decode([Record].self, from: BackupIO.read(list))
            }
            let item = Item(record: Record(id: id, name: name, destination: file, source: source,
                total: Int64(png.count), received: Int64(png.count), state: "done", completed: .now, started: .now))
            var finished = 0
            let candidate = ([item] + items).filter { row in
                if row.status.isLive { return true }
                finished += 1
                return finished <= Self.historyLimit
            }
            try BackupIO.write(JSONEncoder().encode(candidate.map(\.record)), list)
            for evicted in items where !candidate.contains(where: { $0 === evicted }) {
                deleteResume(evicted)
                ScopedPaths.releaseBookmark(owner: evicted.scopeOwner)
                evicted.destinationLease = nil
            }
            items = candidate
            lastSave = .now
            return item
        } catch {
            try? FileManager.default.removeItem(at: file)
            if invalidated { _ = rmdir(folder.path) }
            throw error
        }
    }

    /// Clears the history. Running and paused rows stay: the list is the only handle on
    /// them, and "clear" should not silently throw away a resumable transfer.
    func clear() {
        for i in items where !i.status.isLive {
            deleteResume(i)
            ScopedPaths.releaseBookmark(owner: i.scopeOwner)
            i.destinationLease = nil
        }
        items = items.filter(\.status.isLive)
        // The user asked for the history gone, so no copy of an unreadable list is kept
        // either, whether this save would make one or an earlier one already did.
        listUnreadable = false
        save()
        guard profileID != Profile.incognito.id else { return }
        SnapshotPersistence.removeUnreadableCopies(of: Self.listURL(for: profileID, in: directory))
    }

    package struct DestinationRequest: Sendable, Equatable {
        var id: UUID
        var operation: UUID
        var record: Record
        var resumeDirectory: URL
        var fallbackGrants: [Data]
        var inMemoryResumeData: Data? = nil
    }
    package struct DestinationResult: Sendable {
        var request: DestinationRequest
        package var url: URL?
        var bookmark: Data?
        var lease: DownloadDestinationLease?
        var readable = false
        var unavailable = false
        var resumeIssue: String?
        var resumeData: Data?
    }

    private func destinationRequest(_ item: Item) -> DestinationRequest {
        var grants: [Data] = []
        if let defaults = locationDefaults {
            grants = (defaults.array(forKey: DownloadLocation.pendingDirectoryKey(profileID)) as? [Data]) ?? []
            grants += (defaults.array(forKey: DownloadLocation.directoryKey(profileID)) as? [Data]) ?? []
        }
        return DestinationRequest(id: item.id, operation: item.operation, record: item.record,
            resumeDirectory: Self.resumeDir(for: profileID, in: directory), fallbackGrants: grants,
            inMemoryResumeData: privateResumeData[item.id])
    }

    nonisolated static func inspectDestination(_ request: DestinationRequest) -> DestinationResult {
        let record = request.record
        var result = DestinationResult(request: request, bookmark: record.destinationBookmark)
        guard let saved = record.destination else { return result }
        // Migrate legacy rows on the worker without discarding unavailable grants.
        if result.bookmark == nil, record.destinationBookmarkIsFile != true {
            for grant in request.fallbackGrants {
                guard let lease = DownloadDestinationLease(grant),
                      lease.url.resolvingSymlinksInPath().path == saved.deletingLastPathComponent().resolvingSymlinksInPath().path else { continue }
                result.bookmark = grant; result.lease = lease
                break
            }
        }
        if let bookmark = result.bookmark {
            guard let lease = result.lease ?? DownloadDestinationLease(bookmark) else { result.unavailable = true; return result }
            result.lease = lease
            if record.destinationBookmarkIsFile == true { result.url = lease.url }
            else {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: lease.url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    result.unavailable = true; return result
                }
                result.url = lease.url.appendingPathComponent(saved.lastPathComponent)
            }
        } else if record.destinationBookmarkIsFile != true { result.url = saved }
        else { result.unavailable = true; return result }
        result.readable = result.url.flatMap { validFileSize($0) } != nil
        if record.state == "paused" {
            if let identity = record.partialIdentity, let url = result.url, FileIdentity.at(url) != identity {
                result.resumeIssue = "Cannot resume: the partial file was moved or replaced. Retry starts from the beginning."
            } else {
                let data = request.inMemoryResumeData ?? record.resumeFile.flatMap { name -> Data? in
                    guard URL(fileURLWithPath: name).lastPathComponent == name else { return nil }
                    return try? Data(contentsOf: request.resumeDirectory.appendingPathComponent(name))
                }
                result.resumeData = data
                if let expected = record.resumeChecksum, let data, checksum(data) != expected {
                    result.resumeIssue = "Cannot resume: the saved resume data is damaged. Retry starts from the beginning."
                } else { result.resumeIssue = resumeBlocker(destination: result.url, resumeData: data) }
            }
        }
        return result
    }

    /// Opening/hovering downloads only snapshots row values. Bookmark resolution,
    /// external metadata/readability and paused-blob checks all run on the worker.
    func refreshMissing() {
        guard !invalidated else { return }
        // Offline `check()` deliberately runs without an event loop; keep its existing
        // synchronous fixture behavior. Production and injected latency checks use IO workers.
        if !asynchronousDestinationInspection { refreshMissingForOfflineCheck(); return }
        guard destinationRefresh == nil else { destinationRefreshRequested = true; return }
        destinationRefreshGeneration &+= 1
        let generation = destinationRefreshGeneration
        var requests = items.filter { $0.status == .done || $0.status == .missing || $0.status == .paused }
            .map(destinationRequest)
        let probe = destinationProbe
        destinationRefreshRequested = false
        destinationRefresh = Task {
            while true {
                let batch = requests
                let results = await Task.detached(priority: .utility) { batch.map(probe) }.value
                guard !invalidated, generation == destinationRefreshGeneration else { return }
                var changed = false
                for result in results {
                    guard let item = items.first(where: { $0.id == result.request.id }),
                          destinationRequest(item) == result.request else { continue }
                    if item.url != result.url, let url = result.url { item.url = url; changed = true }
                    if item.destinationBookmark != result.bookmark, let bookmark = result.bookmark {
                        item.destinationBookmark = bookmark; changed = true
                    }
                    item.destinationLease = result.lease
                    let eligibility: Item.ResumeEligibility = result.unavailable ? .pending
                        : result.resumeIssue == nil && result.readable ? .available : .unavailable
                    if item.resumeEligibility != eligibility { item.resumeEligibility = eligibility; changed = true }
                    if item.status == .done || item.status == .missing {
                        let want: Item.Status = result.readable ? .done : .missing
                        if item.status != want {
                            item.status = want
                            item.state = result.readable ? .done : .failed(Self.missingText)
                            changed = true
                        }
                    } else if item.status == .paused {
                        // This check's own words cover the reason before them ("Interrupted —
                        // …"), which comes back when the check clears. That reason is not
                        // saved: after a relaunch it reads "Paused".
                        var shown: String?
                        if case .failed(let old) = item.state { shown = old }
                        let ours = shown.map { $0.hasPrefix("Download folder unavailable") || $0.hasPrefix("Cannot resume") } ?? false
                        var reason: String?
                        if result.unavailable { reason = "Download folder unavailable. Reconnect it to resume." }
                        else if let issue = result.resumeIssue { reason = issue }
                        if reason != nil, !ours { item.reasonBeforeCheck = shown }
                        if reason == nil, ours { reason = item.reasonBeforeCheck ?? "Paused"; item.reasonBeforeCheck = nil }
                        if let reason, item.state != .failed(reason) { item.state = .failed(reason); changed = true }
                    }
                    item.inspectedDestination = destinationRequest(item)
                }
                if changed { save() }
                guard destinationRefreshRequested else { break }
                destinationRefreshRequested = false
                requests = items.filter { $0.status == .done || $0.status == .missing || $0.status == .paused }
                    .map(destinationRequest)
            }
            destinationRefresh = nil
        }
    }

    private func refreshMissingForOfflineCheck() {
        var changed = backfillPendingRows()
        for item in items where item.status == .done || item.status == .missing {
            let there = restoredDestination(item).map { Self.validFileSize($0) != nil } ?? false
            let want: Item.Status = there ? .done : .missing
            if item.status != want {
                item.status = want
                item.state = there ? .done : .failed(Self.missingText)
                changed = true
            }
        }
        if changed { save() }
    }

    /// Durability/test seam: wait for the current inspection; no filesystem work on UI.
    package func waitForDestinationRefresh() async { await destinationRefresh?.value }

    // MARK: Destination policy

    private func item(for d: WKDownload) -> Item? { items.first { $0.download === d } }

    /// Reopen the grant attached to this row, then follow the bookmark if the folder was
    /// moved. A temporarily disconnected volume returns nil without discarding the grant.
    private func restoredDestination(_ item: Item) -> URL? {
        if !sandboxed, item.inspectedDestination == destinationRequest(item) { return item.destinationLease == nil && item.destinationBookmark != nil ? nil : item.url }
        guard let saved = item.url else { return nil }
        guard let bookmark = item.destinationBookmark else {
            return item.destinationBookmarkIsFile == true ? nil : saved
        }
        guard let granted = ScopedPaths.accessBookmark(bookmark, owner: item.scopeOwner) else { return nil }
        if item.destinationBookmarkIsFile == true {
            if item.url != granted { item.url = granted; changed() }
            return granted
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: granted.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let resolved = granted.appendingPathComponent(saved.lastPathComponent)
        if item.url != resolved { item.url = resolved; changed() }
        return resolved
    }

    private var saveAsDownloads: [ObjectIdentifier: String] = [:]
    /// `chrome.downloads.download`'s own: a path under the folder, and who hears of the row.
    private struct ExtensionRequest {
        let path: [String]?, overwrite: Bool, by: (id: String, name: String, url: String)
        package let done: (Result<Item, any Error>) -> Void
    }
    private var extensionRequests: [ObjectIdentifier: ExtensionRequest] = [:]
    private var privateSources: [ObjectIdentifier: WKWebsiteDataStore] = [:]
    private struct Origin { weak var web: WKWebView?; weak var window: NSWindow? }
    private var origins: [ObjectIdentifier: Origin] = [:]

    package func attach(_ download: WKDownload, alwaysAsk: Bool = false, suggestedFilename: String? = nil,
                from webView: WKWebView? = nil, in window: NSWindow? = nil) {
        guard !invalidated else { download.cancel { _ in }; return }
        pendingDownloads[ObjectIdentifier(download)] = download
        if let source = webView ?? download.webView { origins[ObjectIdentifier(download)] = Origin(web: source, window: window ?? source.window) }
        if profileID == Profile.incognito.id {
            privateSources[ObjectIdentifier(download)] = (webView ?? download.webView)?.configuration.websiteDataStore
        }
        if alwaysAsk { saveAsDownloads[ObjectIdentifier(download)] = suggestedFilename ?? "" }
        download.delegate = self
    }

    /// An extension's download, with the profile's cookies, into this list like any other.
    /// `path` is already checked (`ExtensionDownloadsAPI.relativePath`); the row comes back
    /// once WebKit knows where the file goes.
    package func start(_ request: URLRequest, path: [String]?, overwrite: Bool, saveAs: Bool,
               by: (id: String, name: String, url: String), in window: NSWindow?) async throws -> Item {
        guard !invalidated, profileID != Profile.incognito.id else { throw ExtensionHost.Failure("Downloads are unavailable.") }
        let web = profileResumer()
        // The completion form, so the delegate is set in the same turn WebKit hands the
        // download over: with `await`, a tiny data: download could run on without one.
        return try await withCheckedThrowingContinuation { done in
            web.startDownload(using: request) { [self] download in
                // Forgotten (profile deleted) while WebKit started it: attach would cancel it
                // without a delegate, and the extension's promise would never settle.
                guard !invalidated else { download.cancel { _ in }; done.resume(throwing: ExtensionHost.Failure("Downloads are unavailable.")); return }
                extensionRequests[ObjectIdentifier(download)] = ExtensionRequest(path: path, overwrite: overwrite, by: by) { done.resume(with: $0) }
                attach(download, alwaysAsk: saveAs, suggestedFilename: path?.last, from: web, in: window)
            }
        }
    }

    /// Where an extension's `path` lands under `dir`, its folders made: nil when `dir` is
    /// gone or an existing folder on the way leads out of it (a symlink). `overwrite` never
    /// touches the old file now: the download goes beside it and `replaces` names the plain
    /// file it takes the place of once complete (`replace`), so a failed transfer loses
    /// nothing. A path another download is writing is never a target.
    nonisolated static func extensionDestination(_ path: [String], in dir: URL, overwrite: Bool,
                                                 fm: FileManager = .default,
                                                 reserved: [URL] = [],
                                                 rules: [FileAccessDisk.Rule] = FileAccessDisk.defaultRules) -> (file: URL, replaces: String?)? {
        var isFolder: ObjCBool = false
        guard let name = path.last, fm.fileExists(atPath: dir.path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        let folder = path.dropLast().reduce(dir) { $0.appendingPathComponent($1, isDirectory: true) }
        let root = dir.resolvingSymlinksInPath().path
        // A download folder set to home must not let `Library/LaunchAgents/…` through: the
        // folders a site may never write to (File System Access's list) apply below it too.
        // A folder the user chose there themselves still takes downloads. Judged by real
        // paths too, so a link inside the folder (`~/Agents` → `~/Library/LaunchAgents`) is no way in.
        let rootClosed = FileAccessDisk.isClosed(FileAccessDisk.real(dir.path) ?? root, rules: rules)
        func closed(_ path: String) -> Bool { !rootClosed && FileAccessDisk.isClosed(path, rules: rules) }
        guard !closed(([root] + path).joined(separator: "/")) else { return nil }
        func inside(_ url: URL) -> Bool {
            let resolved = url.resolvingSymlinksInPath().path
            return resolved == root || resolved.hasPrefix(root + "/")
        }
        var existing = folder
        while existing.path.count > dir.path.count, !fm.fileExists(atPath: existing.path) { existing.deleteLastPathComponent() }
        guard inside(existing), !closed(FileAccessDisk.real(existing.path) ?? existing.path),
              (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
              inside(folder), !closed((FileAccessDisk.real(folder.path) ?? folder.path) + "/" + name) else { return nil }
        let file = folder.appendingPathComponent(name)
        let unique = uniqueDestination(in: folder, suggested: name, fm: fm, reserved: reserved)
        let plain = (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
        return (unique, overwrite && unique != file && plain && !isReserved(file, reserved) ? name : nil)
    }

    /// `overwrite`'s last step: the finished `file` takes `target`'s place, unless another
    /// download now writes there or it is no longer a plain file. nil leaves `file` as is.
    nonisolated static func replace(_ target: URL, with file: URL, fm: FileManager = .default, reserved: [URL] = []) -> URL? {
        guard !isReserved(target, reserved) else { return nil }
        guard let type = try? fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType else {
            return (try? fm.moveItem(at: file, to: target)) != nil ? target : nil
        }
        guard type == .typeRegular else { return nil }
        do { _ = try fm.replaceItemAt(target, withItemAt: file); return target } catch { return nil }
    }

    /// Where a download the Save panel chose over an existing `chosen` file is written until
    /// it completes: macOS's safe-save folder on that volume (a sandboxed app picked a single
    /// file may not create files beside it), under the chosen name. nil when `chosen` is not
    /// an existing plain file, or another download is writing it.
    nonisolated static func panelReplacement(for chosen: URL, fm: FileManager = .default, reserved: [URL] = []) -> URL? {
        guard !isReserved(chosen, reserved),
              (try? fm.attributesOfItem(atPath: chosen.path)[.type] as? FileAttributeType) == .typeRegular,
              let holder = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                       appropriateFor: chosen, create: true) else { return nil }
        return holder.appendingPathComponent(chosen.lastPathComponent)
    }

    /// A Replace that cannot happen (the chosen file is locked, a folder now, or another
    /// download's): the finished `file` still leaves the temporary folder macOS empties, for
    /// a free name beside `chosen` ("report 2.pdf") or else in `fallback`. Never overwrites.
    /// nil leaves `file` where it is.
    nonisolated static func keepAside(_ file: URL, near chosen: URL, or fallback: URL,
                                      fm: FileManager = .default, reserved: [URL] = []) -> URL? {
        for dir in [chosen.deletingLastPathComponent(), fallback] {
            let free = uniqueDestination(in: dir, suggested: chosen.lastPathComponent, fm: fm, reserved: reserved)
            if (try? fm.moveItem(at: file, to: free)) != nil { return free }
        }
        return nil
    }

    /// Every file a download may still write: chosen ones not yet begun, the partial
    /// files of running and paused rows in any profile, which `pendingDestinations` lets go
    /// of, and the files their Save panel Replace will take the place of.
    var writing: [URL] {
        let live = (items + Self.cache.values.flatMap(\.items)).filter(\.status.isLive)
        return Array(Self.pendingDestinations.values) + live.compactMap(\.url) + live.compactMap(\.replacesFile)
    }

    private nonisolated static func isReserved(_ url: URL, _ reserved: [URL]) -> Bool {
        reserved.map(pathKey).contains(pathKey(url))
    }

    /// One key per file on APFS's default volume, which ignores case and Unicode form:
    /// `Big.iso` is `big.iso`. A case-sensitive volume only gets a cautious extra number.
    nonisolated static func pathKey(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A server filename wins over the anchor's download attribute. Otherwise preserve
    /// that attribute, including its extension, rather than the URL's endpoint name. It is
    /// `unhidden` like the server's name, so a page's suggestion is never a hidden file.
    nonisolated static func saveAsFilename(anchor: String?, server: String, disposition: String?) -> String {
        let server = filenameWithoutBidiControls(server)
        if disposition?.range(of: #"(?:^|;)\s*filename\*?\s*="#,
                              options: [.regularExpression, .caseInsensitive]) != nil { return server }
        guard let anchor else { return server }
        let safe = unhidden(anchor)
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
        return safe.isEmpty ? server : safe
    }

    /// A site never names a hidden file (`.zshrc`, `.git`) in a download folder that may be
    /// home or a project: leading dots go, as in Chrome's generated names, after the bidi
    /// controls that could stand in front of one (`"\u{200E}.zshrc"`).
    nonisolated static func unhidden(_ name: String) -> String {
        String(filenameWithoutBidiControls(name).drop { $0 == "." })
    }

    /// Unicode Bidi_Control characters can disguise a file's extension. Strip them from
    /// new suggestions and history labels, leaving existing destination URLs untouched.
    package nonisolated static func filenameWithoutBidiControls(_ name: String) -> String {
        let controls = CharacterSet(charactersIn: "\u{061C}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")
        return name.components(separatedBy: controls).joined()
    }

    /// Never overwrite: "report.pdf", then "report 2.pdf". Unchanged behaviour, just lifted
    /// out of the delegate so `check()` can prove it against a temp directory instead of
    /// the user's real ~/Downloads.
    package nonisolated static func uniqueDestination(in dir: URL, suggested: String,
                                              fm: FileManager = .default, reserved: [URL] = []) -> URL {
        let safe = filenameWithoutBidiControls(suggested).replacingOccurrences(of: "/", with: ":")
        var target = dir.appendingPathComponent(safe.isEmpty ? "download" : safe)
        let ext = target.pathExtension
        let stem = target.deletingPathExtension().lastPathComponent
        let occupied = Set(reserved.map(pathKey))
        var n = 2
        while fm.fileExists(atPath: target.path) || occupied.contains(pathKey(target)) {
            target = dir.appendingPathComponent("\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return target
    }

    /// WKDownload can only allow or cancel a redirect, so reject a cleartext target that
    /// would need upgrading. Local hosts and this profile's explicit exceptions still work.
    package func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  decisionHandler: @escaping @MainActor (WKDownload.RedirectPolicy) -> Void) {
        guard acceptsRetryOrigin(download), let url = request.url else { decisionHandler(.cancel); return }
        let policy = Self.redirectPolicy(for: url, profileID: profileID)
        if policy == .allow, let item = item(for: download) { item.transfer = url; save() }
        decisionHandler(policy)
    }

    static func redirectPolicy(for url: URL, profileID: UUID) -> WKDownload.RedirectPolicy {
        HTTPSOnly.enabled && HTTPSOnly.upgrade(url, profileID: profileID) != nil ? .cancel : .allow
    }

    /// Straight to the profile's download folder, never overwriting — unless the profile
    /// asks to be asked, in which case a save panel decides and cancelling it cancels the
    /// download rather than leaving a row that never starts.
    package func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        let pending = pendingDownloads[ObjectIdentifier(download)]
        let asked = extensionRequests.removeValue(forKey: ObjectIdentifier(download))
        var started: Item?
        defer { asked?.done(started.map { .success($0) } ?? .failure(ExtensionHost.Failure("Download canceled."))) }
        guard acceptsRetryOrigin(download),
              pending != nil || resuming[ObjectIdentifier(download)] != nil else {
            completionHandler(nil)
            return
        }
        // A resumed transfer must land back on its own partial file. Uniquifying here would
        // hand WebKit an empty "report 2.pdf" and restart from zero — exactly the silent
        // failure the brief forbids.
        if let entry = resuming.removeValue(forKey: ObjectIdentifier(download)) {
            guard items.contains(where: { $0 === entry }), entry.download === download,
                  entry.status.isLive else { completionHandler(nil); return }
            save()
            completionHandler(entry.url)
            return
        }
        let privateStore = privateSources.removeValue(forKey: ObjectIdentifier(download))
        let origin = origins.removeValue(forKey: ObjectIdentifier(download))
        var target = Self.uniqueDestination(in: destinationDirectory, suggested: Self.unhidden(suggestedFilename),
                                            reserved: Array(Self.pendingDestinations.values))
        let anchorFilename = saveAsDownloads.removeValue(forKey: ObjectIdentifier(download))
        let chosenByPanel = anchorFilename != nil || DownloadLocation.askEveryTime(for: profileID)
        var replaces: String?
        var replacesFile: URL?
        if chosenByPanel {
            let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
            let name = asked?.path?.last ?? Self.saveAsFilename(anchor: anchorFilename, server: Self.unhidden(suggestedFilename), disposition: disposition)
            guard let chosen = askWhereToSave(suggested: name,
                                              in: destinationDirectory) else {
                completionHandler(nil)      // cancelled: no file, and no row either
                return
            }
            target = chosen
            // WebKit never writes over an existing file. Replace is honoured once the
            // transfer completes, so a failed one leaves the old file as it was.
            if let stand = Self.panelReplacement(for: chosen, reserved: writing) {
                target = stand
                replacesFile = chosen
            }
        } else if let asked, let path = asked.path {
            if let chosen = Self.extensionDestination(path, in: destinationDirectory, overwrite: asked.overwrite,
                                                      reserved: writing) {
                target = chosen.file
                replaces = chosen.replaces
            } else if FileManager.default.fileExists(atPath: destinationDirectory.path) {
                completionHandler(nil)      // a path out of the folder
                return
            }   // A missing folder: the check below says so on the row.
        }
        guard acceptsRetryOrigin(download), pendingDownloads[ObjectIdentifier(download)] != nil else {
            completionHandler(nil)
            return
        }
        pendingDownloads.removeValue(forKey: ObjectIdentifier(download))
        let entry = Item(download, name: target.lastPathComponent)
        entry.url = target
        entry.destinationBookmarkIsFile = chosenByPanel ? true : nil
        entry.destinationBookmark = DownloadLocation.bookmark(for: target, profileID: profileID,
                                                             selectedFile: chosenByPanel)
        entry.source = download.originalRequest?.url ?? response.url
        entry.transfer = response.url
        // A data: URL is the whole file, often a blob the page or extension read; the row and
        // downloads.json keep no copy of it.
        if entry.source?.scheme?.lowercased() == "data" { entry.source = nil }
        if entry.transfer?.scheme?.lowercased() == "data" { entry.transfer = nil }
        if let asked {
            entry.byExtension = asked.by
            entry.replaces = replaces
            entry.namedByExtension = asked.path != nil
        }
        entry.replacesFile = replacesFile
        entry.sourceMethod = download.originalRequest?.httpMethod
        entry.sourceWeb = origin?.web ?? download.webView
        if profileID == Profile.incognito.id {
            entry.privateStore = privateStore ?? download.webView?.configuration.websiteDataStore
        }
        entry.total = response.expectedContentLength > 0 ? response.expectedContentLength : 0
        entry.onProgress = { [weak self, weak entry] in
            if let entry {
                self?.captureFileGrant(entry)
                self?.capturePartialIdentity(entry)
            }
            self?.throttledSave()
        }
        items.insert(entry, at: 0)
        Self.pendingDestinations[entry.scopeOwner] = target
        save()
        started = entry
        // Some WebKit versions do not promptly report an unwritable destination.
        // Check automatic folders only: Save panels grant the selected file, not its parent.
        if !chosenByPanel {
            let parent = target.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, FileManager.default.isWritableFile(atPath: parent.path) else {
                entry.unwatch()
                finish(entry, error: "The download folder is missing or not writable. Choose an available folder", resumeData: nil)
                completionHandler(nil)
                return
            }
        }
        completionHandler(target)
        if let window = origin?.window {
            NotificationCenter.default.post(name: DownloadFeedback.started,
                object: DownloadFeedback.Start(name: entry.name, profileID: profileID, window: window))
        }
    }

    /// The save panel, run where WebKit is waiting for an answer. Modal on purpose: the
    /// delegate's completion handler is the download, and there is nothing useful to do
    /// with the window until the user has said where the file goes.
    private func askWhereToSave(suggested: String, in directory: URL) -> URL? {
        let panel = NSSavePanel()
        let suggested = Self.filenameWithoutBidiControls(suggested)
        panel.nameFieldStringValue = suggested.isEmpty ? "download" : suggested
        panel.directoryURL = directory
        panel.canCreateDirectories = true
        panel.message = "Where should this download be saved?"
        return panel.runModal() == .OK ? panel.url : nil
    }

    package func downloadDidFinish(_ download: WKDownload) {
        resuming.removeValue(forKey: ObjectIdentifier(download))
        retryOrigins.removeValue(forKey: ObjectIdentifier(download))?.item.retryPending = false
        guard let i = item(for: download) else { return }
        Self.pendingDestinations[i.scopeOwner] = nil
        captureFileGrant(i)
        guard var destination = restoredDestination(i),
              let size = Self.validFileSize(destination, expected: i.total > 0 ? i.total : nil) else {
            i.unwatch()
            finish(i, error: "The downloaded file is unavailable or unreadable. Retry the download.", resumeData: nil)
            return
        }
        if let name = i.replaces {
            i.replaces = nil
            if let replaced = Self.replace(destination.deletingLastPathComponent().appendingPathComponent(name), with: destination,
                                           reserved: writing) {
                destination = replaced
                i.url = replaced
                i.name = Self.filenameWithoutBidiControls(name)
            }
        }
        if let chosen = i.replacesFile {
            i.replacesFile = nil
            let holder = destination.deletingLastPathComponent()
            let reserved = writing
            if let placed = Self.replace(chosen, with: destination, reserved: reserved)
                ?? Self.keepAside(destination, near: chosen, or: destinationDirectory, reserved: reserved) {
                destination = placed
                i.url = placed
                i.name = Self.filenameWithoutBidiControls(placed.lastPathComponent)
                i.destinationBookmark = ScopedPaths.bookmarkForLater(placed) ?? i.destinationBookmark
            }
            _ = rmdir(holder.path)      // the stand-in folder, only once empty
        }
        Self.quarantine(destination, source: i.source, page: i.sourceWeb?.url,
                        isPrivate: profileID == Profile.incognito.id)
        if !i.namedByExtension, i.destinationBookmarkIsFile != true { TidyHooks.tidyDownload(download, self) }     // before unwatch() nils out item.download
        i.unwatch()
        i.state = .done
        i.status = .done
        i.fraction = 1
        // The file on disk is the only byte count that cannot be wrong.
        i.received = size
        i.total = size
        i.completed = .now
        i.partialIdentity = nil
        deleteResume(i)
        save()
        InteractionSounds.play(.complete)
    }

    /// Explicit rather than trusting WKDownload's defaults: Gatekeeper and "downloaded from"
    /// need the agent, type and (outside private windows) where the file came from.
    @discardableResult
    package nonisolated static func quarantine(_ file: URL, source: URL?, page: URL?, isPrivate: Bool) -> Bool {
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Vane",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        if let id = Bundle.main.bundleIdentifier { properties[kLSQuarantineAgentBundleIdentifierKey as String] = id }
        func web(_ url: URL?) -> URL? { ["http", "https"].contains(url?.scheme?.lowercased() ?? "") ? url : nil }
        if !isPrivate {
            if let source = web(source) { properties[kLSQuarantineDataURLKey as String] = source }
            if let page = web(page) { properties[kLSQuarantineOriginURLKey as String] = page }
        }
        do { try (file as NSURL).setResourceValue(properties, forKey: .quarantinePropertiesKey); return true }
        catch { NSLog("[vane] could not quarantine download: error %ld", (error as NSError).code); return false } // the description names the file
    }

    package func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        pendingDownloads.removeValue(forKey: ObjectIdentifier(download))
        saveAsDownloads.removeValue(forKey: ObjectIdentifier(download))
        privateSources.removeValue(forKey: ObjectIdentifier(download))
        origins.removeValue(forKey: ObjectIdentifier(download))
        resuming.removeValue(forKey: ObjectIdentifier(download))
        retryOrigins.removeValue(forKey: ObjectIdentifier(download))?.item.retryPending = false
        extensionRequests.removeValue(forKey: ObjectIdentifier(download))?.done(.failure(error))
        guard let i = item(for: download) else { return }
        i.unwatch()
        finish(i, error: error.localizedDescription, resumeData: resumeData)
    }

    /// One place decides what an interrupted transfer becomes: resumable if WebKit handed
    /// back resume data, dead otherwise.
    private func finish(_ i: Item, error: String, resumeData: Data?) {
        Self.pendingDestinations[i.scopeOwner] = nil
        captureFileGrant(i)
        if let data = resumeData, !data.isEmpty, writeResume(data, for: i) {
            i.status = .paused
            i.state = .failed(i.pausedByUser ? "Paused" : "Interrupted — \(error). Resume available.")
        } else {
            deleteResume(i)
            i.status = .failed
            removePartial(i)
            i.state = .failed(resumeData?.isEmpty == false
                              ? "Could not save resume data. Retry starts from the beginning."
                              : i.pausedByUser
                                ? "WebKit did not provide resume data. Retry starts from the beginning."
                                : "\(error). Retry starts from the beginning.")
        }
        i.pausedByUser = false
        save()
        if !sandboxed { refreshMissing() }
    }

    /// A Save panel may authorize a new path before the file exists. Capture its file
    /// bookmark as soon as WebKit creates it, including before a paused transfer is saved.
    private func captureFileGrant(_ item: Item) {
        guard item.destinationBookmarkIsFile == true, item.destinationBookmark == nil,
              let url = item.url, FileManager.default.fileExists(atPath: url.path) else { return }
        item.destinationBookmark = ScopedPaths.bookmarkForLater(url)
        if item.destinationBookmark != nil { identityPending = true }
    }

    private func capturePartialIdentity(_ item: Item) {
        // A chosen path (including progress.fileURL) precedes WebKit's exclusive file
        // creation. Wait for written bytes; polling an empty path can adopt a user file
        // that WebKit subsequently rejects. Preserve unverified zero-byte destinations.
        guard item.partialIdentity == nil, item.received > 0, let url = item.url else { return }
        item.partialIdentity = FileIdentity.at(url)
        if item.partialIdentity != nil { Self.pendingDestinations[item.scopeOwner] = nil; identityPending = true }
    }

    private func removePartial(_ item: Item) {
        // A Replace's stand-in folder goes with its partial file; rmdir leaves a full one.
        defer { if item.replacesFile != nil, let url = item.url { _ = rmdir(url.deletingLastPathComponent().path) } }
        guard let identity = item.partialIdentity, let url = restoredDestination(item),
              FileIdentity.at(url) == identity else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private struct RetryOrigin {
        let item: Item
        let operation: UUID
    }
    private var retryOrigins: [ObjectIdentifier: RetryOrigin] = [:]

    private func acceptsRetryOrigin(_ download: WKDownload) -> Bool {
        guard !invalidated else { return false }
        guard let origin = retryOrigins[ObjectIdentifier(download)] else { return true }
        return origin.item.retryPending && origin.item.operation == origin.operation
            && items.contains(where: { $0 === origin.item })
    }

    func canRetry(_ item: Item) -> Bool {
        guard !invalidated, items.contains(where: { $0 === item }), !item.retryPending, !item.resumePending,
              item.download == nil, item.completed == nil,
              item.status == .failed || (item.status == .paused && resumeEligibility(for: item) == .unavailable),
              let source = item.source, ["http", "https"].contains(source.scheme?.lowercased() ?? ""),
              item.sourceMethod == "GET",
              profileID != Profile.incognito.id || item.sourceWeb != nil else { return false }
        return true
    }

    /// Retry is a new WebKit request and a new row. It uses today's folder choice (or a
    /// new Save panel for a file-specific grant), and never hands WebKit an existing file.
    @discardableResult
    func retry(_ item: Item) -> Bool {
        guard canRetry(item), let source = item.source else { return false }
        item.operation = UUID()
        let operation = item.operation
        #if DEBUG
        let itemID = item.id
        #endif
        item.retryPending = true
        deleteResume(item)
        removePartial(item)
        resumeWebView(for: item).startDownload(using: HTTPSOnly.downloadRequest(source, profileID: profileID)) { [weak self, weak item] download in
            #if DEBUG
            let identity = NativeCallbackIdentity(kind: .retry, itemID: itemID, operation: operation)
            #endif
            let deliver: @MainActor () -> Void = { [weak self, weak item] in
                guard let self, let item, !self.invalidated, item.retryPending,
                      item.operation == operation, self.items.contains(where: { $0 === item }) else {
                    download.cancel { _ in
                        #if DEBUG
                        self?.nativeCallbackObserver?(identity, .cancelled)
                        #endif
                    }
                    return
                }
                self.retryOrigins[ObjectIdentifier(download)] = RetryOrigin(item: item, operation: operation)
                self.attach(download, alwaysAsk: item.destinationBookmarkIsFile == true,
                            suggestedFilename: item.name, from: self.resumeWebView(for: item))
            }
            #if DEBUG
            self?.nativeCallbackObserver?(identity, .arrived)
            if let gate = self?.nativeCallbackGate { gate(identity, deliver); return }
            #endif
            deliver()
        }
        return true
    }

    // MARK: Pause and resume

    /// Items awaiting their `decideDestinationUsing` callback after a resume, keyed by the
    /// fresh WKDownload WebKit handed back.
    private var resuming: [ObjectIdentifier: Item] = [:]

    package func pause(_ item: Item) {
        guard items.contains(where: { $0 === item }), item.status == .running else { return }
        if item.resumePending {
            item.pausedByUser = true
            item.status = .paused
            item.state = .failed("Pausing…")
            save()
            return
        }
        guard let d = item.download else { return }
        item.operation = UUID()
        let operation = item.operation
        item.pausedByUser = true
        item.status = .paused
        item.state = .failed("Pausing…")
        d.cancel { [weak self] data in
            guard let self, item.operation == operation,
                  self.items.contains(where: { $0 === item }), item.download === d else { return }
            self.resuming.removeValue(forKey: ObjectIdentifier(d))
            self.retryOrigins.removeValue(forKey: ObjectIdentifier(d))?.item.retryPending = false
            d.delegate = nil
            item.unwatch()
            self.finish(item, error: "Paused", resumeData: data)
        }
    }

    /// Anything the user could still finish: paused, or interrupted with a blob on disk.
    package func canResume(_ item: Item) -> Bool {
        !invalidated && items.contains(where: { $0 === item }) && item.status == .paused
            && item.download == nil && !item.resumePending && resumeEligibility(for: item) == .available
    }

    /// A pending/reconnect inspection is not proof that a paused transfer cannot resume.
    /// Only a matching, completed negative result can authorize destructive Retry.
    private func resumeEligibility(for item: Item) -> Item.ResumeEligibility {
        if asynchronousDestinationInspection {
            guard item.inspectedDestination == destinationRequest(item) else { return .pending }
            return item.resumeEligibility
        }
        return resumeProblem(item) == nil ? .available : .unavailable
    }

    private func resumeProblem(_ item: Item) -> String? {
        if let identity = item.partialIdentity, let destination = restoredDestination(item),
           FileIdentity.at(destination) != identity {
            return "Cannot resume: the partial file was moved or replaced. Retry starts from the beginning."
        }
        let data = readResume(item)
        if let expected = item.resumeChecksum, let data,
           Self.checksum(data) != expected {
            return "Cannot resume: the saved resume data is damaged. Retry starts from the beginning."
        }
        return Self.resumeBlocker(destination: restoredDestination(item), resumeData: data)
    }

    nonisolated private static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Why a resume cannot work, or nil if it can. Pure — the record plus the filesystem,
    /// no network — so `check()` can prove the staleness rules offline.
    ///
    /// Reject damaged binary property lists without decoding private WebKit fields.
    /// A structurally intact blob is still only an attempt; WebKit decides whether the
    /// server and its own partial-response bookkeeping support continuation.
    nonisolated static func resumeBlocker(destination: URL?, resumeData: Data?,
                                          fm: FileManager = .default) -> String? {
        guard let data = resumeData, !data.isEmpty else {
            return "Cannot resume: the server did not offer a way to continue this download."
        }
        guard data.count > 8, data.prefix(8) == Data("bplist00".utf8),
              (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] else {
            return "Cannot resume: the saved resume data is damaged."
        }
        guard let destination else { return "Cannot resume: this download has no destination." }
        guard (try? fm.attributesOfItem(atPath: destination.path)[.type]) as? FileAttributeType == .typeRegular,
              fm.isReadableFile(atPath: destination.path) else {
            return "Cannot resume: the partial file was moved or deleted."
        }
        return nil
    }

    /// Restarts a paused or interrupted transfer. Returns false — and says why on the row —
    /// when it cannot, rather than starting over from zero.
    @discardableResult
    package func resume(_ item: Item) -> Bool {
        guard !invalidated, items.contains(where: { $0 === item }), item.status == .paused,
              item.download == nil, !item.resumePending else { return false }
        if asynchronousDestinationInspection {
            item.resumePending = true
            item.operation = UUID()
            let request = destinationRequest(item)
            item.destinationResumeOperation = request.operation
            let probe = destinationProbe
            Task {
                let result = await Task.detached(priority: .utility) { probe(request) }.value
                guard !invalidated, items.contains(where: { $0 === item }),
                      item.resumePending, destinationRequest(item) == request else {
                    if item.destinationResumeOperation == request.operation {
                        item.destinationResumeOperation = nil
                        item.resumePending = false
                    }
                    return
                }
                item.destinationResumeOperation = nil
                item.resumePending = false
                if result.unavailable {
                    item.state = .failed("Download folder unavailable. Reconnect it to resume.")
                    save()
                    return
                }
                guard result.resumeIssue == nil, let data = result.resumeData else {
                    deleteResume(item)
                    item.status = .failed
                    item.state = .failed(result.resumeIssue ?? "Cannot resume: saved resume data is unavailable.")
                    save()
                    return
                }
                if let url = result.url { item.url = url }
                if let bookmark = result.bookmark { item.destinationBookmark = bookmark }
                item.destinationLease = result.lease
                startResume(item, data: data, operation: request.operation)
            }
            return true
        }
        if item.destinationBookmark != nil && restoredDestination(item) == nil {
            item.status = .paused
            item.state = .failed("Download folder unavailable. Reconnect it to resume.")
            save()
            return false
        }
        let data = readResume(item)
        if let why = resumeProblem(item) {
            deleteResume(item)
            item.status = .failed
            item.state = .failed(why)
            save()
            return false
        }
        item.operation = UUID()
        startResume(item, data: data!, operation: item.operation)
        return true
    }

    /// Resume data replays the transfer's last request (after any redirect) without
    /// navigation or redirect policy, so both it and the original source must pass.
    static func resumeBlocked(source: URL?, transfer: URL?, profileID: UUID) -> Bool {
        [source, transfer].compactMap { $0 }.contains { HTTPSOnly.blocksDownload($0, profileID: profileID) }
    }

    private func startResume(_ item: Item, data: Data, operation: UUID) {
        if Self.resumeBlocked(source: item.source, transfer: item.transfer, profileID: profileID) {
            item.status = .failed
            item.state = .failed("HTTPS-Only blocks resuming this download over HTTP. Download it again.")
            save()
            return
        }
        item.status = .running
        item.state = .running
        item.pausedByUser = false
        save()
        item.resumePending = true
        resumeWebView(for: item).resumeDownload(fromResumeData: data) { [weak self] d in
            #if DEBUG
            let identity = NativeCallbackIdentity(kind: .resume, itemID: item.id, operation: operation)
            #endif
            let deliver: @MainActor () -> Void = { [weak self] in
                item.resumePending = false
                guard let self, item.operation == operation, item.status.isLive,
                      self.items.contains(where: { $0 === item }) else {
                    d.cancel { [weak self] _ in
                        self?.removePartial(item)
                        #if DEBUG
                        self?.nativeCallbackObserver?(identity, .cancelled)
                        #endif
                    }
                    return
                }
                self.resuming[ObjectIdentifier(d)] = item
                item.watch(d)
                d.delegate = self
                if item.pausedByUser {
                    item.status = .running
                    self.pause(item)
                }
            }
            #if DEBUG
            self?.nativeCallbackObserver?(identity, .arrived)
            if let gate = self?.nativeCallbackGate { gate(identity, deliver); return }
            #endif
            deliver()
        }
    }

    /// Quit is the common interruption, and `cancel` hands back its resume data
    /// asynchronously — after the process would already be gone. So spin the main runloop
    /// for up to two seconds. Ugly, and the only difference between a resumable download
    /// and a dead one on ⌘Q.
    func pauseAll() {
        let pending = items.filter { $0.status == .running || ($0.pausedByUser && $0.status == .paused) }
        guard !pending.isEmpty else { return }
        for i in pending where i.status == .running { pause(i) }
        let deadline = Date.now.addingTimeInterval(2)
        while Date.now < deadline && pending.contains(where: { ($0.download != nil || $0.resumePending) && $0.pausedByUser }) {
            RunLoop.current.run(mode: .default, before: Date.now.addingTimeInterval(0.05))
        }
        save()
    }

    /// A private WKWebView purely to own `resumeDownload`. It is not displayed; the
    /// profile's data store is what carries the cookies the range request needs.
    private func resumeWebView(for item: Item) -> WKWebView {
        if let source = item.sourceWeb { return source }
        guard profileID == Profile.incognito.id, let store = item.privateStore else { return profileResumer() }
        if let web = item.privateResumer { return web }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let web = WKWebView(frame: .zero, configuration: configuration)
        item.privateResumer = web
        return web
    }

    private var resumer: WKWebView?
    private func profileResumer() -> WKWebView {
        if let resumer { return resumer }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = ProfileManager.dataStore(for: profileID)
        let web = WKWebView(frame: .zero, configuration: cfg)
        resumer = web
        return web
    }

    private func resumeURL(_ item: Item) -> URL {
        Self.resumeDir(for: profileID, in: directory)
            .appendingPathComponent("\(item.id.uuidString).resume")
    }

    @discardableResult
    private func writeResume(_ data: Data, for item: Item) -> Bool {
        if profileID == Profile.incognito.id {
            privateResumeData[item.id] = data
            item.resumeFile = "\(item.id.uuidString).resume"
            item.resumeChecksum = Self.checksum(data)
            return true
        }
        let dir = Self.resumeDir(for: profileID, in: directory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard (try? data.write(to: resumeURL(item), options: .atomic)) != nil else { return false }
        item.resumeFile = resumeURL(item).lastPathComponent
        item.resumeChecksum = Self.checksum(data)
        return true
    }

    private func readResume(_ item: Item) -> Data? {
        if profileID == Profile.incognito.id { return privateResumeData[item.id] }
        return item.resumeFile == nil ? nil : try? Data(contentsOf: resumeURL(item))
    }

    private func deleteResume(_ item: Item) {
        if profileID == Profile.incognito.id { privateResumeData[item.id] = nil }
        else { try? FileManager.default.removeItem(at: resumeURL(item)) }
        item.resumeFile = nil
        item.resumeChecksum = nil
    }

    // MARK: Cancel

    /// Stop a transfer for good and take the half-written file with it. Distinct from
    /// `pause`, which keeps both the partial file and the resume data on purpose.
    package func cancel(_ item: Item) {
        guard items.contains(where: { $0 === item }), item.status.isLive || item.retryPending else { return }
        item.operation = UUID()
        if item.destinationResumeOperation != nil {
            item.destinationResumeOperation = nil
            item.resumePending = false
        }
        item.pausedByUser = false
        item.retryPending = false
        for (key, _) in retryOrigins.filter({ $0.value.item === item }) {
            retryOrigins[key] = nil
            if let pending = pendingDownloads.removeValue(forKey: key) {
                saveAsDownloads[key] = nil
                privateSources[key] = nil
                origins[key] = nil
                pending.delegate = nil
                pending.cancel { _ in }
            } else if let child = items.first(where: { $0.download.map(ObjectIdentifier.init) == key }) {
                cancel(child)
            }
        }
        if let d = item.download {
            resuming.removeValue(forKey: ObjectIdentifier(d))
            retryOrigins.removeValue(forKey: ObjectIdentifier(d))?.item.retryPending = false
            d.delegate = nil
            d.cancel { [self] _ in
                removePartial(item)
                Self.pendingDestinations[item.scopeOwner] = nil
                if !items.contains(where: { $0 === item }) {
                    ScopedPaths.releaseBookmark(owner: item.scopeOwner)
                    item.destinationLease = nil
                }
            }
            item.unwatch()
        }
        deleteResume(item)
        if !item.resumePending { removePartial(item) }
        item.status = .failed
        item.state = .failed(Self.cancelledText)
        item.bytesPerSecond = 0
        save()
    }

    package static let cancelledText = "Cancelled"

    /// Takes a row out of the list. The file on disk is left alone: the Library is a list
    /// of what happened, and forgetting an entry is not the same as deleting a download.
    package func forget(_ item: Item) {
        guard items.contains(where: { $0 === item }) else { return }
        if item.status.isLive || item.retryPending { cancel(item) }
        item.operation = UUID()
        deleteResume(item)
        ScopedPaths.releaseBookmark(owner: item.scopeOwner)
        item.destinationLease = nil
        items.removeAll { $0 === item }
        save()
    }

    // MARK: Finder

    private func markMissing(_ item: Item) {
        item.status = .missing
        item.state = .failed(Self.missingText)
        save()
    }

    /// Clicking a finished download opens it, the way it does in Arc's Library.
    package func open(_ item: Item) {
        if asynchronousDestinationInspection { inspectForFileAction(item, reveal: false); return }
        guard let url = restoredDestination(item),
              FileManager.default.fileExists(atPath: url.path) else {
            markMissing(item)
            return
        }
        NSWorkspace.shared.open(url)
    }

    package func reveal(_ item: Item) {
        if asynchronousDestinationInspection { inspectForFileAction(item, reveal: true); return }
        // The row may have been finished weeks ago; do not open Finder onto nothing.
        guard let url = restoredDestination(item),
              FileManager.default.fileExists(atPath: url.path) else {
            markMissing(item)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func inspectForFileAction(_ item: Item, reveal: Bool) {
        guard !invalidated, items.contains(where: { $0 === item }) else { return }
        let request = destinationRequest(item)
        let probe = destinationProbe
        Task {
            let result = await Task.detached(priority: .utility) { probe(request) }.value
            guard !invalidated, items.contains(where: { $0 === item }),
                  destinationRequest(item) == request else { return }
            guard result.readable, let url = result.url else { markMissing(item); return }
            item.url = url
            if let bookmark = result.bookmark { item.destinationBookmark = bookmark }
            item.destinationLease = result.lease
            item.inspectedDestination = destinationRequest(item)
            save()
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { NSWorkspace.shared.open(url) }
        }
    }

    // MARK: Words

    /// A byte count as a person reads it. Decimal units, because that is what the Finder,
    /// every browser and every server's Content-Length agree on.
    ///
    /// Pure and locale-free on purpose: `ByteCountFormatter` is neither, and a row that
    /// reads differently on a French machine is a row that cannot be asserted.
    nonisolated static func byteText(_ bytes: Int64) -> String {
        guard bytes >= 1000 else { return bytes == 1 ? "1 byte" : "\(max(0, bytes)) bytes" }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes) / 1000, unit = 0
        while value >= 1000, unit < units.count - 1 { value /= 1000; unit += 1 }
        // One decimal while the number is small enough for it to mean something.
        return value < 10 ? String(format: "%.1f %@", value, units[unit])
                          : String(format: "%.0f %@", value, units[unit])
    }

    /// "1.5 MB of 3.0 MB" while it runs, "3.0 MB" when it is done or the server never said
    /// how big the file was.
    nonisolated static func sizeText(received: Int64, total: Int64, done: Bool = false) -> String {
        guard !done else { return byteText(total > 0 ? total : received) }
        guard total > received else { return byteText(received) }
        return "\(byteText(received)) of \(byteText(total))"
    }

    /// How long the rest of the file will take, or nil when that cannot be known yet — an
    /// unknown size, a stalled transfer, or a rate we have not sampled twice.
    nonisolated static func secondsRemaining(received: Int64, total: Int64,
                                             bytesPerSecond: Double) -> Double? {
        guard total > received, bytesPerSecond > 0 else { return nil }
        return Double(total - received) / bytesPerSecond
    }

    /// The ETA in words, and coarser the further out it is: a download that says "37
    /// seconds left" is claiming a precision it does not have, and one that says "1 minute"
    /// while it means 61 seconds is claiming worse.
    nonisolated static func etaText(seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "" }
        // A finite estimate can still exceed Int (for example a huge Content-Length at
        // a very low rate). Bound the display range before converting to an integer.
        let limit = 999.0 * 3600
        let whole = Int(min(seconds.rounded(), limit))
        if seconds > limit { return "More than 999 hours left" }
        if whole < 2 { return "About a second left" }
        if whole < 60 { return "\(whole) seconds left" }
        if whole < 90 { return "About a minute left" }
        if whole < 3600 { return "\(Int((Double(whole) / 60).rounded())) minutes left" }
        let hours = Int((Double(whole) / 3600).rounded())
        return hours <= 1 ? "About an hour left" : "\(hours) hours left"
    }

    /// A new rate sample folded into the running one. A third of the new reading, so a
    /// stalled packet does not throw the ETA and a real slowdown still gets through.
    nonisolated static func smoothed(previous: Double, bytes: Int64, over seconds: Double,
                                     weight: Double = 0.3) -> Double {
        guard seconds > 0, bytes >= 0 else { return previous }
        let sample = Double(bytes) / seconds
        return previous <= 0 ? sample : previous * (1 - weight) + sample * weight
    }

    // MARK: Offline check

    /// Everything here runs against throwaway temp directories: never the real
    /// Application Support folder, never ~/Downloads, never the network.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vane-downloads-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // --- Unique filename policy (pre-existing behaviour, must not regress) ---
        let dl = root.appendingPathComponent("dl", isDirectory: true)
        try? fm.createDirectory(at: dl, withIntermediateDirectories: true)
        assert("a free name is used as-is",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report.pdf")
        try? Data("a".utf8).write(to: dl.appendingPathComponent("report.pdf"))
        assert("report.pdf becomes report 2.pdf",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report 2.pdf")
        try? Data("b".utf8).write(to: dl.appendingPathComponent("report 2.pdf"))
        assert("...and then report 3.pdf",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report 3.pdf")
        try? Data("c".utf8).write(to: dl.appendingPathComponent("notes"))
        assert("an extensionless name still uniquifies",
               uniqueDestination(in: dl, suggested: "notes").lastPathComponent == "notes 2")
        assert("a slash in the suggested name cannot escape the directory",
               uniqueDestination(in: dl, suggested: "a/b.txt").deletingLastPathComponent().path == dl.path)
        assert("an empty suggested name falls back to 'download'",
               uniqueDestination(in: dl, suggested: "").lastPathComponent == "download")

        // --- Save panel Replace: written aside, swapped in only once complete ---
        let old = dl.appendingPathComponent("report.pdf")
        assert("a Save panel on a missing file needs no stand-in",
               panelReplacement(for: dl.appendingPathComponent("fresh.pdf")) == nil)
        if let stand = panelReplacement(for: old) {
            // A live Replace row, restored as after a relaunch: its chosen file stays reserved.
            let replaceRoot = root.appendingPathComponent("replace", isDirectory: true)
            try? fm.createDirectory(at: replaceRoot, withIntermediateDirectories: true)
            var row = Record(name: "report.pdf", destination: stand, state: "running")
            row.replacesFile = old
            let replacing = Downloads(profileID: ProfileManager.defaultID, directory: replaceRoot, sandboxed: true)
            replacing.add(row)
            assert("a Replace's chosen file is saved with its row",
                   Downloads(profileID: ProfileManager.defaultID, directory: replaceRoot, sandboxed: true)
                       .items.first?.replacesFile == old)
            let reserved = replacing.writing
            assert("a Save panel on a file another download replaces gets no stand-in",
                   panelReplacement(for: old, reserved: reserved) == nil)
            assert("an extension's overwrite of a file another download replaces takes a free name",
                   extensionDestination(["report.pdf"], in: dl, overwrite: true, reserved: reserved)
                       .map { $0.file.lastPathComponent != "report.pdf" && $0.replaces == nil } == true)
            assert("Replace writes to a free stand-in under the chosen name",
                   stand != old && stand.lastPathComponent == "report.pdf" && !fm.fileExists(atPath: stand.path))
            assert("until the download completes the old file is untouched",
                   (try? Data(contentsOf: old)) == Data("a".utf8))
            try? Data("new".utf8).write(to: stand)
            assert("a completed download takes the chosen file's place",
                   replace(old, with: stand) == old && (try? Data(contentsOf: old)) == Data("new".utf8))
            try? fm.removeItem(at: stand.deletingLastPathComponent())
            // A swap that cannot happen: the chosen file became a folder meanwhile.
            let gone = dl.appendingPathComponent("swapped.pdf")
            try? Data("x".utf8).write(to: gone)
            if let aside = panelReplacement(for: gone) {
                try? fm.removeItem(at: gone)
                try? fm.createDirectory(at: gone, withIntermediateDirectories: true)
                try? Data("new".utf8).write(to: aside)
                let kept = replace(gone, with: aside) == nil
                    ? keepAside(aside, near: gone, or: root) : nil
                assert("a failed swap moves the download beside the chosen file under a free name",
                       kept?.lastPathComponent == "swapped 2.pdf" && kept?.deletingLastPathComponent().path == dl.path
                           && (try? Data(contentsOf: kept!)) == Data("new".utf8))
                var isFolder: ObjCBool = false
                assert("a failed swap leaves what is at the chosen path alone",
                       fm.fileExists(atPath: gone.path, isDirectory: &isFolder) && isFolder.boolValue)
                try? fm.removeItem(at: aside.deletingLastPathComponent())
            } else {
                assert("a failed swap gets a stand-in", false)
            }
        } else {
            assert("a Save panel's Replace gets a stand-in", false)
        }

        // --- Persistence round-trip ---
        let file = dl.appendingPathComponent("kept.zip")
        try? Data("payload".utf8).write(to: file)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let incognito = Downloads(profileID: Profile.incognito.id, directory: root, sandboxed: true)
        incognito.add(Record(name: "private.zip", destination: file,
                             source: URL(string: "https://private.example/file"), state: "done"))
        assert("incognito downloads remain available during the session", incognito.items.count == 1)
        assert("incognito download records never create an index",
               !fm.fileExists(atPath: listURL(for: Profile.incognito.id, in: root).path))
        if let item = incognito.items.first {
            let data = Data("private resume fixture".utf8)
            incognito.writeResume(data, for: item)
            assert("incognito downloads can resume from memory", incognito.readResume(item) == data)
            assert("incognito resume data never creates a directory",
                   !fm.fileExists(atPath: resumeDir(for: Profile.incognito.id, in: root).path))
            incognito.deleteResume(item)
            assert("forgetting private resume data removes it from memory",
                   incognito.readResume(item) == nil && item.resumeFile == nil)
        }
        assert("a fresh incognito download manager restores no records",
               Downloads(profileID: Profile.incognito.id, directory: root, sandboxed: true).items.isEmpty)
        let d = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        assert("a fresh profile starts with an empty list", d.items.isEmpty)
        d.add(Record(name: "kept.zip", destination: file,
                     source: URL(string: "https://example.com/kept.zip"),
                     total: 7, received: 7, state: "done", completed: when))
        assert("the index is written where the profile suffix says it goes",
               fm.fileExists(atPath: listURL(for: defaultProfile, in: root).path)
               && listURL(for: defaultProfile, in: root).lastPathComponent == "downloads.json")

        let again = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        let back = again.items.first
        assert("a finished download survives a relaunch", again.items.count == 1)
        assert("filename, destination and source round-trip",
               back?.name == "kept.zip" && back?.url == file
               && back?.source?.absoluteString == "https://example.com/kept.zip")
        assert("byte size and bytes received round-trip", back?.total == 7 && back?.received == 7)
        assert("the completion date round-trips", back?.completed == when)
        assert("a restored finished download reads as done",
               back?.status == .done && back?.state == .done)

        // --- Missing file detection ---
        try? fm.removeItem(at: file)
        let afterDelete = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        assert("a file deleted since the download is detected on load",
               afterDelete.items.first?.status == .missing)
        assert("a missing file is not offered as done, so no broken Show in Finder",
               afterDelete.items.first?.state != .done)
        afterDelete.reveal(afterDelete.items[0])
        assert("reveal on a missing file marks the row instead of opening Finder",
               afterDelete.items.first?.status == .missing)
        try? Data("payload".utf8).write(to: file)
        afterDelete.refreshMissing()
        assert("putting the file back makes the row whole again",
               afterDelete.items.first?.status == .done && afterDelete.items.first?.state == .done)

        // --- Interrupted-by-quitting ---
        let quitRoot = root.appendingPathComponent("quit", isDirectory: true)
        try? fm.createDirectory(at: quitRoot, withIntermediateDirectories: true)
        let partial = quitRoot.appendingPathComponent("big.iso")
        try? Data(repeating: 0x41, count: 1024).write(to: partial)
        let blob = quitRoot.appendingPathComponent("blob.resume")
        try? (try! PropertyListSerialization.data(fromPropertyList: ["fixture": "resume"], format: .binary, options: 0)).write(to: blob)

        // A row still marked "running" on disk: the process died mid-transfer, so the
        // index is written by hand rather than through `add`, which is what a crash does.
        func plant(_ records: [Record], in dir: URL) {
            try? JSONEncoder().encode(records).write(to: listURL(for: defaultProfile, in: dir))
        }
        // A saved folder bookmark must reopen old rows even after the profile chooses a
        // different download folder. The stale destination paths stand in for a moved
        // folder; the bookmark resolves to its actual location.
        let scopedRoot = root.appendingPathComponent("scoped-history", isDirectory: true)
        let previous = scopedRoot.appendingPathComponent("previous", isDirectory: true)
        let current = scopedRoot.appendingPathComponent("current", isDirectory: true)
        try? fm.createDirectory(at: previous, withIntermediateDirectories: true)
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        let oldFinished = previous.appendingPathComponent("finished.zip")
        let oldPartial = previous.appendingPathComponent("partial.iso")
        try? Data("done".utf8).write(to: oldFinished)
        try? Data("half".utf8).write(to: oldPartial)
        var pausedHistory = Record(name: "partial.iso",
                                   destination: current.appendingPathComponent("partial.iso"),
                                   state: "paused")
        pausedHistory.resumeFile = "\(pausedHistory.id.uuidString).resume"
        let savedHistory = [Record(name: "finished.zip",
                                   destination: current.appendingPathComponent("finished.zip"),
                                   state: "done"), pausedHistory]
        let oldBookmark = (try? previous.bookmarkData(options: .withSecurityScope))
            ?? (try? previous.bookmarkData())
        if let oldBookmark,
           let encoded = try? JSONEncoder().encode(savedHistory),
           var rows = try? JSONSerialization.jsonObject(with: encoded) as? [[String: Any]] {
            for i in rows.indices { rows[i]["destinationBookmark"] = oldBookmark.base64EncodedString() }
            if let data = try? JSONSerialization.data(withJSONObject: rows) {
                try? data.write(to: listURL(for: defaultProfile, in: scopedRoot))
            }
        }
        let scopedResume = resumeDir(for: defaultProfile, in: scopedRoot)
        try? fm.createDirectory(at: scopedResume, withIntermediateDirectories: true)
        try? (try! PropertyListSerialization.data(fromPropertyList: ["fixture": "resume"], format: .binary, options: 0))
            .write(to: scopedResume.appendingPathComponent(pausedHistory.resumeFile!))
        let oldHistory = Downloads(profileID: defaultProfile, directory: scopedRoot, sandboxed: true)
        let finishedHistory = oldHistory.items.first { $0.name == "finished.zip" }
        let resumableHistory = oldHistory.items.first { $0.name == "partial.iso" }
        assert("a prior folder bookmark keeps a finished download available",
               finishedHistory?.status == .done
                   && finishedHistory?.url?.resolvingSymlinksInPath().path
                       == oldFinished.resolvingSymlinksInPath().path)
        assert("a prior folder bookmark relocates the partial file",
               resumableHistory?.url?.resolvingSymlinksInPath().path
                   == oldPartial.resolvingSymlinksInPath().path)
        assert("a prior folder bookmark keeps a partial download resumable",
               resumableHistory.map { oldHistory.canResume($0) } == true)
        var savePanelRecord = Record(name: "finished.zip", destination: oldFinished, state: "done")
        savePanelRecord.destinationBookmarkIsFile = true
        let savePanelItem = oldHistory.add(savePanelRecord)
        oldHistory.captureFileGrant(savePanelItem)
        oldHistory.save()
        let fileGrantRecord = (try? Data(contentsOf: listURL(for: defaultProfile, in: scopedRoot)))
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }?
            .first { $0.id == savePanelItem.id }
        assert("a new Save panel file gains a bookmark once WebKit creates it",
               fileGrantRecord?.destinationBookmark != nil
                   && fileGrantRecord?.destinationBookmarkIsFile == true)
        assert("a saved file grant restores the file itself after reload",
               Downloads(profileID: defaultProfile, directory: scopedRoot, sandboxed: true)
                   .items.first { $0.id == savePanelItem.id }?.status == .done)
        let migrationSuite = "vane.download-history-migration.\(UUID().uuidString)"
        if let choices = UserDefaults(suiteName: migrationSuite) {
            defer { UserDefaults.dropScratchSuite(migrationSuite) }
            let migrationRoot = root.appendingPathComponent("migration", isDirectory: true)
            try? fm.createDirectory(at: migrationRoot, withIntermediateDirectories: true)
            plant([Record(name: "finished.zip", destination: oldFinished, state: "done")],
                  in: migrationRoot)
            DownloadLocation.setDirectory(previous, for: defaultProfile, defaults: choices)
            _ = Downloads(profileID: defaultProfile, directory: migrationRoot, sandboxed: true,
                          locationDefaults: choices)
            let updated = (try? Data(contentsOf: listURL(for: defaultProfile, in: migrationRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("older rows in the selected folder gain a bookmark before the choice changes",
                   updated?.first?.destinationBookmark != nil)

            // A manager can have loaded while its old choice was unavailable. Selecting
            // that folder again must repair its already-loaded rows as well as the index.
            let laterID = UUID()
            let laterRoot = root.appendingPathComponent("late-migration", isDirectory: true)
            let laterFolder = root.appendingPathComponent("late-selected", isDirectory: true)
            try? fm.createDirectory(at: laterRoot, withIntermediateDirectories: true)
            let later = laterFolder.appendingPathComponent("late.zip")
            try? fm.createDirectory(at: laterFolder, withIntermediateDirectories: true)
            try? Data("late".utf8).write(to: later)
            try? JSONEncoder().encode([Record(name: "late.zip", destination: later, state: "done")])
                .write(to: listURL(for: laterID, in: laterRoot))
            try? fm.removeItem(at: laterFolder)
            let loaded = Downloads(profileID: laterID, directory: laterRoot, sandboxed: true,
                                   locationDefaults: choices)
            Downloads.cache[laterID] = loaded
            defer { Downloads.cache[laterID] = nil }
            let beforeChoice = loaded.items.first?.destinationBookmark == nil
            try? fm.createDirectory(at: laterFolder, withIntermediateDirectories: true)
            try? Data("late".utf8).write(to: later)
            let selectedAgain = DownloadLocation.setDirectory(laterFolder, for: laterID, defaults: choices)
            let repaired = (try? Data(contentsOf: listURL(for: laterID, in: laterRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("reselecting a folder stores its grant", selectedAgain)
            assert("reselecting a folder starts with an ungranted loaded row", beforeChoice)
            assert("reselecting a folder backfills the loaded row",
                   loaded.items.first?.destinationBookmark != nil)
            assert("reselecting a folder persists the repaired row",
                   repaired?.first?.destinationBookmark != nil)

            let uncachedID = UUID()
            let uncachedRoot = root.appendingPathComponent("uncached-migration", isDirectory: true)
            let oldFolder = root.appendingPathComponent("uncached-old", isDirectory: true)
            let newFolder = root.appendingPathComponent("uncached-new", isDirectory: true)
            try? fm.createDirectory(at: uncachedRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: oldFolder, withIntermediateDirectories: true)
            try? fm.createDirectory(at: newFolder, withIntermediateDirectories: true)
            let oldFile = oldFolder.appendingPathComponent("legacy.zip")
            try? Data("old".utf8).write(to: oldFile)
            _ = DownloadLocation.setDirectory(oldFolder, for: uncachedID, defaults: choices,
                                              historyDirectory: uncachedRoot)
            try? JSONEncoder().encode([Record(name: "legacy.zip", destination: oldFile,
                                               state: "done")])
                .write(to: listURL(for: uncachedID, in: uncachedRoot))
            assert("settings-first change starts without a cached download manager",
                   Downloads.cache[uncachedID] == nil)
            _ = DownloadLocation.setDirectory(newFolder, for: uncachedID, defaults: choices,
                                              historyDirectory: uncachedRoot)
            let uncachedRows = (try? Data(contentsOf: listURL(for: uncachedID, in: uncachedRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("settings-first change preserves old legacy row grant before replacing it",
                   uncachedRows?.first?.destinationBookmark != nil)
            assert("settings-first migrated row reopens after the old choice is gone",
                   Downloads(profileID: uncachedID, directory: uncachedRoot, sandboxed: true,
                             locationDefaults: choices).items.first?.status == .done)

            let disconnectedID = UUID()
            let disconnectedRoot = root.appendingPathComponent("disconnected-migration", isDirectory: true)
            let disconnectedOld = root.appendingPathComponent("disconnected-old", isDirectory: true)
            let disconnectedNew = root.appendingPathComponent("disconnected-new", isDirectory: true)
            try? fm.createDirectory(at: disconnectedRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: disconnectedOld, withIntermediateDirectories: true)
            try? fm.createDirectory(at: disconnectedNew, withIntermediateDirectories: true)
            let disconnectedFile = disconnectedOld.appendingPathComponent("return.zip")
            try? Data("return".utf8).write(to: disconnectedFile)
            _ = DownloadLocation.setDirectory(disconnectedOld, for: disconnectedID,
                                              defaults: choices, historyDirectory: disconnectedRoot)
            let oldGrant = (choices.array(forKey: DownloadLocation.directoryKey(disconnectedID))
                            as? [Data])?.first
            try? JSONEncoder().encode([Record(name: "return.zip", destination: disconnectedFile,
                                               state: "done")])
                .write(to: listURL(for: disconnectedID, in: disconnectedRoot))
            try? fm.removeItem(at: disconnectedOld)
            _ = DownloadLocation.setDirectory(disconnectedNew, for: disconnectedID,
                                              defaults: choices, historyDirectory: disconnectedRoot)
            let disconnectedRows = (try? Data(contentsOf: listURL(for: disconnectedID,
                                                                    in: disconnectedRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            let pendingOld = (choices.array(forKey: DownloadLocation.pendingDirectoryKey(disconnectedID))
                              as? [Data]) ?? []
            assert("changing folders while the old volume is absent retains its raw grant",
                   oldGrant != nil && (disconnectedRows?.first?.destinationBookmark == oldGrant
                                       || pendingOld.contains(oldGrant!)))
            assert("absent-folder grant attaches immediately when its path still resolves",
                   oldGrant.flatMap(ScopedPaths.bookmarkedURL) == nil
                       || disconnectedRows?.first?.destinationBookmark == oldGrant)
            try? fm.createDirectory(at: disconnectedOld, withIntermediateDirectories: true)
            try? Data("return".utf8).write(to: disconnectedFile)
            let reconnected = Downloads(profileID: disconnectedID, directory: disconnectedRoot,
                                        sandboxed: true, locationDefaults: choices)
            let stillPending = (choices.array(forKey: DownloadLocation.pendingDirectoryKey(disconnectedID))
                                as? [Data]) ?? []
            assert("old grant remains recoverable if a recreated folder has a new identity",
                   reconnected.items.first?.destinationBookmark == oldGrant
                       || (oldGrant != nil && stillPending.contains(oldGrant!)))

            // A restored volume retains its file identity. Seed a resolvable pending
            // bookmark directly so the later-load migration can be checked without a mount.
            let pendingID = UUID()
            let pendingRoot = root.appendingPathComponent("pending-migration", isDirectory: true)
            let pendingFolder = root.appendingPathComponent("pending-restored", isDirectory: true)
            try? fm.createDirectory(at: pendingRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
            let pendingFile = pendingFolder.appendingPathComponent("restored.zip")
            try? Data("ready".utf8).write(to: pendingFile)
            let pendingGrant = ScopedPaths.bookmarkForLater(pendingFolder)
            choices.set(pendingGrant.map { [$0] }, forKey: DownloadLocation.pendingDirectoryKey(pendingID))
            try? JSONEncoder().encode([Record(name: "restored.zip", destination: pendingFile,
                                               state: "done")])
                .write(to: listURL(for: pendingID, in: pendingRoot))
            let pendingRecovered = Downloads(profileID: pendingID, directory: pendingRoot,
                                             sandboxed: true, locationDefaults: choices)
            assert("a pending old grant attaches to its legacy row after resolution",
                   pendingGrant != nil && pendingRecovered.items.first?.destinationBookmark == pendingGrant
                       && pendingRecovered.items.first?.status == .done)
            assert("resolved pending grant is removed from preferences after migration",
                   choices.object(forKey: DownloadLocation.pendingDirectoryKey(pendingID)) == nil)
        } else {
            assert("a throwaway migration defaults suite is available", false)
        }
        try? fm.removeItem(at: previous)
        if let finishedHistory { oldHistory.reveal(finishedHistory) }
        assert("an unavailable historical folder marks its finished row missing",
               finishedHistory?.status == .missing)
        let pausedWhileDisconnected = resumableHistory.map { oldHistory.resume($0) } == false
        assert("an unavailable historical folder keeps its partial transfer paused",
               pausedWhileDisconnected && resumableHistory?.status == .paused)
        assert("an unavailable historical folder keeps its resume blob",
               fm.fileExists(atPath: scopedResume
                   .appendingPathComponent(pausedHistory.resumeFile!).path))
        var live = Record(name: "big.iso", destination: partial, total: 1_000_000,
                          received: 1024, state: "running")
        plant([live], in: quitRoot)
        let deadReload = Downloads(profileID: ProfileManager.defaultID, directory: quitRoot, sandboxed: true)
        assert("a 'running' row with no resume data comes back as failed, not running",
               deadReload.items.first?.status == .failed)
        assert("...and says it was interrupted",
               deadReload.items.first?.state == .failed("Interrupted by quitting"))
        assert("a dead row is never offered as resumable",
               deadReload.canResume(deadReload.items[0]) == false)

        // Same row, but a resume blob survived the quit.
        let resumeHome = resumeDir(for: defaultProfile, in: quitRoot)
        try? fm.createDirectory(at: resumeHome, withIntermediateDirectories: true)
        live.resumeFile = "\(live.id.uuidString).resume"
        try? fm.copyItem(at: blob, to: resumeHome.appendingPathComponent(live.resumeFile!))
        plant([live], in: quitRoot)
        let liveReload = Downloads(profileID: ProfileManager.defaultID, directory: quitRoot, sandboxed: true)
        assert("a 'running' row with resume data comes back paused, not running",
               liveReload.items.first?.status == .paused)
        assert("a download interrupted by quitting is offered for resume",
               liveReload.canResume(liveReload.items[0]))

        // --- Resume-data staleness ---
        assert("no resume data blocks the resume",
               resumeBlocker(destination: partial, resumeData: nil) != nil)
        assert("empty resume data blocks the resume",
               resumeBlocker(destination: partial, resumeData: Data()) != nil)
        assert("resume data that is not a keyed archive blocks the resume",
               resumeBlocker(destination: partial, resumeData: Data(repeating: 0xFF, count: 128)) != nil)
        let good = try? Data(contentsOf: blob)
        assert("intact resume data plus an intact partial file permits the resume",
               resumeBlocker(destination: partial, resumeData: good) == nil)
        try? fm.removeItem(at: partial)
        assert("a deleted partial file blocks the resume rather than restarting from zero",
               resumeBlocker(destination: partial, resumeData: good) != nil)
        let stale = liveReload.items[0]
        assert("resume() refuses when the partial file is gone", liveReload.resume(stale) == false)
        assert("a refused resume says why, in words",
               { if case .failed(let why) = stale.state { return why.contains("partial file") }; return false }())
        assert("a refused resume stops offering itself", liveReload.canResume(stale) == false)
        assert("a refused resume drops the useless blob",
               !fm.fileExists(atPath: resumeHome.appendingPathComponent("\(stale.id.uuidString).resume").path))

        // --- Per-profile isolation ---
        let workID = UUID()
        let work = Downloads(profileID: workID, directory: root, sandboxed: true)
        work.add(Record(name: "work-only.csv", destination: dl.appendingPathComponent("work-only.csv"),
                        state: "done"))
        assert("a second profile's list is stored under its own name",
               listURL(for: workID, in: root).lastPathComponent
                   == "downloads-\(workID.uuidString.lowercased()).json")
        assert("a download made in one profile does not appear in another",
               Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
                   .items.map(\.name) == ["kept.zip"])
        assert("...and the other profile sees only its own",
               Downloads(profileID: workID, directory: root, sandboxed: true)
                   .items.map(\.name) == ["work-only.csv"])
        assert("resume blobs are per profile too",
               resumeDir(for: workID, in: root) != resumeDir(for: defaultProfile, in: root))
        forget(workID, in: root)
        assert("forgetting a profile deletes its list",
               !fm.fileExists(atPath: listURL(for: workID, in: root).path))
        assert("forgetting a profile leaves the other profile's list alone",
               fm.fileExists(atPath: listURL(for: defaultProfile, in: root).path))

        // --- History cap and clear ---
        let capRoot = root.appendingPathComponent("cap", isDirectory: true)
        try? fm.createDirectory(at: capRoot, withIntermediateDirectories: true)
        let capped = Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
        // add() inserts at the front, so #0 is the oldest and #(n-1) the newest.
        for n in 0..<(historyLimit + 25) {
            capped.add(Record(name: "f\(n)", destination: capRoot.appendingPathComponent("f\(n)"),
                              state: "done"))
        }
        assert("history is capped at the stated limit", capped.items.count == historyLimit)
        assert("the cap drops the oldest, keeps the newest",
               capped.items.first?.name == "f\(historyLimit + 24)"
               && capped.items.last?.name == "f25")
        assert("the cap survives a relaunch",
               Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
                   .items.count == historyLimit)
        // A live row must be exempt: evicting it would strand a resumable transfer.
        var pausedRec = Record(name: "half.iso", destination: capRoot.appendingPathComponent("half.iso"),
                               state: "paused")
        pausedRec.reason = "Paused"
        capped.items.append(capped.add(pausedRec))  // once at the front, once at the very back
        capped.items.removeFirst()
        capped.save()
        assert("a paused row is exempt from the cap",
               capped.items.contains { $0.name == "half.iso" })
        capped.clear()
        assert("clear empties the history", capped.items.count == 1)
        assert("clear keeps a paused download, which is the only handle on it",
               capped.items.first?.name == "half.iso")
        assert("clear survives a relaunch",
               Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
                   .items.map(\.name) == ["half.iso"])

        let scopeRoot = root.appendingPathComponent("row-scopes", isDirectory: true)
        let scopedFiles = scopeRoot.appendingPathComponent("files", isDirectory: true)
        try? fm.createDirectory(at: scopedFiles, withIntermediateDirectories: true)
        let sharedGrant = ScopedPaths.bookmarkForLater(scopedFiles)
        if let sharedGrant {
            let firstFile = scopedFiles.appendingPathComponent("first.txt")
            let secondFile = scopedFiles.appendingPathComponent("second.txt")
            try? Data("one".utf8).write(to: firstFile)
            try? Data("two".utf8).write(to: secondFile)
            let first = Record(name: "first.txt", destination: firstFile, state: "done",
                               destinationBookmark: sharedGrant)
            let second = Record(name: "second.txt", destination: secondFile, state: "done",
                                destinationBookmark: sharedGrant)
            try? fm.createDirectory(at: scopeRoot, withIntermediateDirectories: true)
            try? JSONEncoder().encode([first, second])
                .write(to: listURL(for: defaultProfile, in: scopeRoot))
            let scoped = Downloads(profileID: defaultProfile, directory: scopeRoot, sandboxed: true)
            assert("two history rows share a started folder scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 2)
            let scopeSuite = "vane.download-scope-owners.\(UUID().uuidString)"
            if let scopeChoices = UserDefaults(suiteName: scopeSuite) {
                defer { UserDefaults.dropScratchSuite(scopeSuite) }
                _ = ScopedPaths.replace(scopedFiles, at: "chosen", in: scopeChoices)
                assert("a preference and two rows share one folder scope",
                       ScopedPaths.activeOwnerCount(for: scopedFiles) == 3)
                _ = ScopedPaths.replace(nil, at: "chosen", in: scopeChoices)
                assert("replacing the preference keeps both row leases alive",
                       ScopedPaths.activeOwnerCount(for: scopedFiles) == 2)
            } else {
                assert("a scope-owner defaults suite is available", false)
            }
            if let firstItem = scoped.items.first(where: { $0.id == first.id }) { scoped.forget(firstItem) }
            assert("forgetting one row leaves its sibling's scope active",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 1)
            scoped.clear()
            assert("clearing history releases the final row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 0)

            let cappedRecords = (0...historyLimit).map { number in
                Record(name: "old-\(number).txt",
                       destination: scopedFiles.appendingPathComponent("old-\(number).txt"),
                       state: "done", destinationBookmark: sharedGrant)
            }
            try? JSONEncoder().encode(cappedRecords)
                .write(to: listURL(for: defaultProfile, in: scopeRoot))
            let cappedScopes = Downloads(profileID: defaultProfile, directory: scopeRoot,
                                         sandboxed: true)
            assert("loaded rows each hold a scope lease before history trimming",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == historyLimit + 1)
            cappedScopes.save()
            assert("history eviction releases only the removed row lease",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == historyLimit)
            cappedScopes.clear()
            let removedProfile = UUID()
            try? JSONEncoder().encode([first])
                .write(to: listURL(for: removedProfile, in: scopeRoot))
            let profileScopes = Downloads(profileID: removedProfile, directory: scopeRoot,
                                          sandboxed: true)
            Downloads.cache[removedProfile] = profileScopes
            assert("a cached profile download holds its row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 1)
            Downloads.forget(removedProfile, in: scopeRoot)
            assert("deleting a profile releases its row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 0)
        } else {
            assert("a shared row grant can be made for lifecycle checks", false)
        }

        // --- Cancelling ---
        let cancelRoot = root.appendingPathComponent("cancel", isDirectory: true)
        try? fm.createDirectory(at: cancelRoot, withIntermediateDirectories: true)
        let halfFile = cancelRoot.appendingPathComponent("half.iso")
        try? Data(repeating: 0x41, count: 512).write(to: halfFile)
        let canceller = Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot,
                                  sandboxed: true)
        var halfRec = Record(name: "half.iso", destination: halfFile, total: 4096,
                             received: 512, state: "paused")
        halfRec.reason = "Paused"
        let half = canceller.add(halfRec)
        canceller.cancel(half)
        assert("cancelling says so on the row", half.state == .failed(cancelledText))
        assert("a cancelled download is not offered for resume", canceller.canResume(half) == false)
        assert("cancelling deletes the half-written file", !fm.fileExists(atPath: halfFile.path))
        assert("a cancelled download survives a relaunch as cancelled",
               Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot, sandboxed: true)
                   .items.first?.status == .failed)
        canceller.forget(half)
        assert("forgetting a row takes it out of the list", canceller.items.isEmpty)
        assert("forgetting a row is written down",
               Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot, sandboxed: true)
                   .items.isEmpty)

        // --- Where downloads go (a scratch defaults suite; never the user's own) ---
        let suite = "vane.check.downloads.\(ProcessInfo.processInfo.processIdentifier)"
        if let scratch = UserDefaults(suiteName: suite) {
            defer { UserDefaults.dropScratchSuite(suite) }
            let id = ProfileManager.defaultID
            let other = UUID()
            assert("with nothing set, downloads go to the system folder",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            assert("nobody is asked where to save by default",
                   DownloadLocation.askEveryTime(for: id, defaults: scratch) == false)
            let picked = root.appendingPathComponent("picked", isDirectory: true)
            try? fm.createDirectory(at: picked, withIntermediateDirectories: true)
            DownloadLocation.setDirectory(picked, for: id, defaults: scratch)
            assert("a chosen folder is persisted as a bookmark, not a path",
                   (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.count == 1)
            assert("a download row copies the chosen folder's grant",
                   DownloadLocation.bookmark(for: picked.appendingPathComponent("report.pdf"),
                                             profileID: id, defaults: scratch)
                       == (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.first)
            let panelFolder = root.appendingPathComponent("panel-selected-folder", isDirectory: true)
            try? fm.createDirectory(at: panelFolder, withIntermediateDirectories: true)
            let selectedFile = panelFolder.appendingPathComponent("picked-by-save-panel.pdf")
            assert("a not-yet-created Save panel file does not borrow its parent grant",
                   DownloadLocation.bookmark(for: selectedFile, profileID: id,
                                             defaults: scratch, selectedFile: true) == nil)
            try? Data("saved".utf8).write(to: selectedFile)
            let selectedGrant = DownloadLocation.bookmark(for: selectedFile, profileID: id,
                                                          defaults: scratch, selectedFile: true)
            let checkOwner = UUID()
            assert("a Save panel file gets its own grant, not a parent folder grant",
                   selectedGrant.flatMap { ScopedPaths.accessBookmark($0, owner: checkOwner) }?
                       .resolvingSymlinksInPath().path == selectedFile.resolvingSymlinksInPath().path)
            ScopedPaths.releaseBookmark(owner: checkOwner)
            assert("a chosen folder is where downloads go",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       .resolvingSymlinksInPath().path == picked.resolvingSymlinksInPath().path)
            assert("the choice is per profile, not global",
                   DownloadLocation.directory(for: other, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            try? fm.removeItem(at: picked)
            assert("a folder that has since been deleted falls back rather than failing",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            let disconnected = root.appendingPathComponent("disconnected", isDirectory: true)
            try? fm.createDirectory(at: disconnected, withIntermediateDirectories: true)
            let bookmark = (try? disconnected.bookmarkData(options: .withSecurityScope))
                ?? (try? disconnected.bookmarkData())
            try? fm.removeItem(at: disconnected)
            scratch.set(bookmark.map { [$0] }, forKey: DownloadLocation.directoryKey(id))
            assert("an unavailable folder falls back until its volume returns",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            assert("an unavailable folder keeps its bookmark for a later relaunch",
                   (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.count == 1)
            let notADirectory = root.appendingPathComponent("afile.txt")
            try? Data("x".utf8).write(to: notADirectory)
            let beforeInvalid = scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data]
            assert("a file cannot replace the saved folder",
                   !DownloadLocation.setDirectory(notADirectory, for: id, defaults: scratch)
                       && (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])
                           == beforeInvalid)
            assert("a file where a folder should be falls back too",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            DownloadLocation.setDirectory(nil, for: id, defaults: scratch)
            assert("clearing the choice goes back to the system folder",
                   scratch.object(forKey: DownloadLocation.directoryKey(id)) == nil)
            scratch.set("", forKey: DownloadLocation.directoryKey(id))
            assert("an empty legacy path stays unset instead of choosing the working directory",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads
                       && scratch.object(forKey: DownloadLocation.directoryKey(id)) == nil)
            DownloadLocation.setAskEveryTime(true, for: id, defaults: scratch)
            assert("asking every time is remembered",
                   DownloadLocation.askEveryTime(for: id, defaults: scratch))
            assert("...for that profile only",
                   DownloadLocation.askEveryTime(for: other, defaults: scratch) == false)
            assert("the system folder is drawn as Downloads",
                   DownloadLocation.label(DownloadLocation.systemDownloads) == "Downloads")
            assert("any other folder is drawn by its own name",
                   DownloadLocation.label(URL(fileURLWithPath: "/Users/x/Desktop/Files")) == "Files")
        } else {
            assert("scratch defaults suite is available", false)
        }

        // --- Sizes, in the words the row draws ---
        assert("a small file is counted in bytes", byteText(512) == "512 bytes")
        assert("one byte is not one bytes", byteText(1) == "1 byte")
        assert("nothing yet reads as zero", byteText(0) == "0 bytes")
        assert("a kilobyte is decimal, like the Finder's", byteText(1000) == "1.0 KB")
        assert("999 bytes is still bytes", byteText(999) == "999 bytes")
        assert("a megabyte reads as one", byteText(1_500_000) == "1.5 MB")
        assert("a big number drops the decimal", byteText(12_345_678) == "12 MB")
        assert("a gigabyte reads as one", byteText(2_400_000_000) == "2.4 GB")
        assert("progress reads as one size out of another",
               sizeText(received: 1_500_000, total: 3_000_000) == "1.5 MB of 3.0 MB")
        assert("a finished download is just its size",
               sizeText(received: 3_000_000, total: 3_000_000, done: true) == "3.0 MB")
        assert("a server that never said how big shows what has arrived",
               sizeText(received: 1_500_000, total: 0) == "1.5 MB")
        assert("a download past its stated size shows what has arrived",
               sizeText(received: 3_100_000, total: 3_000_000) == "3.1 MB")

        // --- Time remaining ---
        assert("half a file at a megabyte a second is a second and a half",
               secondsRemaining(received: 500_000, total: 2_000_000, bytesPerSecond: 1_000_000) == 1.5)
        assert("an unknown size has no ETA",
               secondsRemaining(received: 500_000, total: 0, bytesPerSecond: 1_000_000) == nil)
        assert("a stalled transfer has no ETA",
               secondsRemaining(received: 1, total: 100, bytesPerSecond: 0) == nil)
        assert("no ETA prints nothing at all", etaText(seconds: nil) == "")
        assert("under two seconds is about a second", etaText(seconds: 1.4) == "About a second left")
        assert("seconds are seconds", etaText(seconds: 42) == "42 seconds left")
        assert("just over a minute is about a minute", etaText(seconds: 61) == "About a minute left")
        assert("minutes are minutes", etaText(seconds: 200) == "3 minutes left")
        assert("just under an hour is still minutes", etaText(seconds: 3500) == "58 minutes left")
        assert("just over an hour is about an hour", etaText(seconds: 3700) == "About an hour left")
        assert("hours are hours", etaText(seconds: 7300) == "2 hours left")

        // --- The rate the ETA is built on ---
        assert("the first sample is taken as it is",
               smoothed(previous: 0, bytes: 1000, over: 1) == 1000)
        assert("a later sample only moves the rate part of the way",
               smoothed(previous: 1000, bytes: 2000, over: 1) == 1300)
        assert("a zero-length interval cannot divide by it",
               smoothed(previous: 1000, bytes: 500, over: 0) == 1000)
        assert("a stalled sample drags the rate down without zeroing it",
               smoothed(previous: 1000, bytes: 0, over: 1) == 700)

        return out
    }

    private static var defaultProfile: UUID { ProfileManager.defaultID }
}

// MARK: - Where downloads go

/// The download destination, per profile — Arc keeps it in Profiles, next to the search
/// engine and the archive cadence, because a work profile and a personal one do not file
/// their downloads in the same place.
///
/// The user's choice is a security-scoped bookmark. A path alone loses the open panel's
/// sandbox grant at relaunch; resolving the bookmark reopens that grant before WebKit
/// decides where to write the next download.
@MainActor package enum DownloadLocation {
    /// The system folder, and what an unset preference means.
    package nonisolated static var systemDownloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }

    nonisolated static func directoryKey(_ id: UUID) -> String {
        ProfileManager.defaultsKey("downloadDirectory", id)
    }
    nonisolated static func pendingDirectoryKey(_ id: UUID) -> String {
        ProfileManager.defaultsKey("downloadDirectoryPendingHistory", id)
    }
    nonisolated static func askKey(_ id: UUID) -> String {
        ProfileManager.defaultsKey("downloadAskEveryTime", id)
    }

    /// Where this profile files its downloads. A stored folder that has since been deleted
    /// or renamed is not an error the user should meet as a failed download.
    package static func directory(for id: UUID, defaults: UserDefaults = .vane,
                          fm: FileManager = .default) -> URL {
        let key = directoryKey(id)
        // Older builds saved a path. Upgrade it if it is still accessible (for example,
        // a folder under ~/Downloads); otherwise make the default visible so the user can
        // pick it again. A path outside the sandbox cannot grant itself access.
        if let legacy = defaults.string(forKey: key) {
            guard !legacy.isEmpty else {
                defaults.removeObject(forKey: key)
                return systemDownloads
            }
            let url = URL(fileURLWithPath: legacy, isDirectory: true)
            if !setDirectory(url, for: id, defaults: defaults) {
                defaults.removeObject(forKey: key)
                return systemDownloads
            }
        }
        guard let url = ScopedPaths.availableURL(key, in: defaults) else { return systemDownloads }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              fm.isWritableFile(atPath: url.path) else {
            return systemDownloads
        }
        return url
    }

    /// Nil resets to the system folder. A failed choice leaves the previous one intact.
    @discardableResult
    static func setDirectory(_ url: URL?, for id: UUID, defaults: UserDefaults = .vane,
                             historyDirectory: URL = Store.directory) -> Bool {
        let key = directoryKey(id)
        if let url {
            var isDirectory: ObjCBool = false
            guard url.isFileURL,
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, FileManager.default.isWritableFile(atPath: url.path) else {
                return false
            }
        }
        // Keep legacy rows in the old folder reachable even when Settings changes before
        // the downloads manager has ever been constructed this launch.
        let oldGrant = (defaults.array(forKey: key) as? [Data])?.first
        let oldFolder = oldGrant.flatMap(ScopedPaths.bookmarkedURL)
        let changedFolder = oldGrant != nil && (oldFolder == nil ||
            oldFolder?.resolvingSymlinksInPath().path != url?.resolvingSymlinksInPath().path)
        if changedFolder, let oldGrant, let oldFolder {
            if Downloads.cache[id] != nil {
                Downloads.backfillCachedRows(for: id, folder: oldFolder, grant: oldGrant)
            } else {
                Downloads.backfillPersistedRows(for: id, in: historyDirectory,
                                                folder: oldFolder, grant: oldGrant)
            }
        }
        guard ScopedPaths.replace(url, at: key, in: defaults) else { return false }
        if changedFolder, oldFolder == nil, let oldGrant {
            let pendingKey = pendingDirectoryKey(id)
            var pending = (defaults.array(forKey: pendingKey) as? [Data]) ?? []
            if !pending.contains(oldGrant) { pending.append(oldGrant) }
            defaults.set(pending, forKey: pendingKey)
        }
        guard let url else { return true }
        if let grant = (defaults.array(forKey: key) as? [Data])?.first {
            Downloads.backfillCachedRows(for: id, folder: url, grant: grant)
        }
        return true
    }

    /// Copy the current folder's grant into a download row when it matches. A Save panel
    /// grants only its selected file, which may not exist until WebKit starts writing.
    /// An unrelated parent folder cannot mint its own sandbox grant from a bare path.
    static func bookmark(for destination: URL, profileID: UUID,
                         defaults: UserDefaults = .vane, selectedFile: Bool = false) -> Data? {
        if selectedFile {
            guard FileManager.default.fileExists(atPath: destination.path) else { return nil }
            return ScopedPaths.bookmarkForLater(destination)
        }
        let folder = destination.deletingLastPathComponent()
        let key = directoryKey(profileID)
        if let data = (defaults.array(forKey: key) as? [Data])?.first,
           let selected = ScopedPaths.availableURL(key, in: defaults),
           selected.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path {
            return data
        }
        return nil
    }

    package static func askEveryTime(for id: UUID, defaults: UserDefaults = .vane) -> Bool {
        defaults.bool(forKey: askKey(id))
    }

    package static func setAskEveryTime(_ on: Bool, for id: UUID, defaults: UserDefaults = .vane) {
        defaults.set(on, forKey: askKey(id))
    }

    /// The folder picker behind the settings row.
    package static func choose(for id: UUID, current: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = current
        panel.prompt = "Choose"
        panel.message = "Where should downloads be saved?"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard setDirectory(url, for: id) else {
            // After the Settings button's action returns: see `StyledAlert.runModal`.
            Task {
                let alert = StyledAlert()
                alert.symbol = "folder.badge.questionmark"
                alert.messageText = "Could not use this download folder"
                alert.informativeText = "Choose a writable folder that Vane can reopen after relaunch."
                alert.runModal()
            }
            return nil
        }
        return url
    }

    /// The folder's name, as the settings row draws it: the last component, or "Downloads"
    /// for the system folder wherever it is and whatever the user has renamed it to.
    package nonisolated static func label(_ url: URL) -> String {
        url.path == systemDownloads.path ? "Downloads" : url.lastPathComponent
    }
}

extension Downloads {
    /// Sync reads only a successfully committed owner snapshot. Unlike the interactive
    /// best-effort autosave, this boundary propagates disk errors to the sync controller.
    package static func committedICloudHistory(profileID: UUID, directory: URL) throws -> [Record] {
        guard profileID != Profile.incognito.id else { return [] }
        let file = listURL(for: profileID, in: directory)
        if let manager = cache[profileID], manager.directory.standardizedFileURL == directory.standardizedFileURL {
            guard !manager.invalidated else { throw CocoaError(.fileWriteUnknown) }
            if manager.listUnreadable {
                guard SnapshotPersistence.keepUnreadable(file) != nil else { throw CocoaError(.fileWriteUnknown) }
                manager.listUnreadable = false
            }
            let records = manager.items.map(\.record)
            let bytes = try JSONEncoder().encode(records)
            try bytes.write(to: file, options: .atomic)
            return records
        }
        do { return try JSONDecoder().decode([Record].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }
}

/// Chrome's rule for pages that start downloads on their own: one per click or key press,
/// and a second before the next one asks. The answer holds for the rest of the page.
/// A click or key counts for the page on screen in the window that got it, not for every tab.
@MainActor enum AutoDownloads {
    package struct State { var input: TimeInterval; var document: UUID; var count = 0; var verdict: Bool?; var asking = false }
    enum Decision { case allow, ask, refuse }
    /// Stamped on every button press and key-down (see `note`): one stamp per click, shared
    /// by that click's `mousedown`, `mouseup` and `click`, so neither a pop-up nor a download
    /// gets two goes out of one press.
    static var lastInput: TimeInterval = 0
    /// The window `lastInput` went to.
    private static weak var lastInputWindow: NSWindow?
    /// Called from every window that hosts a page (browser, Peek, pop-up, call popout), so
    /// a click in any of them counts as the user's.
    static func note(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains(event.type) {
            lastInput = event.timestamp
            lastInputWindow = event.window
        }
    }

    /// The stamp a page's download counts against: the last click or key if it went to the
    /// window the page is in while the page is showing there, otherwise the page's own
    /// previous stamp, so input elsewhere neither grants it another download nor lifts its
    /// Don't Allow. A page with no stamp yet starts from the latest.
    nonisolated static func input(_ last: TimeInterval, to inputWindow: ObjectIdentifier?,
                                  page pageWindow: ObjectIdentifier?, hidden: Bool,
                                  previous: TimeInterval?) -> TimeInterval {
        guard let previous else { return last }
        return inputWindow != nil && inputWindow == pageWindow && !hidden ? last : previous
    }

    static func decide(_ state: inout State?, input: TimeInterval, document: UUID) -> Decision {
        if state == nil { state = State(input: input, document: document) }
        // A page that navigates itself without a click keeps its count. An Allow ends with the
        // page; a Don't Allow lasts until you click or type, or a page re-loading itself
        // (every download starts a new document) would bring the sheet straight back.
        if state!.document != document { state!.document = document; if state!.verdict == true { state!.verdict = nil } }
        if state!.input != input { state!.input = input; state!.count = 0; if state!.verdict == false { state!.verdict = nil } }
        state!.count += 1
        if state!.count == 1 || state!.verdict == true { return .allow }
        // While the question is up, more downloads are dropped rather than stacking sheets.
        if state!.verdict == false || state!.asking { return .refuse }
        state!.asking = true
        return .ask
    }

    /// Calls `done` with whether the download may go ahead.
    /// Answers exactly once: if AppKit drops the sheet without calling back, WebKit still
    /// gets its decision (it raises on an uncalled handler).
    private final class Once: @unchecked Sendable {
        var answer: (@MainActor (Bool) -> Void)?
        package init(_ answer: @escaping @MainActor (Bool) -> Void) { self.answer = answer }
        @MainActor func callAsFunction(_ yes: Bool) { let a = answer; answer = nil; a?(yes) }
        deinit { if let answer { MainActor.assumeIsolated { answer(false) } } }
    }

    static func gate(_ tab: Tab, web: WKWebView, done answer: @escaping @MainActor (Bool) -> Void) {
        let done = Once(answer)
        let document = tab.readingDocumentGeneration
        let stamp = input(lastInput, to: lastInputWindow.map(ObjectIdentifier.init),
                          page: web.window.map(ObjectIdentifier.init),
                          hidden: web.isHiddenOrHasHiddenAncestor, previous: tab.autoDownloads?.input)
        switch decide(&tab.autoDownloads, input: stamp, document: document) {
        case .allow: done(true)
        case .refuse: done(false)
        case .ask:
            // A hidden tab (a playing media tab stays in the window) can't raise the sheet over
            // the one on screen: its extra download is refused rather than asked.
            guard let window = web.window, window.isVisible, !web.isHiddenOrHasHiddenAncestor,
                  window.attachedSheet == nil else { tab.autoDownloads?.asking = false; done(false); return }
            let alert = NSAlert()
            // The page on screen, not WebKit's url, which names a pending load's destination.
            alert.messageText = "Allow \(SitePermissions.Scope(url: tab.currentURL, profileID: tab.profileID)?.origin ?? "this site") to download multiple files?"
            alert.informativeText = "The site is trying to download more files without you clicking."
            alert.addButton(withTitle: "Don’t Allow")
            let allow = alert.addButton(withTitle: "Allow")
            // Not clickable at once, so a page can't land the sheet under a click it asked for.
            allow.isEnabled = false
            Task { try? await Task.sleep(for: SitePermissionPrompt.armDelay); allow.isEnabled = true }
            // Clears the question even if AppKit drops the sheet without calling back.
            let asked = Once { [weak tab] yes in tab?.autoDownloads?.asking = false; done(yes) }
            alert.beginSheetModal(for: window) { [weak tab] response in
                MainActor.assumeIsolated {
                    guard let tab else { return asked(false) }
                    let yes = response == .alertSecondButtonReturn
                    if tab.autoDownloads?.document == document { tab.autoDownloads?.verdict = yes }
                    asked(yes && tab.readingDocumentGeneration == document)
                }
            }
        }
    }
}

extension Downloads {
    /// A finished row for a file macOS wrote. `grant` is the folder's bookmark, so the row
    /// reopens the file after relaunch the way a download's row reopens its folder.
    package func addScreenshot(_ file: URL, created: Date, grant: Data?) {
        let path = file.standardizedFileURL.path
        guard !items.contains(where: { $0.url?.standardizedFileURL.path == path }) else { return }
        let size = Self.validFileSize(file) ?? 0
        add(Record(name: file.lastPathComponent, destination: file, total: size, received: size,
                   state: "done", completed: created, destinationBookmark: grant, started: created, screenshot: true))
    }
}
