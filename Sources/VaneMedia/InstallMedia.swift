import AppKit
import WebKit
import vane

extension MediaHooks {
    /// Called by `installFeatures()` before launch.
    package static func install() {
        notificationsAttach = { WebNotificationService.attach($0, $1) }
        notificationsCommitted = { WebNotificationService.committed($0) }
        notificationsPermissionChanged = { WebNotificationService.permissionChanged() }
        notificationsDrop = { WebNotificationService.drop(tabID: $0) }
        notificationsTerminating = { WebNotificationService.terminating() }
        notificationsClearAtLaunch = { WebNotificationService.clearAtLaunch() }
        extensionNotificationsAnswer = { operation, arguments, owner, name, wake in
            try await ExtensionNotificationService.answer(operation, arguments, owner: owner, name: name, wake: wake)
        }
        extensionNotificationsForget = { ExtensionNotificationService.forget(owner: $0) }
        favouriteLoader = { FavouriteWebLoader() }
        favouriteIdentity = { source, service in
            await FavouriteIdentityProbe.read(source, script: DOMFavouritePreviewAdapter(service: service).identityScript)
        }
        favouriteExtraction = { await FavouriteIdentityProbe.extraction($0, service: $1) }
        favouriteWarmup = { FavouritePreviewWarmupClock.shared.begin() }
        previewMeta = { PreviewMetadata.meta(from: $0) }
        faviconFetch = { await FaviconWork.fetch($0, session: $1) }
        faviconRedirect = { FaviconWork.redirect(from: $0, to: $1) }
        faviconImage = { FaviconWork.image(from: $0) }
        faviconArtwork = { FaviconWork.canonicalArtwork($0) }
        faviconPrune = { FaviconWork.prune(in: $0) }
        TabShareService.install()
    }
}
