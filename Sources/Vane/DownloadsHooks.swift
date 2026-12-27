import Foundation
import WebKit

// Hooks into VaneDownloads, filled by `DownloadsHooks.install()` there. See docs/agents/modules.md.
// The transfers, their WKDownload delegate callbacks and the rows views read stay in
// Downloads.swift. These run on a user action, a transfer callback, a throttled save (at
// most once a second) or quit, never per frame. The defaults do nothing, so an uninstalled
// hook can neither load nor overwrite the saved list.
@MainActor package enum DownloadsHooks {
    // The list on disk (Sources/VaneDownloads/DownloadsPersistence.swift).
    package static var load: (Downloads) -> Void = { _ in }
    package static var save: (Downloads) -> Void = { _ in }
    package static var clear: (Downloads) -> Void = { _ in }
    // Destination checks and the Finder (Sources/VaneDownloads/DownloadsFinder.swift).
    package static var refreshMissing: (Downloads) -> Void = { _ in }
    package static var open: (Downloads, Downloads.Item) -> Void = { _, _ in }
    package static var reveal: (Downloads, Downloads.Item) -> Void = { _, _ in }
    // Pause, resume and retry (Sources/VaneDownloads/DownloadsResume.swift).
    package static var pause: (Downloads, Downloads.Item) -> Void = { _, _ in }
    package static var resume: (Downloads, Downloads.Item) -> Bool = { _, _ in false }
    package static var retry: (Downloads, Downloads.Item) -> Bool = { _, _ in false }
    package static var pauseAll: (Downloads) -> Void = { _ in }
    // Where a download goes and its finished file (Sources/VaneDownloads/DownloadsDestination.swift).
    // Once per download (WebKit's delegate callbacks, which stay in Downloads.swift), or on
    // a Settings folder change. Uninstalled, a download is refused rather than misplaced.
    package static var decideDestination: (Downloads, WKDownload, URLResponse, String,
                                           @escaping @MainActor (URL?) -> Void) -> Void = { _, _, _, _, done in done(nil) }
    package static var didFinish: (Downloads, WKDownload) -> Void = { _, _ in }
    /// The document in WebKit's PDF viewer: its bytes, name, address and page.
    package static var savePDF: (Downloads, Data, String, URL?, WKWebView) -> Void = { _, _, _, _, _ in }
    /// Read once per manager, at init: the worker-side destination check.
    package static var inspectDestination: @Sendable (Downloads.DestinationRequest) -> Downloads.DestinationResult = {
        Downloads.DestinationResult(request: $0, unavailable: true)
    }
    package static var backfillCachedRows: (_ id: UUID, _ folder: URL, _ grant: Data) -> Void = { _, _, _ in }
    package static var backfillPersistedRows: (_ id: UUID, _ directory: URL, _ folder: URL, _ grant: Data) -> Void = { _, _, _, _ in }
}
