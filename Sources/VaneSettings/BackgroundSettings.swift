import SwiftUI
import vane
import VaneSettingsKit

struct BackgroundSettings: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let scheme: ColorScheme
    @Bindable var themes: BrowserThemes

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow("Background", icon: "square.on.square", tint: .cyan) {
                Text("Sidebar and empty page").font(Look.footnote).foregroundStyle(.secondary)
                Picker("Background", selection: $themes.glass) {
                    Text("Solid").tag(false)
                    Text("Glass").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if themes.glass {
                if reduceTransparency {
                    Footnote("Glass is paused while Reduce Transparency is on in macOS.")
                } else {
                    let live = themes.binding(for: scheme)
                    let transparency = Binding {
                        live.wrappedValue.shownTransparency(dark: scheme == .dark)
                    } set: { live.wrappedValue.transparency = $0 }
                    SettingsRow(themes.separate ? (scheme == .dark ? "Dark transparency" : "Light transparency") : "Transparency") {
                        Slider(value: transparency, in: 0...1) {
                            Text("Background transparency")
                        } onEditingChanged: { editing in
                            if !editing { themes.finishPreview() }
                        }
                        .labelsHidden().frame(width: 232)
                        Text(transparency.wrappedValue, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(width: 42, alignment: .trailing)
                    }
                    .padding(.leading, 32)
                    .onDisappear { themes.finishPreview() }
                }
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: themes.glass)
    }
}

struct WindowBorderSettings: View {
    @AppStorage(BrowserPageFrame.hiddenKey, store: .vane) private var hidden = false
    let scheme: ColorScheme
    private var colors: Binding<BrowserColors> { themes.binding(for: scheme) }
    let themes: BrowserThemes

    private var preview: Color {
        let palette = colors.wrappedValue
        let fallback: Color = palette.usesSpaceColors ? .accentColor : .gray
        return Color(hex: palette.border) ?? palette.sidebarColor?.color ?? fallback
    }
    @AppStorage(BrowserPageFrame.opacityKey, store: .vane) private var storedOpacity: Double?
    private var opacity: Binding<Double> {
        Binding {
            BrowserPageFrame.opacity(stored: storedOpacity, border: colors.wrappedValue.border)
        } set: { storedOpacity = $0 }
    }
    @AppStorage(BrowserPageFrame.thicknessKey, store: .vane) private var thickness = Double(Look.cardGap)
    @State private var editing = false

    var body: some View {
        HStack(spacing: Look.inset) {
            if !hidden {
                Button {
                    editing = true
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(preview.opacity(opacity.wrappedValue))
                            .overlay(Circle().strokeBorder(.secondary.opacity(0.5)))
                            .frame(width: 14, height: 14)
                        Image(systemName: "slider.horizontal.3")
                    }
                }
                .accessibilityLabel("Customize window border")
                .help("Customize window border")
                .popover(isPresented: $editing) {
                    editor
                        // A colour choice is a border choice: keep it painting when it later
                        // goes back to following the sidebar, instead of the untouched 0.
                        .onChange(of: colors.wrappedValue.border) {
                            if storedOpacity == nil { storedOpacity = BrowserPageFrame.defaultOpacity }
                        }
                }
            }
            Picker("Window Border", selection: $hidden) {
                Text("No Border").tag(true)
                Text("Solid").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
        .animation(Motion.reduced ? nil : Look.quick, value: hidden)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(themes.separate ? (scheme == .dark ? "Border color · Dark" : "Border color · Light") : "Border color").font(.headline)
            AppearancePalette(hex: colors.border, customLabel: "Custom border color", resetLabel: "Follow sidebar", finish: themes.finishPreview)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Opacity")
                    Slider(value: opacity, in: 0...1, step: 0.01) { Text("Opacity") }.labelsHidden()
                    Text(opacity.wrappedValue, format: .percent.precision(.fractionLength(0)))
                        .gridColumnAlignment(.trailing)
                }
                GridRow {
                    Text("Thickness")
                    Slider(value: $thickness, in: BrowserPageFrame.thicknessRange, step: 1) {
                        Text("Thickness")
                    }.labelsHidden()
                    Text("\(Int(thickness)) pt")
                }
            }
            .monospacedDigit()
        }
        .padding()
        .fixedSize(horizontal: true, vertical: false)
    }
}
