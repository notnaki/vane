import vane
import SwiftUI

struct WebFontSettings: View {
    @State private var editing = false

    var body: some View {
        Button("Customize Fonts…") { editing = true }
            .popover(isPresented: $editing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Website fonts").font(.headline)
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                        ForEach(WebFont.allCases, id: \.self) { font in
                            WebFontRow(font: font)
                        }
                    }
                    Text("Sites that specify their own fonts may look different.")
                        .font(Look.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
    }
}

private struct WebFontRow: View {
    let font: WebFont
    @AppStorage private var family: String
    @AppStorage private var size: Int

    init(font: WebFont) {
        self.font = font
        _family = AppStorage(wrappedValue: font.defaultFamily, font.familyKey, store: .vane)
        _size = AppStorage(wrappedValue: font.defaultSize, font.sizeKey, store: .vane)
    }

    private static let installed = NSFontManager.shared.availableFontFamilies
    private static let fixed = installed.filter {
        NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: 13)?.isFixedPitch == true
    }

    var body: some View {
        let families = font == .standard ? Self.installed : Self.fixed
        let choices = families.contains(font.defaultFamily) ? families : [font.defaultFamily] + families
        GridRow {
            Text(font.title)
            EditableFontChoice(label: font.title + " font", options: choices, value: family) { input in
                guard let match = choices.first(where: { $0.caseInsensitiveCompare(input) == .orderedSame })
                else { return family }
                family = match
                WebFont.updateOpenTabs(match, key: font.familyKey)
                return match
            }
            .frame(width: 210)
            .disabled(!font.supportsFamily)
            EditableFontChoice(label: font.title + " size", options: ["9", "10", "11", "12", "13", "14",
                "15", "16", "18", "20", "22", "24", "28", "32", "36", "48"], value: String(size)) { input in
                guard let number = Int(input), WebFont.sizes.contains(number) else { return String(size) }
                size = number
                WebFont.updateOpenTabs(number, key: font.sizeKey)
                return String(number)
            }
            .frame(width: 68)
            .disabled(!font.supportsSize)
            .help("Enter a size from 6 to 96")
        }
    }
}

/// Keep partial typing local to the field until Return, focus loss or a list selection.
private struct EditableFontChoice: NSViewRepresentable {
    let label: String
    let options: [String]
    let value: String
    let commit: (String) -> String

    func makeCoordinator() -> Coordinator { Coordinator(commit: commit) }

    func makeNSView(context: Context) -> NSComboBox {
        let box = NSComboBox()
        box.isEditable = true
        box.addItems(withObjectValues: options)
        box.numberOfVisibleItems = 10
        box.setAccessibilityLabel(label)
        box.delegate = context.coordinator
        return box
    }

    func updateNSView(_ box: NSComboBox, context: Context) {
        box.isEnabled = context.environment.isEnabled
        context.coordinator.commit = commit
        if box.currentEditor() == nil, box.stringValue != value { box.stringValue = value }
    }

    final class Coordinator: NSObject, NSComboBoxDelegate {
        var commit: (String) -> String
        init(commit: @escaping (String) -> String) { self.commit = commit }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let box = notification.object as? NSComboBox,
                  let choice = box.objectValueOfSelectedItem as? String else { return }
            box.stringValue = commit(choice)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let box = notification.object as? NSComboBox else { return }
            box.stringValue = commit(box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
