import AppKit
import SwiftUI

struct AppearancePane: View {
    @AppStorage(Look.interfaceStyleKey, store: .vane) private var interfaceStyle = "default"
    @AppStorage(BrowserPageFrame.hiddenKey, store: .vane) private var hidesPageFrame = false

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            SettingsSection("Interface") {
                SettingsCard {
                    SettingsRow("Hide page frame", icon: "rectangle.inset.filled", tint: .blue) {
                        Toggle("Hide page frame", isOn: $hidesPageFrame).labelsHidden()
                    }
                    SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                        Picker("Interface style", selection: $interfaceStyle) {
                            Text("Default").tag("default")
                            Text("Streamlined").tag("streamlined")
                            Text("Mac").tag("mac")
                        }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                            .help("Streamlined tightens the sidebar and command bar. Mac adds Liquid Glass buttons, Finder's folder icon, system colours, and a roomier top row. Applies the next time Vane opens.")
                    }
                    // Every sidebar row is laid out on the style's metrics once, at launch,
                    // so a new style takes a relaunch; offer it rather than leave it pending.
                    if interfaceStyle != Look.launchedInterfaceStyle {
                        SettingsRow("Relaunch to apply the new style", icon: "arrow.clockwise", tint: .orange) {
                            Button("Relaunch Vane") { Updater.shared.restart() }
                        }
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
