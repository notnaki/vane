import AppKit
import SwiftUI

struct AppearancePane: View {
    @AppStorage(Look.interfaceStyleKey) private var interfaceStyle = "default"

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            SettingsSection("Interface") {
                SettingsCard {
                    SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                        Picker("Interface style", selection: $interfaceStyle) {
                            Text("Default").tag("default")
                            Text("Streamlined").tag("streamlined")
                        }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                            .help("Streamlined tightens the sidebar and command bar. Applies the next time Vane opens.")
                    }
                }
            }
            SettingsSection("App Icon") {
                AppIconSettings()
            }
        }
        .padding(.top, Look.inset * 2)
    }
}

private struct AppIconSettings: View {
    @State private var chosen = AppIcon.current
    var body: some View {
        SettingsCard {
            ForEach(AppIcon.variants, id: \.name) { variant in
                iconRow(variant.image, title: variant.name, selected: chosen == variant.name) {
                    AppIcon.apply(variant.name)
                    chosen = AppIcon.current
                }
            }
        }
        .onAppear { chosen = AppIcon.current }
    }

    private func iconRow(_ image: NSImage, title: String, selected: Bool,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(Look.Typography.sidebarHeading.font)
                        .foregroundStyle(Look.inkPrimary)
                    if selected {
                        Text("CURRENT ICON").font(Look.Typography.compactCaption.font)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 24)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

