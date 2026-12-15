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
        moveTab = { Spaces.moveTab($0, to: $1, as: $2, from: $3) }
        moveTabAsync = { await Spaces.moveTabAsync($0, to: $1, as: $2, from: $3) }
        deleteSpace = { Spaces.deleteSpace($0, in: $1) }
        deleteSpaceAsync = { await Spaces.deleteSpaceAsync($0, in: $1, authentication: $2) }
    }
}
