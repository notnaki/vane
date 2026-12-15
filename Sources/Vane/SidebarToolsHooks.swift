import SwiftUI

/// Cold sidebar panels that live in VaneSpaceTools, which vane cannot import;
/// `SidebarToolsHooks.install()` there fills these at launch. Each is built only while it is
/// shown (a popover's content, or the Create a Space form) — never per frame.
@MainActor package enum SidebarToolsHooks {
    /// A folder's "Change Icon" popover content.
    package static var folderIcons: (_ store: TabStore, _ folder: Folder,
                                     _ shape: ReferenceWritableKeyPath<TabStore, Pins>) -> AnyView = { _, _, _ in AnyView(EmptyView()) }
    /// Arc's Create a Space form, in place of the sidebar's sections.
    package static var createSpaceForm: (_ store: TabStore) -> AnyView = { _ in AnyView(EmptyView()) }
}
