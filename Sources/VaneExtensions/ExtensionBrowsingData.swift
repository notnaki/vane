import WebKit
import vane

/// `chrome.browsingData` over the profile's website data (its `WKWebsiteDataStore`), history
/// and download list. Private windows keep their own data, which this never touches.
/// Saved passwords, form data, plugin data and server-bound certificates are left alone,
/// as Chrome ignores types it cannot clear: Vane keeps no form data or plugins, and an
/// extension may not empty the password manager. History removal keeps local recovery
/// points, as a partial clear in Settings does; downloads in progress stay, as in Chrome.
@MainActor enum ExtensionBrowsingDataAPI {
    nonisolated static let script = #"""
        if (declared.has('browsingData') && typeof api.browsingData?.remove !== 'function') {
          const remove = (options, types, callback) =>
            answer(done(ask('browsingData.remove', {options: JSON.parse(JSON.stringify(options ?? {})), types})), callback);
          const browsingData = {
            settings: callback => answer(ask('browsingData.settings'), callback),
            remove: (options, types, callback) => remove(options, JSON.parse(JSON.stringify(types ?? {})), callback)
          };
          for (const key of [\#(keys.map { "'\($0)'" }.joined(separator: ", "))])
            browsingData['remove' + key[0].toUpperCase() + key.slice(1)] = (options, callback) => remove(options, {[key]: true}, callback);
          Object.defineProperty(api, 'browsingData', {configurable: true, value: browsingData});
        }
        """#

    /// Chrome's data types with a `removeX` of their own.
    nonisolated static let keys = ["appcache", "cache", "cacheStorage", "cookies", "downloads", "fileSystems", "formData", "history",
                                   "indexedDB", "localStorage", "passwords", "pluginData", "serviceWorkers", "webSQL"]

    /// WebKit's types for each of Chrome's that live in the website data store.
    nonisolated static let website: [String: Set<String>] = [
        "appcache": [WKWebsiteDataTypeOfflineWebApplicationCache],
        "cache": [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
        "cacheStorage": [WKWebsiteDataTypeFetchCache],
        "cookies": [WKWebsiteDataTypeCookies],
        "fileSystems": [WKWebsiteDataTypeFileSystem],
        "indexedDB": [WKWebsiteDataTypeIndexedDBDatabases],
        "localStorage": [WKWebsiteDataTypeLocalStorage],
        "serviceWorkers": [WKWebsiteDataTypeServiceWorkerRegistrations],
        "webSQL": [WKWebsiteDataTypeWebSQLDatabases],
    ]
    nonisolated static let ignored: Set<String> = ["formData", "passwords", "pluginData", "serverBoundCertificates"]

    /// Whether a site's data (`record`, WebKit's registrable-domain name) belongs to `host`.
    nonisolated static func matches(_ record: String, host: String) -> Bool {
        let record = record.lowercased(), host = host.lowercased()
        return host == record || host.hasSuffix("." + record)
    }

    /// Whether a website data record (by WebKit's display name) is one `remove` clears. Chrome's
    /// default `originTypes` is the unprotected web: extension pages share this store and keep
    /// their data. `origins` lists the only hosts cleared, `excluded` the hosts kept.
    nonisolated static func removes(_ record: String, extensionHosts: Set<String>, origins: [String]?, excluded: [String]?) -> Bool {
        guard !extensionHosts.contains(record.lowercased()) else { return false }
        if let origins { return origins.contains { matches(record, host: $0) } }
        return !(excluded ?? []).contains { matches(record, host: $0) }
    }

    /// The finished rows `chrome.downloads` shows, started at or after `since`. Rows it
    /// hides, such as Media's screenshots, are not the extension's to clear.
    static func forgetDownloads(in downloads: Downloads, since: Date) {
        for item in ExtensionDownloads.visible(downloads.items) where !item.status.isLive && item.started >= since {
            downloads.forget(item)
        }
    }

    static func answer(_ operation: String, _ arguments: [String: Any], profileID: UUID) async throws -> Any {
        if operation == "settings" {
            // What Vane's Clear Browsing Data dialog starts with: all of history.
            return ["options": ["since": 0],
                    "dataToRemove": Dictionary(uniqueKeysWithValues: keys.map { ($0, $0 == "history") }),
                    "dataRemovalPermitted": Dictionary(uniqueKeysWithValues: keys.map { ($0, !ignored.contains($0)) })]
        }
        guard operation == "remove" else { throw ExtensionHost.Failure("Vane does not answer browsingData.\(operation).") }
        let options = arguments["options"] as? [String: Any] ?? [:]
        let chosen = Set((arguments["types"] as? [String: Any] ?? [:]).compactMap { $0.value as? Bool == true ? $0.key : nil })
        let since = Date(chromeTime: (options["since"] as? NSNumber)?.doubleValue ?? 0)
        let origins = options["origins"] as? [String], excluded = options["excludeOrigins"] as? [String]
        guard origins == nil || excluded == nil else {
            throw ExtensionHost.Failure("Don't set both 'origins' and 'excludeOrigins' in RemovalOptions.")
        }
        let hosts = { (list: [String]?) in try list.map { try $0.map { origin in
            guard let host = URL(string: origin)?.host, !host.isEmpty else { throw ExtensionHost.Failure("Invalid origin: \(origin)") }
            return host
        } } }
        let only = try hosts(origins), kept = try hosts(excluded), filtered = origins != nil || excluded != nil
        // Without `originTypes` Chrome clears the unprotected web only; with it, only the types set.
        let web = (options["originTypes"] as? [String: Any]).map { $0["unprotectedWeb"] as? Bool == true } ?? true
        if filtered, !chosen.subtracting(website.keys).subtracting(ignored).isEmpty {
            throw ExtensionHost.Failure("At least one data type doesn't support filtering by origin.")
        }
        if chosen.contains("history") {
            let history = Store.store(for: profileID)
            guard history.clearHistory(since: since.timeIntervalSince1970 > 0 ? since : nil), await history.flushPendingWrites() else {
                throw ExtensionHost.Failure(history.lastHistoryError ?? "Browsing history could not be cleared.")
            }
        }
        if chosen.contains("downloads") {
            forgetDownloads(in: Downloads.manager(for: profileID), since: since)
        }
        var types = chosen.reduce(into: Set<String>()) { $0.formUnion(website[$1] ?? []) }
        guard web, !types.isEmpty else { return NSNull() }
        let store = ProfileManager.dataStore(for: profileID)
        FavouritePreviews.shared.beginClearing(profileID: profileID)
        defer { FavouritePreviews.shared.endClearing(profileID: profileID) }
        // Cookies and the HTTP cache are the web's alone, so they keep `since`.
        let timed = types.intersection([WKWebsiteDataTypeCookies, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache])
        if !filtered, !timed.isEmpty {
            await store.removeData(ofTypes: timed, modifiedSince: since)
            types.subtract(timed)
            guard !types.isEmpty else { return NSNull() }
        }
        // WebKit can remove by record or by date, not both, and only by record can it spare
        // extension pages' storage. So a timed removal leaves site storage alone rather than
        // wipe every site's, of any age. WebKit files data by registrable domain, so an origin
        // takes its whole site.
        // ponytail: storage only for "all time"; per-record dates if WebKit ever exposes them.
        // Cookies and caches of sites named in `origins` go whatever their age, as WebKit can't
        // date them per site. `excludeOrigins` with `since` would take every other site's of any
        // age, far more than asked, so that removes nothing.
        if since.timeIntervalSince1970 > 0 {
            guard only != nil else { return NSNull() }
            types.formIntersection(timed)
        }
        guard !types.isEmpty else { return NSNull() }
        let extensionHosts = ExtensionHost.host(for: profileID).extensionHosts
        let records = await store.dataRecords(ofTypes: types).filter {
            removes($0.displayName, extensionHosts: extensionHosts, origins: only, excluded: kept)
        }
        await store.removeData(ofTypes: types, for: records)
        return NSNull()
    }
}
