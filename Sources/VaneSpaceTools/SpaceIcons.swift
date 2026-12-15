import SwiftUI
import vane

/// The sidebar shares its symbol and emoji picker with the theme editor.
struct SpaceIcons: View {
    let store: TabStore
    let space: Space
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SpaceIconPicker(current: space.icon ?? "cloud") { icon in
            var edited = space
            edited.icon = icon
            store.update(space: edited)
            dismiss()
        }
    }
}
