import AppKit
import Combine
import Foundation
import VaneCore
import vane

/// One atomic document commits metadata and accepted sources together. Local imports
/// deliberately never enter this store and are never fetched by the scheduler.
@MainActor package final class FilterSubscriptions: ObservableObject {
    package struct Response: Sendable {
        var status: Int
        var text: String = ""
        var etag: String?
        var lastModified: String?
        package init(status: Int, text: String = "", etag: String? = nil, lastModified: String? = nil) {
            self.status = status; self.text = text; self.etag = etag; self.lastModified = lastModified
        }
    }
    private struct Document: Codable { var version = 1; var items: [FilterSubscription] }
    nonisolated static var directory: URL { Store.directory.appendingPathComponent("FilterSubscriptions", isDirectory: true) }
    package static let shared = FilterSubscriptions(directory: directory, fetch: download,
        validate: { _ in }, transaction: { try await Blocker.commitSubscriptions($0, items: $1) }, changed: { Blocker.refresh() }, deferLoad: true, defaults: .vane)

    /// The addresses of the lists, kept with the settings so that a backup carries them, and those
    /// a restored backup brought, until `adoptRestored` takes them.
    package nonisolated static let backupKey = "blockerSubscriptions", restoredKey = "blockerSubscriptionsRestored"

    @Published package private(set) var items: [FilterSubscription] = [] { didSet { remember() } }
    @Published package private(set) var updating: Set<UUID> = []
    @Published package private(set) var storageError: String?
    private let fetch: (FilterSubscription) async throws -> Response
    private let validate: (String) async throws -> Void
    private let persist: ([FilterSubscription]) async throws -> Void
    private let changed: () -> Void
    private let transaction: ((String, [FilterSubscription]) async throws -> Void)?
    private let defaults: UserDefaults?
    private let gate = BlockerAsyncGate()
    private var loading: Task<[FilterSubscription], Error>?
    private var loadFailed = false
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    package init(directory: URL, fetch: @escaping (FilterSubscription) async throws -> Response,
         validate: @escaping (String) async throws -> Void,
         persist: (([FilterSubscription]) throws -> Void)? = nil,
         transaction: ((String, [FilterSubscription]) async throws -> Void)? = nil, changed: @escaping () -> Void = {}, deferLoad: Bool = false,
         defaults: UserDefaults? = nil) {
        self.fetch = fetch; self.validate = validate; self.defaults = defaults
        if let persist { self.persist = { try persist($0) } }
        else {
            self.persist = { items in
                let admission = ICloudApplyContext.admission
                try await Task.detached(priority: .utility) {
                    try admission?.check()
                    try Self.write(items, directory: directory, admission: admission)
                }.value
            }
        }
        self.changed = changed; self.transaction = transaction
        if deferLoad { loading = Task.detached(priority: .utility) { try Self.read(directory: directory) } }
        else {
            do { items = try Self.read(directory: directory) }
            catch { loadFailed = true; storageError = error.localizedDescription }
        }
    }

    private func finishLoading() async {
        guard let loading else { return }
        do { items = try await loading.value }
        catch { loadFailed = true; storageError = error.localizedDescription }
        self.loading = nil
    }

    private func remember() {
        let lists = items.map { [$0.id.uuidString, $0.url.absoluteString] }
        guard let defaults, defaults.array(forKey: Self.backupKey) as? [[String]] ?? [] != lists else { return }
        defaults.set(lists, forKey: Self.backupKey)
    }

    /// The lists of a backup restored here that this Mac does not have. It takes none away: another
    /// Mac may have added one since, and iCloud would take it from there too.
    package func adoptRestored() async {
        guard let defaults, let lists = defaults.array(forKey: Self.restoredKey) as? [[String]] else { return }
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        guard !loadFailed else { return }
        var candidate = items
        for list in lists where list.count == 2 {
            guard let id = UUID(uuidString: list[0]), let url = URL(string: list[1]), Self.usable(url),
                  !candidate.contains(where: { $0.id == id || $0.url == url }) else { continue }
            candidate.append(FilterSubscription(id: id, url: url))
        }
        do {
            if candidate != items { try await persist(candidate); items = candidate; storageError = nil }
            defaults.removeObject(forKey: Self.restoredKey)
        } catch { storageError = error.localizedDescription }
    }

    private static func usable(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil && url.fragment == nil
    }

    package func iCloudSnapshot() async throws -> [FilterSubscription] {
        await gate.acquire(); defer { gate.release() }
        await finishLoading()
        guard !loadFailed, storageError == nil else { throw BlockerFiles.Failure(storageError ?? "Filter subscriptions need recovery.") }
        return items
    }

    /// Merges individual subscriptions without fetching remote URLs or replacing the
    /// document. Compilation and durability use the existing subscription transaction.
    package func mergeICloudSubscription(_ item: FilterSubscription?, deleting id: UUID) async throws {
        try await modifyICloudSubscription(id) { _ in item }
    }

    /// Resolve a portable field patch against the latest accepted source under the
    /// same gate as fetch/compile. A snapshot taken before acquisition is insufficient.
    package func modifyICloudSubscription(_ id: UUID,
                                 update: @escaping @Sendable (FilterSubscription?) throws -> FilterSubscription?) async throws {
        let admission = ICloudApplyContext.admission
        try ICloudApplyContext.check()
        await gate.acquire(); defer { gate.release() }
        try admission?.check()
        await finishLoading()
        try admission?.check()
        guard !loadFailed else { throw BlockerFiles.Failure(storageError ?? "Filter subscriptions need recovery.") }
        let current = items.first { $0.id == id }
        let value = try await Task.detached(priority: .utility) { try update(current) }.value
        try admission?.check()
        if let value, value.id != id { throw BlockerFiles.Failure("A synced subscription changed identity.") }
        var candidate = items
        if let index = candidate.firstIndex(where: { $0.id == id }) {
            if let value { candidate[index] = value } else { candidate.remove(at: index) }
        } else if let value { candidate.append(value) }
        guard candidate != items else { return }
        try await commit(candidate)
        items = candidate; storageError = nil; changed()
    }

    package func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.updateDue() }
        }
        timer?.tolerance = 360
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.updateDue() }
            }
        Task {
            await adoptRestored()
            await updateDue()
        }
    }

    /// EasyList's cookie notices, the list behind Settings' "Hide cookie banners". One id on
    /// every Mac, so iCloud merges the switch instead of adding the list twice.
    package nonisolated static let cookieBanners = FilterSubscription(
        id: UUID(uuidString: "7C0F3B52-6E1D-4D0B-9A3E-2B6C0A9D51E4")!,
        url: URL(string: "https://ublockorigin.github.io/uAssets/thirdparties/easylist-cookies.txt")!)
    package var cookieBannerList: FilterSubscription? { items.first { $0.url == Self.cookieBanners.url } }

    package func hideCookieBanners(_ on: Bool) async throws {
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        if !on { await removeLocked { $0.url == Self.cookieBanners.url } }
        else if cookieBannerList == nil { try await addLocked(Self.cookieBanners.url, id: Self.cookieBanners.id) }
    }

    package func add(_ url: URL) async throws {
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        try await addLocked(url, id: UUID())
    }

    private func addLocked(_ url: URL, id: UUID) async throws {
        guard !loadFailed else { throw BlockerFiles.Failure(storageError ?? "Restore the subscription store first.") }
        guard Self.usable(url) else {
            throw BlockerFiles.Failure("Use an HTTPS filter-list URL without a username, password, or fragment.")
        }
        guard !items.contains(where: { $0.url == url }) else { throw BlockerFiles.Failure("That URL is already subscribed.") }
        let item = FilterSubscription(id: id, url: url)
        let candidate = items + [item]
        try await persist(candidate)
        items = candidate; storageError = nil
        await updateLocked([item.id])
    }

    package func remove(_ id: UUID) async {
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        await removeLocked { $0.id == id }
    }

    private func removeLocked(_ unwanted: (FilterSubscription) -> Bool) async {
        guard !loadFailed else { return }
        do {
            let candidate = items.filter { !unwanted($0) }
            try await commit(candidate)
            items = candidate; storageError = nil
            changed()
        } catch { storageError = error.localizedDescription }
    }

    package func update(_ id: UUID) async {
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        await updateLocked([id])
    }

    package func updateDue(now: Date = Date(), force: Bool = false) async {
        await gate.acquire()
        defer { gate.release() }
        await finishLoading()
        await updateLocked(items.filter { force || $0.isDue(at: now) }.map(\.id))
    }

    private func updateLocked(_ ids: [UUID]) async {
        guard !loadFailed else { return }
        updating.formUnion(ids)
        defer { updating.subtract(ids) }
        // Each acceptance compiles every rule of every list, which takes WebKit seconds, so the
        // lists that changed share one. If they fail together, each is tried on its own.
        var changedLists: [FilterSubscription] = [], started: [FilterSubscription] = []
        for id in ids {
            if let updated = await fetchLocked(id, started: &started) { changedLists.append(updated) }
        }
        if changedLists.count > 1, (try? await accept(changedLists)) != nil { return }
        for updated in changedLists {
            do {
                // The one accepted before this took the attempts still running off the disk.
                if changedLists.count > 1 { try await persist(replacing(started)) }
                try await accept([updated])
                started.removeAll { $0.id == updated.id }
            } catch { await fail(updated.id, at: updated.lastAttempt, error, started: &started) }
        }
    }

    private func replacing(_ changes: [FilterSubscription]) -> [FilterSubscription] {
        items.map { item in changes.first { $0.id == item.id } ?? item }
    }

    private func accept(_ changes: [FilterSubscription]) async throws {
        let candidate = replacing(changes)
        // Never change in-memory accepted text or validators before the write succeeds.
        try await commit(candidate)
        items = candidate; storageError = nil
        changed()
    }

    private func fail(_ id: UUID, at attempt: Date?, _ error: any Error, started: inout [FilterSubscription]) async {
        guard var failed = items.first(where: { $0.id == id }) else { return }
        failed.lastAttempt = attempt
        failed.lastError = error.localizedDescription
        started.removeAll { $0.id == id }
        do { try await persist(replacing(started + [failed])); items = replacing([failed]); storageError = nil }
        catch { storageError = error.localizedDescription }
    }

    /// The list with its new text, still to be accepted, or nil when there is none: it failed,
    /// or is the text already in use, which needs no compile.
    /// `started`: the attempts on disk that have not ended, which every write here keeps there.
    private func fetchLocked(_ id: UUID, started: inout [FilterSubscription]) async -> FilterSubscription? {
        guard let accepted = items.first(where: { $0.id == id }) else { return nil }
        var updated = accepted
        updated.lastAttempt = Date()
        do {
            let response = try await fetch(accepted)
            if response.status == 304 {
                guard !accepted.text.isEmpty else { throw BlockerFiles.Failure("The server returned Not Modified before a working list was saved. Retry the update.") }
            } else {
                // Save the attempt before parsing, so an update that does not finish is retried
                // after the usual hour (`isDue` reads `lastAttempt` only beside an error).
                var attempt = accepted
                attempt.lastAttempt = updated.lastAttempt
                attempt.lastError = "The last update did not finish."
                started.append(attempt)
                try await persist(replacing(started))
                let conversion = try await Task.detached(priority: .utility) {
                    try Self.preparedResponse(response)
                }.value
                updated.text = conversion.0
                updated.report = conversion.1
                updated.etag = response.etag
                updated.lastModified = response.lastModified
            }
            updated.lastSuccess = Date(); updated.lastError = nil
            if updated.text != accepted.text { return updated }
            started.removeAll { $0.id == id }
            try await persist(replacing(started + [updated]))
            items = replacing([updated]); storageError = nil
        } catch {
            await fail(id, at: updated.lastAttempt, error, started: &started)
        }
        return nil
    }

    private func commit(_ candidate: [FilterSubscription]) async throws {
        let admission = ICloudApplyContext.admission
        let text = await Task.detached(priority: .utility) { candidate.map(\.text).joined(separator: "\n") }.value
        try admission?.check()
        if let transaction { try await transaction(text, candidate) }
        else { try await validate(text); try admission?.check(); try await persist(candidate) }
    }

    package nonisolated static func usableText(_ response: Response) throws -> String {
        try preparedResponse(response).0
    }

    private nonisolated static func preparedResponse(_ response: Response) throws -> (String, BlockerReport) {
        guard response.status == 200 else { throw BlockerFiles.Failure("Filter server returned HTTP \(response.status).") }
        guard response.text.utf8.count <= BlockerFiles.sourceByteLimit else { throw BlockerFiles.Failure("Filter list exceeds the 8 MB limit.") }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard balancedConditionals(text) else { throw BlockerFiles.Failure("Filter list contains unbalanced conditional directives. Previous rules remain active.") }
        guard text.utf8.count <= 8 * 1024 * 1024 else { throw BlockerFiles.Failure("Filter list exceeds the 8 MB limit.") }
        guard !text.isEmpty, !text.lowercased().contains("<html"), !text.lowercased().contains("<!doctype html"),
              !text.contains("\0") else {
            throw BlockerFiles.Failure("The response is not a usable UTF-8 filter list. Previous rules remain active.")
        }
        let conversion = try Blocker.convertBoundedSources([text])
        guard conversion.rules > 0 else { throw BlockerFiles.Failure("The response contains no usable filter rules. Previous rules remain active.") }
        return (text, conversion.report)
    }

    private nonisolated static func balancedConditionals(_ text: String) -> Bool {
        var depth = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("!#if") { depth += 1 }
            else if line.hasPrefix("!#endif") { depth -= 1; if depth < 0 { return false } }
            else if line.hasPrefix("!#else"), depth == 0 { return false }
        }
        return depth == 0
    }

    nonisolated static func read(directory: URL) throws -> [FilterSubscription] {
        let file = directory.appendingPathComponent("subscriptions.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
            guard document.version == 1 else { throw BlockerFiles.Failure("Unsupported subscription storage version.") }
            return document.items
        } catch { throw BlockerFiles.Failure("Couldn’t read saved filter subscriptions. Restore subscriptions.json before changing subscriptions.") }
    }

    nonisolated static func write(_ items: [FilterSubscription], directory: URL, admission: ICloudAdmission? = nil) throws {
        let bytes = try JSONEncoder().encode(Document(items: items))
        try admission?.check()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try admission?.check()
        try bytes.write(to: directory.appendingPathComponent("subscriptions.json"), options: .atomic)
    }

    nonisolated static func request(for item: FilterSubscription) -> URLRequest {
        var request = URLRequest(url: item.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        if !item.text.isEmpty {
            if let etag = item.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let modified = item.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        }
        return request
    }

    /// Stream the body and stop at the 8 MB limit: the async URLSession calls never deliver
    /// a download delegate's progress, so a size check there or on the finished file comes too late.
    /// Use an ephemeral session: subscriptions don't send the browsing profile's cookies.
    nonisolated static func download(_ item: FilterSubscription) async throws -> Response {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: SecureFilterDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request(for: item))
        guard let http = response as? HTTPURLResponse, http.url?.scheme?.lowercased() == "https" else {
            throw BlockerFiles.Failure("Filter server did not return a secure HTTP response.")
        }
        if http.statusCode == 304 { return Response(status: 304) }
        guard http.statusCode == 200 else { throw BlockerFiles.Failure("Filter server returned HTTP \(http.statusCode).") }
        guard http.expectedContentLength <= Int64(BlockerFiles.sourceByteLimit) else {
            throw BlockerFiles.Failure("Filter list exceeds the 8 MB limit.")
        }
        let data = try await collect(bytes)
        guard let text = String(data: data, encoding: .utf8) else { throw BlockerFiles.Failure("Filter list is not UTF-8 text.") }
        return Response(status: 200, text: text, etag: http.value(forHTTPHeaderField: "ETag"),
                        lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
    }

    /// Gather at most `limit` bytes, failing as soon as one more arrives.
    nonisolated static func collect<S: AsyncSequence>(_ bytes: S, limit: Int = BlockerFiles.sourceByteLimit) async throws -> Data
        where S.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw BlockerFiles.Failure("Filter list exceeds the 8 MB limit.") }
            data.append(byte)
        }
        return data
    }
}

/// Refuse redirects to HTTP or embedded credentials before sending a request there.
private final class SecureFilterDownload: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else {
            completionHandler(nil); return
        }
        completionHandler(request)
    }
}
