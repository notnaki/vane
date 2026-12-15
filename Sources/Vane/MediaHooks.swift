import AppKit
import WebKit

/// Web and extension notifications, favicon fetching and decoding, link-preview metadata and
/// favourite-preview loading live in VaneMedia, which vane cannot import; `MediaHooks.install()`
/// there fills these at launch. All run on navigation, permission, tab-closing, launch/quit or
/// background paths, never per frame: the sidebar's rows, the media tray and Picture in Picture
/// stay in vane and call none of them.
@MainActor package enum MediaHooks {
    package static var notificationsAttach: (_ tab: Tab, _ web: WKWebView) -> Void = { _, _ in }
    package static var notificationsCommitted: (_ tab: Tab) -> Void = { _ in }
    package static var notificationsPermissionChanged: () -> Void = {}
    package static var notificationsDrop: (_ tabID: UUID) -> Void = { _ in }
    package static var notificationsTerminating: () -> Void = {}
    package static var notificationsClearAtLaunch: () -> Void = {}
    package static var extensionNotificationsAnswer: @MainActor (_ operation: String, _ arguments: [String: Any], _ owner: String,
                                                      _ name: String, _ wake: (@MainActor () -> Void)?) async throws -> Any
        = { operation, _, _, _, _ in throw ExtensionHost.Failure("Vane does not answer \(operation).") }
    package static var extensionNotificationsForget: (_ owner: String) -> Void = { _ in }
    /// Favourite previews: the hidden-page loader, and the account and list reads of a live
    /// favourite's page. Run in `FavouritePreviews`' request tasks after a hover dwell.
    package static var favouriteLoader: @MainActor () -> any FavouritePreviewLoading = { NoFavouritePreviewLoader() }
    package static var favouriteIdentity: @MainActor (_ source: WKWebView, _ service: FavouritePreviewService) async -> String?
        = { _, _ in nil }
    package static var favouriteExtraction: @MainActor (_ source: WKWebView, _ service: FavouritePreviewService) async
        -> FavouritePreviewResult = { _, _ in .unavailable }
    /// Starts the five-minute background warming clock; once, when the first window is up.
    package static var favouriteWarmup: () -> Void = {}
    /// Link-preview `<head>` parsing, once per previewed page, on a detached task. Set once
    /// at launch before any preview exists, so reading it off the main actor is safe.
    /// Favicon fetching, decoding and disk pruning (`Favicons`): only inside fetch and
    /// decode tasks, never in a row's body, which reads the memory cache in vane.
    nonisolated(unsafe) package static var faviconFetch: @Sendable (_ url: URL, _ session: URLSession) async -> Data?
        = { _, _ in nil }
    nonisolated(unsafe) package static var faviconRedirect: @Sendable (_ source: URL?, _ request: URLRequest) -> URLRequest?
        = { _, _ in nil }
    nonisolated(unsafe) package static var faviconImage: @Sendable (_ data: Data) -> NSImage? = { _ in nil }
    nonisolated(unsafe) package static var faviconArtwork: @Sendable (_ image: NSImage) -> Data? = { _ in nil }
    nonisolated(unsafe) package static var faviconPrune: @Sendable (_ directory: URL) -> Void = { _ in }
    nonisolated(unsafe) package static var previewMeta: @Sendable (_ html: String) -> Previews.Meta = { _ in Previews.Meta() }
}

/// Web notifications (VaneMedia's `WebNotificationService`), reached from tab and permission paths.
@MainActor package enum WebNotifications {
    /// From `Tab.attach`, on each fresh web view.
    static func attach(_ tab: Tab, _ web: WKWebView) { MediaHooks.notificationsAttach(tab, web) }
    /// Each commit gets the current answer.
    static func committed(_ tab: Tab) { MediaHooks.notificationsCommitted(tab) }
    /// A Notifications answer changed (or every answer was reset).
    package static func permissionChanged() { MediaHooks.notificationsPermissionChanged() }
    /// A closed tab's notifications go with it.
    static func drop(tabID: UUID) { MediaHooks.notificationsDrop(tabID) }
    /// Private tabs' notifications must not outlive the app (`AppLifecycle`).
    static func terminating() { MediaHooks.notificationsTerminating() }
    /// Launch clears every web and extension notification an earlier run left.
    package static func clearAtLaunch() { MediaHooks.notificationsClearAtLaunch() }
}

/// `chrome.notifications` for extensions (VaneMedia's `ExtensionNotificationService`).
@MainActor package enum ExtensionNotifications {
    package static func answer(_ operation: String, _ arguments: [String: Any], owner: String, name: String,
                               wake: (@MainActor () -> Void)? = nil) async throws -> Any {
        try await MediaHooks.extensionNotificationsAnswer(operation, arguments, owner, name, wake)
    }

    /// An unloaded extension's notifications go with it.
    static func forget(owner: String) { MediaHooks.extensionNotificationsForget(owner) }
}
