import AppKit
import SwiftUI
import WebKit
import vane

// MARK: - What "Clear Browsing Data" means

/// Chromium's Clear Browsing Data dialog, as much of it as Vane has data for: what to clear,
/// how far back, and the one place that knows which WebKit data types each checkbox stands
/// for. Everything here except `clear` itself is pure, so the mapping can be proved without
/// a data store — and the mapping is the part that silently does nothing when it is wrong.
@MainActor package enum BrowsingData {

    /// The WebKit data types each checkbox stands for.
    ///
    /// "Cookies and site data" is not just cookies: a site that has been logged out of by
    /// deleting its cookie and left holding its localStorage token has not been logged out
    /// of. Site-managed CacheStorage can also hold identifiers; HTTP resource caches
    /// remain separate because clearing them costs a slow reload.
    /// Device-ID salts and media licenses are per-site state too, so they go with it.
    package static func dataTypes(cookies: Bool, cache: Bool) -> Set<String> {
        var types: Set<String> = []
        if cookies {
            types.formUnion([
                WKWebsiteDataTypeCookies,
                "_WKWebsiteDataTypeCredentials",      // HTTP logins, private to WebKit
                WKWebsiteDataTypeLocalStorage,
                WKWebsiteDataTypeSessionStorage,
                WKWebsiteDataTypeIndexedDBDatabases,
                WKWebsiteDataTypeFileSystem,
                WKWebsiteDataTypeWebSQLDatabases,
                WKWebsiteDataTypeServiceWorkerRegistrations,
                WKWebsiteDataTypeFetchCache,
                WKWebsiteDataTypeHashSalt,
                WKWebsiteDataTypeMediaKeys,
            ])
        }
        if cache {
            types.formUnion([
                WKWebsiteDataTypeDiskCache,
                WKWebsiteDataTypeMemoryCache,
                WKWebsiteDataTypeFetchCache,
                WKWebsiteDataTypeOfflineWebApplicationCache,
            ])
        }
        return types
    }
}
