import vane
import VaneCore
import AppKit
import SwiftUI
import VaneSettingsKit

struct AppearancePane: View {
    @ObservedObject var selection: SettingsSelection
    @AppStorage(Look.interfaceStyleKey) private var interfaceStyle = "default"
    @AppStorage(BrowserPageFrame.hiddenKey, store: .vane) private var hidesPageFrame = false
    @AppStorage(SpaceFooterPreferences.showIconsKey, store: .vane) private var showSpaceIcons = true
    @AppStorage(SpaceFooterPreferences.iconScaleKey, store: .vane) private var spaceIconScale = 1.0
    @AppStorage(TabRowGlyph.favouriteGoHomeKey, store: .vane) private var favouriteGoHome = true

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            BrowserLookSettings()
            SettingsSection("Interface") {
                SettingsCard {
                    SettingsRow("Hide page frame", icon: "rectangle.inset.filled", tint: .blue) {
                        Toggle("Hide page frame", isOn: $hidesPageFrame).labelsHidden()
                    }
                    SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                        Picker("Interface style", selection: $interfaceStyle) {
                            Text("Default").tag("default")
                            Text("Streamlined").tag("streamlined")
                        }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                            .help("Streamlined tightens the sidebar and command bar. Applies the next time Vane opens.")
                    }
                }
            }
            SettingsSection("Sidebar") {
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
                            .buttonStyle(.plain)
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
                .buttonStyle(.plain)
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
