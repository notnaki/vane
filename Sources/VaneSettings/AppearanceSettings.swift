import vane
import VaneCore
import AppKit
import SwiftUI
import VaneSettingsKit

struct AppearancePane: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var selection: SettingsSelection
    @AppStorage(SidebarToolPreferences.arrowsKey, store: .vane) private var arrows = false
    @AppStorage(MainToolbar.enhancementsKey, store: .vane) private var toolbarEnhancements = false
    @AppStorage(MainToolbar.inlineAddressKey, store: .vane) private var inlineAddress = false
    @AppStorage(PaletteMode.frequentlyVisitedKey, store: .vane) private var frequentlyVisited = false
    private let themes = BrowserThemes.shared
    @AppStorage(Look.interfaceStyleKey, store: .vane) private var interfaceStyle = "default"
    @AppStorage(SpaceFooterPreferences.showIconsKey, store: .vane) private var showSpaceIcons = true
    @AppStorage(SpaceFooterPreferences.iconScaleKey, store: .vane) private var spaceIconScale = 1.0
    @AppStorage(TabRowGlyph.favouriteGoHomeKey, store: .vane) private var favouriteGoHome = true

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            let palette = themes.separate ? selection.editingPalette ?? scheme : scheme
            BrowserLookSettings()
            SettingsCard {
                Button {
                    selection.id = "appearanceColors"
                } label: {
                    SettingsRow("Colors", icon: "paintpalette.fill", tint: .pink) {
                        if let color = themes[palette == .dark].sidebarColor {
                            Circle().fill(color.color).frame(width: 14, height: 14)
                                .overlay(Circle().strokeBorder(.secondary.opacity(0.5)))
                                .accessibilityHidden(true)
                        }
                        Text(themes.usesSpaceColors ? "Per Space" : "Global").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(PageHoverStyle(outset: 0))
                .accessibilityLabel("Colors")
                .accessibilityValue(themes.usesSpaceColors ? "Per Space" : "Global")
                .help("Customize sidebar, accent, command bar and empty page colors")
                SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                    Picker("Interface style", selection: $interfaceStyle) {
                        Text("Default").tag("default")
                        Text("Streamlined").tag("streamlined")
                        Text("Mac").tag("mac")
                    }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: interfaceStyle) { Look.interfaceStyle.update(interfaceStyle) }
                        .help("Streamlined uses smaller sidebar text and tighter spacing in the sidebar and command bar. Mac adds Liquid Glass buttons, Finder's folder icon, system colours, and a roomier top row.")
                }
                GlassSurfaceSettings(mac: interfaceStyle == "mac")
                SettingsRow("Icon-only command bar actions", icon: "arrow.right.square", tint: .gray) { Toggle("Icon-only actions", isOn: $arrows).labelsHidden() }
                SettingsRow("Window Border", icon: "rectangle.inset.filled", tint: .blue) {
                    WindowBorderSettings(scheme: palette, themes: themes)
                }
                BackgroundSettings(scheme: palette, themes: themes)
                SettingsRow("Fonts", icon: "textformat", tint: .purple) {
                    WebFontSettings()
                }
            }
            HStack {
                Spacer()
                Button("Reset Mode, Colors and Border") {
                    selection.editingPalette = nil
                    themes.reset()
                    BrowserAppearance.system.apply()
                }
                .help("Go back to System mode, the default colors and the default window border. Saved Space themes stay intact.")
            }
            SettingsSection("Sidebar") {
                SidebarToolsSettings()
                SettingsCard {
                    SettingsRow("Space icons in the footer", icon: "square.grid.2x2.fill", tint: .purple) {
                        Toggle("Show Space icons in the footer", isOn: $showSpaceIcons).labelsHidden()
                            .help("Show every Space’s icon. Turn off to use dots for inactive Spaces.")
                    }
                    SettingsRow("Space icon size", icon: "textformat.size", tint: .purple) {
                        Slider(value: $spaceIconScale, in: SpaceFooterPreferences.iconScales, step: 0.1) {
                            Text("Space icon size")
                        } minimumValueLabel: {
                            Image(systemName: "circle.fill").font(.system(size: 6))
                        } maximumValueLabel: {
                            Image(systemName: "circle.fill").font(.system(size: 11))
                        }
                        .labelsHidden().frame(width: Look.settingsPicker)
                        .help("How large the Space icons and dots at the foot of the sidebar are drawn.")
                    }
                    SettingsRow("Back to Pinned URL button on favourites", icon: "arrow.uturn.backward", tint: .purple) {
                        Toggle("Show the Back to Pinned URL button on favourites", isOn: $favouriteGoHome).labelsHidden()
                            .help("Show a corner button on a favourite that has left its saved page. Back to Pinned URL stays in its right-click menu.")
                    }
                }
            }
            SettingsSection("Toolbar") {
                SettingsCard {
                    SettingsRow("Toolbar enhancements", icon: "macwindow", tint: .blue) {
                        Toggle("Toolbar enhancements", isOn: $toolbarEnhancements).labelsHidden()
                            .help("Add the Space switcher, pinned extensions, and page actions when View → Show Toolbar is on.")
                    }
                    SettingsRow("Edit address in the toolbar", icon: "pencil", tint: .blue) {
                        Toggle("Edit address in the toolbar", isOn: $inlineAddress).labelsHidden()
                            .help("Edit in place when View → Show Toolbar is on, even with enhancements off.")
                    }
                    SettingsRow("Show Frequently Visited", icon: "clock", tint: .blue) {
                        Toggle("Show Frequently Visited", isOn: $frequentlyVisited).labelsHidden()
                            .help("Show Favourites and Frequently Visited before typing in the address editor, wherever it opens.")
                            .onChange(of: frequentlyVisited) { _, enabled in
                                if !enabled { Task { await Store.discardFrequentSiteRankings() } }
                            }
                    }
                }
            }
            SettingsSection("Command Bar") { CommandBarSettings() }
            SettingsSection("Motion") {
                SettingsCard(divided: false) {
                    DataRow(icon: "waveform.path", tint: .blue, title: "UI Animations") {
                        selection.id = "animations"
                    }
                }
            }
            SettingsCard {
                AppIconSettings()
            }
        }
        .padding(.top, Look.inset * 2)
    }
}

private struct SidebarToolsSettings: View {
    @AppStorage(SidebarToolPreferences.countKey, store: .vane) private var counts = false
    @AppStorage(SidebarToolPreferences.sleepingKey, store: .vane) private var sleeping = false

    var body: some View {
        SettingsCard {
            SettingsRow("Show tab count next to Space name", icon: "number", tint: .purple) { Toggle("Show tab count", isOn: $counts).labelsHidden() }
            SettingsRow("Show moon on sleeping tabs", icon: "moon.fill", tint: .indigo) { Toggle("Show moon", isOn: $sleeping).labelsHidden() }
        }
    }
}

private struct BrowserLookSettings: View {
    @AppStorage(BrowserAppearance.key, store: .vane) private var appearance = BrowserAppearance.system

    var body: some View {
        SettingsCard(divided: false) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Browser defaults").font(.headline)
                    Text("Applies to all windows. A Space can override Light or Dark.")
                        .font(Look.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                modes
            }
            .padding(Look.cardInset)
        }
    }

    private var modes: some View {
        HStack(spacing: 10) {
            ForEach(BrowserAppearance.allCases, id: \.self) { mode in
                let selected = appearance == mode
                Button {
                    appearance = mode
                    mode.apply()
                } label: {
                    VStack(spacing: 4) {
                        preview(mode)
                            .frame(width: 80, height: 56)
                            .clipShape(.rect(cornerRadius: 8))
                            .padding(3)
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .opacity(selected ? 1 : 0)
                            }
                            .accessibilityHidden(true)
                        Text(mode.rawValue.capitalized)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(PageHoverStyle(outset: 0))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: appearance)
    }

    private func preview(_ mode: BrowserAppearance) -> some View {
        HStack(spacing: 0) {
            if mode != .dark { miniature(dark: false) }
            if mode != .light { miniature(dark: true) }
        }
    }

    private func miniature(dark: Bool) -> some View {
        LinearGradient(colors: dark ? [.indigo, .blue, .black] : [.cyan, .yellow.opacity(0.35), .blue],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(white: dark ? 0.24 : 0.99))
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 2) {
                            Circle().fill(.red).frame(width: 3, height: 3)
                            Circle().fill(.yellow).frame(width: 3, height: 3)
                            Circle().fill(.green).frame(width: 3, height: 3)
                            Capsule().stroke(.gray.opacity(0.5)).frame(width: 52, height: 6).padding(.leading, 6)
                        }
                        .frame(height: 3)
                        .fixedSize()
                        .padding(5)
                    }
                    .shadow(radius: 2)
                    .offset(x: 8, y: 14)
            }
            .clipped()
    }
}

private struct AppIconSettings: View {
    @State private var chosen = AppIcon.current

    var body: some View {
        HStack(spacing: Look.cardInset) {
            Text("App Icon").fixedSize()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(AppIcon.variants, id: \.name) { variant in
                            let selected = chosen == variant.name
                            Button {
                                AppIcon.apply(variant.name)
                                chosen = AppIcon.current
                            } label: {
                                Image(nsImage: variant.image)
                                    .resizable().scaledToFit()
                                    .frame(width: 56, height: 56)
                                    .padding(2)
                                    .contentShape(.rect)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                            .opacity(selected ? 1 : 0)
                                    }
                            }
                            .buttonStyle(PageHoverStyle(outset: 0))
                            .help(variant.name)
                            .accessibilityLabel(variant.name)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(variant.name)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 12)
                    .animation(Motion.reduced ? nil : Look.quick, value: chosen)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onAppear {
                    chosen = AppIcon.current
                    proxy.scrollTo(chosen)
                }
                .onChange(of: chosen) { Motion.animate(Look.quick) { proxy.scrollTo(chosen) } }
            }
        }
        .padding(.horizontal, Look.cardInset)
    }
}

/// The glass switch and, while it is on, how see-through the glass is.
private struct GlassSurfaceSettings: View {
    let mac: Bool
    @AppStorage(SidebarToolPreferences.glassKey, store: .vane) private var stored: Bool?
    @AppStorage(SidebarToolPreferences.glassTransparencyKey, store: .vane)
    private var transparency = SidebarToolPreferences.defaultGlassTransparency
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var on: Bool { stored ?? mac }

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow("Glass floating surfaces", icon: "square.on.square", tint: .cyan) {
                Toggle("Glass floating surfaces", isOn: Binding(get: { on }, set: { stored = $0 })).labelsHidden()
                    .help("Uses Liquid Glass for menus, the command bar, the tab switcher, Find, Ask, toasts, the link and agent pills, password and translation popups, and dialogs. In Mac style, the tab switcher, Find, Ask, toasts, and pills are always glass.")
            }
            if on {
                if reduceTransparency {
                    Footnote("Glass is paused while Reduce Transparency is on in macOS.")
                } else {
                    SettingsRow("Transparency") {
                        Slider(value: $transparency, in: 0...1) { Text("Glass transparency") }
                            .labelsHidden().frame(width: 232)
                            .help(mac ? "Changes password and translation popups, and dialogs. Mac style draws its other glass as macOS does."
                                      : "Higher values show more of the page and make text harder to read over bright pages.")
                        Text(transparency, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(width: 42, alignment: .trailing)
                    }
                    .padding(.leading, 32)
                }
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: on)
    }
}
