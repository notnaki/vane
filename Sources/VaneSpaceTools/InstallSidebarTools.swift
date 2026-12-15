import SwiftUI
import vane

extension SidebarToolsHooks {
    /// Called by `installFeatures()` (VaneApp) before launch and by the test bundle.
    package static func install() {
        folderIcons = { store, folder, shape in
            AnyView(FolderIconsPopover(store: store, folder: folder, shape: shape))
        }
        createSpaceForm = { store in AnyView(CreateSpaceFormView(store: store)) }
    }
}
