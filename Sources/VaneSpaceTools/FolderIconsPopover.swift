import SwiftUI
import vane

/// Arc's "Change Icon": the same grid a Space picks from, plus a field for an emoji.
///
/// ponytail: no emoji browser of our own. The field is one character wide and macOS's own
/// picker (⌃⌘Space) is the browser — shipping a second one would mean bundling an emoji
/// catalogue to search, which is a data file, not a feature.
struct FolderIconsPopover: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var store: TabStore
    let folder: Folder
    /// See `FolderNameField.shape` (vane).
    let shape: ReferenceWritableKeyPath<TabStore, Pins>
    @State private var emoji = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Look.rowHeight), spacing: 6),
                                     count: 6), spacing: 6) {
                ForEach([Folder.defaultIcon] + Spaces.icons, id: \.self) { name in
                    Button { pick(name) } label: { tile(name) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(name == Folder.defaultIcon ? "Default folder" : name.symbolWords)
                        .accessibilityAddTraits(folder.icon == name ? [.isButton, .isSelected]
                                                                    : .isButton)
                }
            }
            HStack(spacing: 8) {
                TextField("Emoji", text: $emoji)
                    .textFieldStyle(.plain)
                    .font(Look.text)
                    .frame(width: Look.rowHeight)
                    .padding(.horizontal, 8)
                    .frame(height: Look.rowHeight)
                    .background(chromeTheme.pillFill, in: .rect(cornerRadius: Look.pillRadius))
                    .onSubmit { pickEmoji() }
                    .accessibilityLabel("Folder emoji")
                Text("Control-Command-Space for the emoji picker.")
                    .font(Look.caption)
                    .foregroundStyle(Look.inkTertiary)
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder icon")
    }

    private func tile(_ name: String) -> some View {
        Group {
            if name == Folder.defaultIcon, Look.mac {
                MacFolderIcon()
                    .frame(width: Look.tileIcon, height: Look.tileIcon)
            } else if name == Folder.defaultIcon {
                FolderIcon(open: false)
                    .frame(width: Look.tileIcon, height: Look.tileIcon)
            } else {
                Image(systemName: name).font(Look.icon)
            }
        }
        .frame(width: Look.rowHeight, height: Look.rowHeight)
        .background(folder.icon == name ? chromeTheme.selected : .clear,
                    in: .rect(cornerRadius: Look.pillRadius))
    }

    /// One emoji, so neither a letter nor a pasted sentence can become a folder's glyph.
    private func pickEmoji() {
        guard let first = emoji.first, let icon = Spaces.emojiIcon(String(first)) else { return }
        pick(icon)
    }

    private func pick(_ icon: String) {
        store[keyPath: shape].edit(folder: folder.id) { $0.icon = icon }
        store.savePins()
        dismiss()
    }
}
