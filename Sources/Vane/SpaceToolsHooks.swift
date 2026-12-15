import SwiftUI

/// Space templates, the theme editor, the Space icon picker and the Site Controls popover
/// live in VaneSpaceTools, which vane cannot import; `SpaceToolsHooks.install()` there fills
/// these at launch. Each is sheet or popover content, built only while it is shown — never
/// per frame.
@MainActor package enum SpaceToolsHooks {
    package static var templatesSheet: (_ store: TabStore, _ request: WorkspaceSheetRequest) -> AnyView = { _, _ in AnyView(EmptyView()) }
    package static var makeThemeEditor: (_ store: TabStore, _ space: Space, _ naming: Bool,
                                         _ canEdit: @escaping () -> Bool, _ saveSpace: ((Space) -> Void)?) -> AnyView = { _, _, _, _, _ in AnyView(EmptyView()) }
    package static var iconPicker: (_ current: String, _ pick: @escaping (String) -> Void) -> AnyView = { _, _ in AnyView(EmptyView()) }
    package static var siteControls: (_ tab: Tab) -> AnyView = { _ in AnyView(EmptyView()) }
    /// The Space icon popover's content (VaneSpaceTools' `SpaceIcons`).
    package static var spaceIcons: (_ store: TabStore, _ space: Space) -> AnyView = { _, _ in AnyView(EmptyView()) }

    // Delete Space and Set Profile (VaneSpaceTools' `SpaceActions`): menu actions and the
    // browser smoke only. The defaults do nothing and report failure.
    package static var deleteSpace: (_ space: Space, _ store: TabStore) -> Void = { _, _ in }
    package static var deleteSpaceConfirmed: (_ space: Space, _ store: TabStore) -> Bool = { _, _ in false }
    package static var moveSpace: (_ space: Space, _ profile: Profile, _ store: TabStore) -> Void = { _, _, _ in }
    package static var moveSpaceAsync: @MainActor (_ space: Space, _ profile: Profile, _ store: TabStore) async -> Void = { _, _, _ in }
    /// `Spaces.move`/`moveAsync` and `Spaces.delete`/`deleteAsync` (`SpaceActions`): menu,
    /// drop and Settings actions, never per frame.
    package static var moveTab: (_ id: Tab.ID, _ space: UUID, _ kind: TabKind, _ from: TabStore) -> Void = { _, _, _, _ in }
    package static var moveTabAsync: @MainActor (_ id: Tab.ID, _ space: UUID, _ kind: TabKind, _ from: TabStore) async -> Void = { _, _, _, _ in }
    package static var deleteSpaceRecord: (_ id: UUID, _ profileID: UUID) -> Bool = { _, _ in false }
    package static var deleteSpaceAsync: @MainActor (_ id: UUID, _ profileID: UUID, FolderAuthentication) async -> Bool = { _, _, _ in false }

    /// `ThemeEditor`'s own defaults, so call sites read as they did.
    package static func themeEditor(store: TabStore, space: Space, naming: Bool = false,
                                    canEdit: @escaping () -> Bool = { true },
                                    saveSpace: ((Space) -> Void)? = nil) -> AnyView {
        makeThemeEditor(store, space, naming, canEdit, saveSpace)
    }
}
