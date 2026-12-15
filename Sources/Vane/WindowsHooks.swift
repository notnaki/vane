import Foundation

/// The auxiliary windows (About, History, Bookmarks, Report a Problem) live in VaneWindows,
/// which vane cannot import; `WindowsHooks.install()` there fills these at launch. All are
/// menu and command actions, never per frame.
@MainActor package enum WindowsHooks {
    package static var showAbout: () -> Void = {}
    package static var showHistory: (_ profileID: UUID) -> Void = { _ in }
    package static var showBookmarks: (_ profileID: UUID) -> Void = { _ in }
    package static var refreshBookmarks: (_ profileID: UUID) -> Void = { _ in }
    package static var showIssueReport: (_ origin: TabStore?) -> Void = { _ in }
    /// The first-launch welcome, in the main window. False when nothing was shown.
    package static var presentWelcome: () -> Bool = { false }
}
