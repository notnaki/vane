import SwiftUI
import vane

extension LockedFoldersHooks {
    @MainActor package static func install() {
        lockedPage = { AnyView(LockedFolderPage(folder: $0)) }
    }
}
