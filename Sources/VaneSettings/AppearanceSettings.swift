import vane
import VaneCore
import AppKit
import SwiftUI
import VaneSettingsKit

struct AppearancePane: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var selection: SettingsSelection
    private let themes = BrowserThemes.shared
    @AppStorage(Look.interfaceStyleKey) private var interfaceStyle = "default"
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
                .buttonStyle(.plain)
                .accessibilityLabel("Colors")
                .accessibilityValue(themes.usesSpaceColors ? "Per Space" : "Global")
                .help("Customize sidebar, accent, command bar and empty page colors")
                SettingsRow("Interface style", icon: "rectangle.compress.vertical", tint: .gray) {
                    Picker("Interface style", selection: $interfaceStyle) {
                        Text("Default").tag("default")
                        Text("Streamlined").tag("streamlined")
                    }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                        .onChange(of: interfaceStyle) { Look.interfaceStyle.update(interfaceStyle) }
                        .help("Streamlined uses smaller sidebar text and tighter spacing in the sidebar and command bar.")
                }
                SettingsRow("Window Border", icon: "rectangle.inset.filled", tint: .blue) {
                    WindowBorderSettings(scheme: palette)
                }
                BackgroundSettings(scheme: palette)
                SettingsRow("Fonts", icon: "textformat", tint: .purple) {
                    WebFontSettings()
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
            HStack {
                Spacer()
                Button("Reset Browser Theme") {
                    selection.editingPalette = nil
                    BrowserThemes.shared.reset()
                    BrowserAppearance.system.apply()
                }
                .help("Restore System mode, Space colors and default window border. Saved Space themes stay intact.")
            }
        }
        .padding(.top, Look.inset * 2)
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
        let live = themes.binding(for: scheme, preview: true)
        return SettingsCard(divided: false) {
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
                                      resetLabel: "Default", live: live.globalSwatch)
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
            AppearancePalette(hex: hex, customLabel: label, resetLabel: "Follow sidebar")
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
                    set: { colors.separateEmpty.wrappedValue = !$0 })).labelsHidden()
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
                    customLabel: "Custom empty page color", resetLabel: "Neutral",
                    showsSelection: colors.wrappedValue.separateEmpty)
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: colors.wrappedValue.separateEmpty)
    }
}

private struct BackgroundSettings: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let scheme: ColorScheme
    @Bindable private var themes = BrowserThemes.shared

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
                    let live = themes.binding(for: scheme, preview: true)
                    SettingsRow(themes.separate ? (scheme == .dark ? "Dark transparency" : "Light transparency") : "Transparency") {
                        Slider(value: live.transparency, in: 0...1) {
                            Text("Background transparency")
                        } onEditingChanged: { editing in
                            if !editing { themes.finishPreview() }
                        }
                        .labelsHidden().frame(width: 232)
                        Text(live.wrappedValue.transparency, format: .percent.precision(.fractionLength(0)))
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

private extension BrowserThemes {
    func binding(for scheme: ColorScheme, preview: Bool = false) -> Binding<BrowserColors> {
        let dark = scheme == .dark
        // A second control can be edited before the first adjustment settles.
        return Binding(get: { self.surface(dark: dark) }, set: { colors in
            if preview { self.previewSidebar(colors, dark: dark) }
            else { self[dark] = colors }
        })
    }
}

private struct WindowBorderSettings: View {
    @AppStorage(BrowserPageFrame.hiddenKey, store: .vane) private var hidden = false
    let scheme: ColorScheme
    private var colors: Binding<BrowserColors> { BrowserThemes.shared.binding(for: scheme) }

    private var preview: Color {
        let palette = colors.wrappedValue
        let fallback: Color = palette.usesSpaceColors ? .accentColor : .gray
        return Color(hex: palette.border) ?? palette.sidebarColor?.color ?? fallback
    }
    @AppStorage(BrowserPageFrame.opacityKey, store: .vane) private var opacity = BrowserPageFrame.defaultOpacity
    @AppStorage(BrowserPageFrame.thicknessKey, store: .vane) private var thickness = Double(Look.cardGap)
    @State private var editing = false

    var body: some View {
        HStack(spacing: Look.inset) {
            if !hidden {
                Button {
                    editing = true
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(preview.opacity(opacity))
                            .overlay(Circle().strokeBorder(.secondary.opacity(0.5)))
                            .frame(width: 14, height: 14)
                        Image(systemName: "slider.horizontal.3")
                    }
                }
                .accessibilityLabel("Customize window border")
                .help("Customize window border")
                .popover(isPresented: $editing) { editor }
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
            Text(BrowserThemes.shared.separate ? (scheme == .dark ? "Border color · Dark" : "Border color · Light") : "Border color").font(.headline)
            AppearancePalette(hex: colors.border, customLabel: "Custom border color", resetLabel: "Follow sidebar")
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Opacity")
                    Slider(value: $opacity, in: 0...1, step: 0.01) { Text("Opacity") }.labelsHidden()
                    Text(opacity, format: .percent.precision(.fractionLength(0)))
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

private struct AppearancePalette: View {
    @Binding var hex: String
    let customLabel: String
    let resetLabel: String?
    var live: Binding<String>?
    var showsSelection = true

    private var swatches: [(name: String, hex: String)] {
        let colors: [(name: String, hex: String)] = [
            ("Blue", "#135DB4"), ("Purple", "#903BA3"),
            ("Pink", "#EF599E"), ("Red", "#FA413B"), ("Orange", "#FF9328"),
            ("Yellow", "#FFCB31"), ("Green", "#36C84D"), ("Gray", "#8E8E93"),
        ]
        return (resetLabel.map { [($0, "")] } ?? []) + colors + [("Black", "#000000"), ("White", "#FFFFFF")]
    }

    @State private var choosingColor = false

    var body: some View {
        let custom = showsSelection && !swatches.contains { $0.hex == hex }
        HStack(spacing: 3) {
            ForEach(swatches, id: \.hex) { swatch in
                let selected = showsSelection && hex == swatch.hex
                Button {
                    hex = swatch.hex
                } label: {
                    Group {
                        if let color = ThemeColor(hex: swatch.hex) {
                            Circle().fill(color.color)
                                .overlay(Circle().strokeBorder(.black.opacity(0.12)))
                        } else {
                            ZStack {
                                Circle().fill(Color(white: 0.2))
                                    .overlay(Circle().strokeBorder(.white.opacity(0.25)))
                                Rectangle().fill(.red).frame(width: 1.5, height: 16).rotationEffect(.degrees(42))
                                Circle().fill(.white).frame(width: 7, height: 7)
                            }
                        }
                    }
                    .frame(width: 17, height: 17)
                    .padding(3)
                    .overlay(selectionRing(selected))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(swatch.name)
                .accessibilityLabel(swatch.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Button {
                choosingColor.toggle()
            } label: {
                ZStack {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple, .red],
                                                  center: .center))
                    Circle().fill(custom ? Color(hex: hex) ?? .white : .white).padding(custom ? 2 : 5)
                }
                .frame(width: 17, height: 17)
                .padding(3)
                .overlay(selectionRing(custom))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(customLabel)
            .accessibilityAddTraits(custom ? .isSelected : [])
            .help(customLabel)
            .popover(isPresented: $choosingColor, arrowEdge: .bottom) {
                AppearanceColorPopover(hex: live ?? $hex)
                    .onDisappear { if live != nil { BrowserThemes.shared.finishPreview() } }
            }
        }
        .animation(Motion.reduced || choosingColor ? nil : Look.quick, value: hex)
    }

    private func selectionRing(_ selected: Bool) -> some View {
        Circle().strokeBorder(Color.primary, lineWidth: 1.5)
            .opacity(selected ? 1 : 0)
            .allowsHitTesting(false)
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

private struct AppearanceColorPopover: View {
    @Binding var hex: String
    // Keep the wheel position even when brightness reaches black.
    @State private var hsb: (h: Double, s: Double, b: Double)
    @State private var entry: String
    private let radius = 96.0
    private static let shades = [
        "#094CA5", "#702D85", "#D0417F", "#CF2D2B", "#D37A1D", "#C79F21", "#299D3B", "#636366",
        "#135DB4", "#903BA3", "#EF599E", "#FA413B", "#FF9328", "#FFCB31", "#36C84D", "#8E8E93",
        "#A4C7EF", "#D9BDE5", "#EFB8CF", "#F2B1AF", "#F3CEAC", "#F2E2B0", "#AFDFB8", "#FFFFFF"
    ]

    init(hex: Binding<String>) {
        _hex = hex
        let initial = hex.wrappedValue.isEmpty ? "#135DB4" : hex.wrappedValue
        _hsb = State(initialValue: Look.hsb(hex: initial) ?? (0, 0, 1))
        _entry = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 8) {
                ForEach(Self.shades, id: \.self) { shade in
                    Button { select(shade) } label: {
                        Circle().fill(Color(hex: shade) ?? .clear)
                            .overlay(Circle().strokeBorder(.black.opacity(0.13)))
                            .frame(width: 16, height: 16).padding(4)
                            .overlay(Circle().strokeBorder(.primary, lineWidth: hex == shade ? 1.5 : 0))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shade)
                    .accessibilityAddTraits(hex == shade ? .isSelected : [])
                }
            }
            HStack {
                Button {
                    NSColorSampler().show { color in
                        guard let rgb = color?.usingColorSpace(.sRGB),
                              let sample = ThemeColor(sRGB: rgb.redComponent, rgb.greenComponent, rgb.blueComponent) else { return }
                        Task { @MainActor in select(sample.hex) }
                    }
                } label: { Image(systemName: "eyedropper") }
                .buttonStyle(.plain)
                .help("Sample a color from the screen")
                .accessibilityLabel("Sample screen color")
                Spacer()
                TextField("Hex color", text: Binding(get: { entry }, set: { text in
                    entry = text
                    let digits = text.hasPrefix("#") ? String(text.dropFirst()) : text
                    if digits.count == 6, digits.allSatisfy(\.isHexDigit) {
                        select("#" + digits.uppercased())
                    }
                }))
                .font(.system(.body, design: .monospaced)).frame(width: 84)
                .onSubmit { entry = hex }
            }.padding(.horizontal, 4)
            wheel
            brightness
        }
        .frame(width: 236)
        .padding(14)
    }

    private var wheel: some View {
        let angle = hsb.h * 2 * Double.pi
        return Circle()
            .fill(AngularGradient(colors: (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 1) },
                                  center: .center, startAngle: .degrees(-360), endAngle: .zero))
            .scaleEffect(y: -1)
            .overlay(Circle().fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center,
                                                 startRadius: 0, endRadius: radius)))
            .overlay {
                Circle().strokeBorder(.white, lineWidth: 2).frame(width: 13, height: 13)
                    .shadow(color: .black, radius: 1)
                    .offset(x: cos(angle) * radius * hsb.s, y: -sin(angle) * radius * hsb.s)
            }
            .frame(width: radius * 2, height: radius * 2)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let x = drag.location.x - radius, y = radius - drag.location.y
                let turns = atan2(y, x) / (2 * Double.pi)
                hsb.h = turns < 0 ? turns + 1 : turns
                hsb.s = min(1, hypot(x, y) / radius)
                publish()
            }.onEnded { _ in BrowserThemes.shared.finishPreview() })
            .accessibilityLabel("Hue and saturation")
            .accessibilityValue(entry)
    }

    private var brightness: some View {
        let color = Color(hue: hsb.h, saturation: hsb.s, brightness: 1)
        return GeometryReader { proxy in
            let travel = proxy.size.width - 22
            Capsule().fill(LinearGradient(colors: [color, .black], startPoint: .leading, endPoint: .trailing))
                .overlay(alignment: .leading) {
                    Circle().strokeBorder(.white, lineWidth: 2).shadow(radius: 1)
                        .frame(width: 22, height: 22).offset(x: travel * (1 - hsb.b))
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    hsb.b = min(1, max(0, 1 - (drag.location.x - 11) / travel))
                    publish()
                }.onEnded { _ in BrowserThemes.shared.finishPreview() })
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue(hsb.b.formatted(.percent))
        .accessibilityAdjustableAction { direction in
            hsb.b = min(1, max(0, hsb.b + (direction == .increment ? 0.05 : -0.05)))
            publish()
        }
    }

    private func select(_ value: String) {
        guard let components = Look.hsb(hex: value) else { return }
        hsb = components
        entry = value
        hex = value
    }

    private func publish() {
        let rgb = Look.rgb(h: hsb.h, s: hsb.s, b: hsb.b)
        func byte(_ value: Double) -> Int { Int((value * 255).rounded()) }
        let value = String(format: "#%02X%02X%02X", byte(rgb.r), byte(rgb.g), byte(rgb.b))
        entry = value
        if hex != value { hex = value }
    }
}
