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
}
