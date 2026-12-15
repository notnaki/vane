import SwiftUI

/// The locked-folder unlock page lives in VaneLockedFolders, which vane cannot import;
/// `LockedFoldersHooks.install()` there fills this at launch. Drawn only while a locked
/// folder's page is on screen, never on the normal page or sidebar path.
@MainActor package enum LockedFoldersHooks {
    package static var lockedPage: (Folder) -> AnyView = { _ in AnyView(EmptyView()) }
}
