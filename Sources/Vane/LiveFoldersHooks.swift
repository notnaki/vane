// Hooks the VaneLiveFolders module fills (`LiveFoldersHooks.install()`); see docs/agents/modules.md.
// All are user actions, window open/close, tab close, navigation to `vane://oauth/github`, or
// folder edits, never per frame. What the sidebar draws is `LiveFoldersState`, read directly.
import SwiftUI

@MainActor package enum LiveFoldersHooks {
    /// "New/Edit Live Folder…" (`LiveFolderSheet`); `editing` is nil for a new folder.
    package static var sheet: (_ store: TabStore, _ editing: Folder?) -> AnyView = { _, _ in
        AnyView(EmptyView())
    }
    /// "New Live Folder…": make it, send the user to GitHub, or show the sheet
    /// (`LiveFolders.route`).
    package static var askForLiveFolder: (_ store: TabStore, _ kind: LiveKind, _ sheet: () -> Void) -> Void = { _, _, _ in }
    /// The `vane://oauth/github` redirect, caught in `decidePolicyFor` (`LiveFolders.finish`).
    package static var finish: (_ profileID: UUID, _ redirect: URL, _ tab: Tab, _ isMainFrame: Bool) -> Void = { _, _, _, _ in }
    /// A tab closed: if it was the consent page, the sign-in is abandoned (`forget(authTab:)`).
    package static var forgetAuthTab: (_ profileID: UUID, _ tab: Tab.ID) -> Void = { _, _ in }
    /// A window of the profile opened: start the refresh clock (`LiveFolders.begin`).
    package static var begin: (_ profileID: UUID) -> Void = { _ in }
    /// The profile's last window closed: stop the clock (`LiveFolders.forget(_:)`).
    package static var forgetProfile: (_ profileID: UUID) -> Void = { _ in }
    /// A live folder was unfolded (`LiveFolders.expanded`).
    package static var expanded: (_ profileID: UUID, _ folder: UUID) -> Void = { _, _ in }
    /// "Refresh Now", and the refresh after making or editing a folder (`LiveFolders.refreshNow`).
    package static var refreshNow: (_ profileID: UUID, _ folder: UUID) -> Void = { _, _ in }
    /// "Stop Keeping Filled" (`LiveFolders.stopKeepingFilled`).
    package static var stopKeepingFilled: (_ profileID: UUID, _ folder: UUID, _ saying: Bool) -> Void = { _, _, _ in }
    /// A live folder was deleted (`LiveFolders.forget(folder:)`).
    package static var forgetFolder: (_ profileID: UUID, _ folder: UUID) -> Void = { _, _ in }
}
