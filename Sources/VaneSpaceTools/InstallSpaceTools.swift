import SwiftUI
import vane

extension SpaceToolsHooks {
    /// Called by `installFeatures()` (VaneApp) before launch and by the test bundle.
    package static func install() {
        templatesSheet = { store, request in AnyView(SpaceTemplatesSheet(store: store, request: request)) }
        makeThemeEditor = { store, space, naming, canEdit, saveSpace in
            AnyView(ThemeEditor(store: store, space: space, naming: naming, canEdit: canEdit, saveSpace: saveSpace))
        }
        iconPicker = { current, pick in AnyView(SpaceIconPicker(current: current, pick: pick)) }
        siteControls = { tab in AnyView(SiteControlPopover(tab: tab)) }
        spaceIcons = { store, space in AnyView(SpaceIcons(store: store, space: space)) }
        deleteSpace = { SpaceActions.deleteSpace($0, in: $1) }
        deleteSpaceConfirmed = { SpaceActions.deleteSpaceConfirmed($0, in: $1) }
        moveSpace = { SpaceActions.moveSpace($0, to: $1, from: $2) }
        moveSpaceAsync = { await SpaceActions.moveSpaceAsync($0, to: $1, from: $2) }
        moveTab = { Spaces.moveTab($0, to: $1, as: $2, from: $3) }
        moveTabAsync = { await Spaces.moveTabAsync($0, to: $1, as: $2, from: $3) }
        deleteSpaceRecord = { Spaces.deleteSpace($0, in: $1) }
        deleteSpaceAsync = { await Spaces.deleteSpaceAsync($0, in: $1, authentication: $2) }
    }
}
