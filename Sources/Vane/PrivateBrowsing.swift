import Foundation

/// All private stores participate, including Little Vane, Peek and popup windows.
/// The store registry calls this only when its last private context is removed.
@MainActor enum PrivateBrowsing {
    static func endSession() {
        DownloadLibrary.endPrivateSession()
        TidyTitles.forget(Profile.incognito.id)
        DeveloperMode.clearPrivateState()
        ActAsChrome.endPrivateSession()
        SettingsHooks.closePrivateWebsiteData()
        Blocker.endPrivateSession()
        Previews.shared.endPrivateSession()
        Peek.forgetPrivate()
        _ = Favicons.forget(Profile.incognito.id)
        Store.forget(Profile.incognito.id)   // in-memory history and bookmarks
    }
}
