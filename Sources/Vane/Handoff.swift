import AppKit
import VaneCore

/// The page in front, offered to your other devices through macOS's own Handoff, and a page
/// one of them hands over. The switch is macOS's: System Settings ▸ General ▸ AirDrop & Handoff.
@MainActor package enum Handoff {
    /// The address to offer. nil offers nothing: a private window, a page in a Touch ID folder
    /// (unlocked or not), or anything but a web page.
    static func page(in store: TabStore, tab: Tab?) -> URL? {
        guard !store.isPrivate, let tab, let url = webPage(tab.currentURL),
              !store.isTabProtected(tab.id) else { return nil }
        guard url.user != nil || url.password != nil else { return url }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.user = nil
        parts?.password = nil
        return parts?.url
    }

    /// `NSUserActivity.webpageURL` throws an Objective-C exception for any other scheme.
    private static func webPage(_ url: URL?) -> URL? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// AppKit makes a window's activity the current one while the window is main, and drops it
    /// with the window.
    static func offer(_ page: URL?, from window: NSWindow?) {
        guard let window, window.userActivity?.webpageURL != page else { return }
        window.userActivity = page.map {
            let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
            activity.webpageURL = $0
            return activity
        }
    }

    /// The page another device handed over. Any app can make an activity, so only a web page counts.
    package static func received(_ activity: NSUserActivity) -> URL? {
        activity.activityType == NSUserActivityTypeBrowsingWeb ? webPage(activity.webpageURL) : nil
    }
}
