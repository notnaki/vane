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
    }
}
