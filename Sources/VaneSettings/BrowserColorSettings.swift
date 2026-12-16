import SwiftUI
import vane
import VaneSettingsKit

struct BrowserColorSettings: View {
    @ObservedObject var selection: SettingsSelection
    @Environment(\.colorScheme) private var browserScheme
    @Bindable private var themes = BrowserThemes.shared
    private var scheme: ColorScheme { selection.editingPalette ?? browserScheme }
    private var colors: Binding<BrowserColors> { themes.binding(for: scheme) }
    private var paletteName: String { scheme == .dark ? "Dark" : "Light" }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            SettingsCard {
                SettingsRow("Separate colors for Light and Dark") {
                    if themes.separate {
                        Text("Editing").font(Look.footnote).foregroundStyle(.secondary)
                        Picker("Palette to edit", selection: Binding(
                            get: { scheme },
                            set: { themes.finishPreview(); selection.editingPalette = $0 })) {
                            Text("Light").tag(ColorScheme.light)
                            Text("Dark").tag(ColorScheme.dark)
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                        .help("Edit colors without changing the browser’s appearance.")
                    }
                    Toggle("Separate colors for Light and Dark", isOn: $themes.separate)
                        .labelsHidden()
                        .help("Turning this off uses the Light palette for both modes.")
                }
            }
            sidebar
            SettingsCard {
                colorRow("Accent", hex: colors.accent, label: "Custom accent color")
                colorRow("Command bar", hex: colors.command, label: "Custom command bar tint")
            }
            SettingsCard(divided: false) {
                emptyPage
            }
        }
        .padding(.top, Look.inset * 2)
        .animation(Motion.reduced ? nil : Look.quick, value: themes.separate)
        .onAppear {
            if themes.separate && selection.editingPalette == nil { selection.editingPalette = browserScheme }
        }
        .onChange(of: themes.separate) {
            selection.editingPalette = themes.separate ? browserScheme : nil
        }
        .onDisappear { themes.finishPreview() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            themes.finishPreview()
        }
    }

    private var sidebar: some View {
        SettingsCard(divided: false) {
            HStack {
                Text("Sidebar colors").font(.headline)
                Spacer()
                Picker("Sidebar color source", selection: $themes.usesSpaceColors) {
                    Text("Global").tag(false)
                    Text("Per Space").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .help("This choice applies to every window in both Light and Dark.")
            }
            .padding(.horizontal, Look.cardInset).frame(minHeight: Look.settingsRow)
            Hairline()
            if themes.usesSpaceColors {
                HStack {
                    Text("Each Space keeps its sidebar color across windows.")
                        .font(Look.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    ManageSpacesButton()
                }.padding(.horizontal, Look.cardInset).frame(minHeight: Look.settingsRow)
            } else {
                SettingsRow(themes.separate ? "All Spaces · \(paletteName)" : "All Spaces") {
                    AppearancePalette(hex: colors.globalSwatch, customLabel: "Custom sidebar color",
                                      resetLabel: "Default", finish: themes.finishPreview)
                }
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: themes.usesSpaceColors)
    }

    private func colorRow(_ title: String, hex: Binding<String>, label: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(hex.wrappedValue.isEmpty ? sidebarSource : "Custom color for all Spaces")
                    .font(Look.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            AppearancePalette(hex: hex, customLabel: label, resetLabel: "Follow sidebar", finish: themes.finishPreview)
        }
        .padding(.horizontal, Look.cardInset).padding(.vertical, Look.inset)
    }

    private var sidebarSource: String {
        themes.usesSpaceColors ? "Follows each Space’s sidebar" : "Follows the global sidebar"
    }

    private var emptyPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow("Empty page") {
                Text(themes.usesSpaceColors ? "Match each Space’s sidebar" : "Match global sidebar")
                    .font(Look.footnote).foregroundStyle(.secondary)
                Toggle("Match sidebar color", isOn: Binding(
                    get: { !colors.wrappedValue.separateEmpty },
                    set: {
                        colors.separateEmpty.wrappedValue = !$0
                        themes.finishPreview()
                    })).labelsHidden()
            }
            Hairline()
            SettingsRow("Background for all Spaces") {
                AppearancePalette(hex: Binding(
                    get: { colors.wrappedValue.separateEmpty ? colors.wrappedValue.empty : "" },
                    set: { value in
                        var palette = colors.wrappedValue
                        palette.empty = value
                        palette.separateEmpty = true
                        colors.wrappedValue = palette
                    }),
                    customLabel: "Custom empty page color", resetLabel: "Neutral", finish: themes.finishPreview,
                    showsSelection: colors.wrappedValue.separateEmpty)
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: colors.wrappedValue.separateEmpty)
    }
}

extension BrowserThemes {
    func binding(for scheme: ColorScheme) -> Binding<BrowserColors> {
        let dark = scheme == .dark
        // A second control can be edited before the first adjustment settles.
        return Binding(get: { self.surface(dark: dark) }, set: { colors in
            self.previewColors(colors, dark: dark)
        })
    }
}
