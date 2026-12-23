import Foundation
import vane
import VaneCore

/// `chrome.history` and `chrome.topSites` over the profile's history. Vane keeps visits,
/// not Chrome's URL table: a page's `id` is its first remaining visit's, every visit is a
/// `link` with no referrer, and `typedCount` is 0. Only web pages are history, as in the
/// address bar. Removing history leaves local recovery points alone: an extension cannot
/// wipe Vane's backups. `topSites` is the 20 most-visited pages.
@MainActor enum ExtensionHistoryAPI {
    nonisolated static let script = #"""
        if (declared.has('history') && typeof api.history?.search !== 'function') {
          const on = feed('history.watch');
          const call = (op, args = {}) => on.settled().then(() => ask('history.' + op, args));
          Object.defineProperty(api, 'history', {configurable: true, value: {
            search(query, callback) { return answer(call('search', JSON.parse(JSON.stringify(query ?? {}))), callback); },
            getVisits(details, callback) { return answer(call('visits', {url: details?.url}), callback); },
            addUrl(details, callback) { return answer(done(call('add', {url: details?.url})), callback); },
            deleteUrl(details, callback) { return answer(done(call('deleteUrl', {url: details?.url})), callback); },
            deleteRange(range, callback) { return answer(done(call('deleteRange', {startTime: range?.startTime, endTime: range?.endTime})), callback); },
            deleteAll(callback) { return answer(done(call('deleteAll')), callback); },
            onVisited: on('onVisited'), onVisitRemoved: on('onVisitRemoved')
          }});
        }
        if (declared.has('topSites') && typeof api.topSites?.get !== 'function')
          define(api, 'topSites', {get(callback) {
            if (arguments.length > 1 || (callback !== undefined && typeof callback !== 'function'))
              throw new TypeError('topSites.get accepts only an optional callback.');
            return answer(ask('topSites.get'), callback);
          }});
        """#

    /// A URL as Chrome and WebKit write it, which is how pages are stored: `HTTPS://Example.com`
    /// is `https://example.com/`. For bookmarks too.
    nonisolated static func normalized(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let host = parts.encodedHost, !host.isEmpty else { return url }
        parts.scheme = parts.scheme?.lowercased()
        parts.encodedHost = host.lowercased()
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.url ?? url
    }
    nonisolated static func normalized(_ url: String) -> String { URL(page: url).map { normalized($0).absoluteString } ?? url }

    nonisolated static func item(_ page: HistoryPage) -> [String: Any] {
        ["id": String(page.id), "url": page.url, "title": page.title, "lastVisitTime": page.last.chromeTime,
         "visitCount": page.count, "typedCount": 0]
    }
}

@MainActor final class ExtensionHistory {
    private let store: Store
    private lazy var log = ExtensionEventLog { [weak self] in
        guard let self else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
    private var lastVisit: Int64 = 0
    private var observers: [NSObjectProtocol] = []

    init(store: Store) { self.store = store }

    private func url(_ arguments: [String: Any]) throws -> String {
        guard let text = arguments["url"] as? String, let url = URL(page: text), url.scheme != nil else {
            throw ExtensionHost.Failure("Invalid URL.")
        }
        return ExtensionHistoryAPI.normalized(url).absoluteString
    }

    private func time(_ value: Any?, _ name: String) throws -> Date {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite else { throw ExtensionHost.Failure("Invalid \(name).") }
        return Date(chromeTime: number)
    }

    private func written(_ done: Bool) throws -> Any {
        guard done else { throw ExtensionHost.Failure(store.lastHistoryError ?? "Vane could not change history.") }
        return NSNull()
    }

    func answer(_ operation: String, _ arguments: [String: Any]) async throws -> Any {
        switch operation {
        case "search":
            let words = (arguments["text"] as? String ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            let start = try arguments["startTime"].map { try time($0, "startTime") } ?? .now.addingTimeInterval(-86_400)
            let end = try arguments["endTime"].map { try time($0, "endTime") } ?? .distantFuture
            // Chrome's default is 100; 0 means no limit.
            let limit = (arguments["maxResults"] as? NSNumber)?.intValue ?? 100
            return await store.historyPages(words, from: start, to: end, limit: limit > 0 ? limit : .max).map(ExtensionHistoryAPI.item)
        case "visits":
            let url = try url(arguments)
            guard let page = store.historyPage(url) else { return [Any]() }
            return store.visits(to: url).map { visit -> [String: Any] in
                ["id": String(page.id), "visitId": String(visit.id), "visitTime": visit.at.chromeTime,
                 "referringVisitId": "0", "transition": "link", "isLocal": true]
            }
        case "add":
            let url = try url(arguments)
            guard let web = URL(string: url), ["http", "https"].contains(web.scheme?.lowercased()) else {
                throw ExtensionHost.Failure("Vane keeps only web pages in history.")
            }
            return try written(store.record(web, title: store.title(for: web) ?? ""))
        case "deleteUrl":
            return try written(store.forget(url: try url(arguments)))
        case "deleteRange":
            return try written(store.deleteVisits(from: try time(arguments["startTime"], "startTime"),
                                                  to: try time(arguments["endTime"], "endTime")))
        case "deleteAll":
            return try written(store.clearHistory(since: nil))
        default:
            throw ExtensionHost.Failure("Vane does not answer history.\(operation).")
        }
    }

    /// The first call starts noting visits (`onVisited`) and removals (`onVisitRemoved`).
    func watch(_ arguments: [String: Any]) async -> Any {
        if observers.isEmpty {
            lastVisit = store.lastVisitID()
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: Store.historyChanged, object: store, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.visited() }
                },
                center.addObserver(forName: Store.visitsRemoved, object: store, queue: .main) { [weak self] note in
                    let urls = note.userInfo?["urls"] as? [String]
                    MainActor.assumeIsolated { self?.removed(urls) }
                }
            ]
        }
        return await log.answer(arguments)
    }

    private func visited() {
        let visits = store.visits(after: lastVisit)
        // SQLite may hand a deleted newest row's id to the next visit: start again from the newest.
        guard let newest = visits.last?.id else { lastVisit = store.lastVisitID(); return }
        lastVisit = newest
        for visit in visits { if let page = store.historyPage(visit.url) { log.append(["onVisited", ExtensionHistoryAPI.item(page)]) } }
    }

    private func removed(_ urls: [String]?) {
        lastVisit = min(lastVisit, store.lastVisitID())
        log.append(["onVisitRemoved", ["allHistory": urls == nil, "urls": urls ?? []]])
    }
}
