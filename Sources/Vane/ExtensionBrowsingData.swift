import WebKit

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
        let filter = try (origins ?? excluded).map { list in try list.map { origin in
            guard let host = URL(string: origin)?.host, !host.isEmpty else { throw ExtensionHost.Failure("Invalid origin: \(origin)") }
            return host
        } }
        if filter != nil, !chosen.subtracting(website.keys).subtracting(ignored).isEmpty {
            throw ExtensionHost.Failure("At least one data type doesn't support filtering by origin.")
        }
        if chosen.contains("history") {
            let history = Store.store(for: profileID)
            guard history.clearHistory(since: since.timeIntervalSince1970 > 0 ? since : nil), await history.flushPendingWrites() else {
                throw ExtensionHost.Failure(history.lastHistoryError ?? "Browsing history could not be cleared.")
            }
        }
        if chosen.contains("downloads") {
            let downloads = Downloads.manager(for: profileID)
            for item in downloads.items where !item.status.isLive && item.started >= since { downloads.forget(item) }
        }
        let types = chosen.reduce(into: Set<String>()) { $0.formUnion(website[$1] ?? []) }
        guard !types.isEmpty else { return NSNull() }
        let store = ProfileManager.dataStore(for: profileID)
        FavouritePreviews.shared.beginClearing(profileID: profileID)
        defer { FavouritePreviews.shared.endClearing(profileID: profileID) }
        if let filter {
            // ponytail: WebKit files data by registrable domain, so an origin takes its whole
            // site, and a filtered removal ignores `since`.
            let records = await store.dataRecords(ofTypes: types).filter { record in
                filter.contains { matches(record.displayName, host: $0) } == (origins != nil)
            }
            await store.removeData(ofTypes: types, for: records)
        } else {
            await store.removeData(ofTypes: types, modifiedSince: since)
        }
        return NSNull()
    }
}
