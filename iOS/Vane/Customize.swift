import SwiftUI

/// A Space's theme and icon, edited live: up to three colours from the Mac's swatches or any
/// colour, intensity, grain, appearance, and an SF Symbol or emoji. Saved fields sync to the Mac.
struct ThemeEditor: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SpaceRow
    /// The Space as the editor opened it, so Done writes only what was changed here. State: the view behind
    /// hands this one the live draft as its Space at every change.
    @State private var original: SpaceRow
    @State private var slot = 0
    @State private var emoji = ""
    /// The line the Space's name takes in the preview.
    @ScaledMetric(relativeTo: .title3) private var nameLine: CGFloat = 24

    init(space: SpaceRow) {
        var space = space
        // The colour the Space already shows: Vane's own when it has none.
        if space.palette.isEmpty { space.colors = [SpaceRow.plainHex] }
        _draft = State(initialValue: space)
        _original = State(initialValue: space)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    // Only the preview takes the chosen appearance: .preferredColorScheme on the sheet
                    // hid the iPad colour picker's popover, leaving its tap-catcher over Done and Cancel.
                    preview.environment(\.colorScheme, draft.appearance == "dark" ? .dark : draft.appearance == "light" ? .light : Self.systemScheme)
                    colours
                    sliders
                    appearance
                    icons
                }
                .padding(Look.inset).padding(.bottom, 20)
            }
            .navigationTitle("Theme").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { library.setTheme(edited); library.themeDraft = nil; dismiss() }.fontWeight(.semibold) }
            }
        }
        .tint(.primary)
        .frostsBehind()
        .onChange(of: draft, initial: true) {
            // Appearance stays the saved one until Done: a whole-window scheme change mid-edit is what hid
            // the iPad colour popover (see the preview above).
            var live = draft
            live.appearance = library.spaces.first { $0.id == draft.id }?.appearance
            library.themeDraft = live
        }
        .onDisappear { library.themeDraft = nil }
    }

    /// What was changed here, over the Space as it is now: a rename or new icon synced from
    /// the Mac while the editor was open is kept, not put back.
    private var edited: SpaceRow {
        // Not `library.space`, which answers with the draft itself while editing.
        guard var space = library.spaces.first(where: { $0.id == draft.id }) else { return draft }
        // One without colours keeps the editor's stand-in, which `setTheme` knows isn't a choice.
        if draft.palette != original.palette || space.palette.isEmpty { space.colors = draft.colors; space.colorHex = draft.colorHex }
        if draft.tint != original.tint { space.tint = draft.tint }
        if draft.grain != original.grain { space.grain = draft.grain }
        if draft.appearance != original.appearance { space.appearance = draft.appearance }
        if draft.icon != original.icon { space.icon = draft.icon }
        if draft.name != original.name { space.name = draft.name }
        return space
    }

    /// The device's own appearance (the scene's, under the window's Space override), for Automatic.
    private static var systemScheme: ColorScheme {
        let scene = UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene
        return scene?.traitCollection.userInterfaceStyle == .dark ? .dark : .light
    }

    /// The Space as it will look: its mark and name on its own ground, with a page card.
    private var preview: some View {
        ZStack(alignment: .topLeading) {
            Wash(space: draft, full: true).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SpaceMark(space: draft, size: 18).accessibilityHidden(true)
                    TextField("Name", text: $draft.name).font(.title3.weight(.semibold))
                }
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GroundFill()).frame(height: 34)
                    }
                }
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.systemBackground))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2).frame(height: 70)
            }
            .padding(14)
        }
        .frame(height: 190 + max(0, nameLine - 24))
    }

    private var colours: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Colours").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                // One to three colours, like the Mac's gradient themes.
                ForEach(0..<3, id: \.self) { index in
                    let colors = draft.palette
                    Button {
                        if index < colors.count { slot = index }
                        else { draft.colors = colors + [colors.last ?? "#666789"]; slot = colors.count }
                    } label: {
                        Circle().fill(index < colors.count ? (Color(hex: colors[index]) ?? .gray) : .clear)
                            .overlay(Circle().strokeBorder(index == slot ? Color.primary : .primary.opacity(0.25), lineWidth: index == slot ? 2 : 1))
                            .overlay { if index >= colors.count { Image(systemName: "plus").font(.caption.weight(.bold)).dynamicTypeSize(...DynamicTypeSize.xxxLarge) } }
                            .frame(width: 30, height: 30).reach(x: 4, y: 7)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(index < colors.count ? "Colour \(index + 1)" : "Add colour")
                    .accessibilityValue(index < colors.count ? Self.spoken(colors[index]) : "")
                    .accessibilityAddTraits(index == slot ? .isSelected : [])
                    .contextMenu { remove(index) }
                    .accessibilityActions { remove(index) }
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 9), spacing: 8) {
                ForEach(Look.swatches, id: \.self) { hex in
                    Button { set(hex) } label: {
                        Circle().fill(Color(hex: hex)!)
                            .overlay(Circle().strokeBorder(.primary.opacity(0.15), lineWidth: 1))
                            .overlay { if draft.palette.indices.contains(slot), draft.palette[slot] == hex { Circle().strokeBorder(.primary, lineWidth: 2).padding(-3) } }
                            .aspectRatio(1, contentMode: .fit).reach(x: 4, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Self.spoken(hex))
                    .accessibilityAddTraits(draft.palette.indices.contains(slot) && draft.palette[slot] == hex ? .isSelected : [])
                }
            }
            ColorPicker("Any colour", selection: Binding(
                get: { Color(hex: draft.palette.indices.contains(slot) ? draft.palette[slot] : nil) ?? .gray },
                // Opening the picker writes the colour back unchanged; that write redrew the Space behind
                // (live preview) and hid the iPad popover, so only a real change goes through.
                set: { if $0.hex != (draft.palette.indices.contains(slot) ? draft.palette[slot] : nil) { set($0.hex) } }), supportsOpacity: false)
        }
    }

    @ViewBuilder private func remove(_ index: Int) -> some View {
        let colors = draft.palette
        if index < colors.count, colors.count > 1 {
            Button("Remove Colour", systemImage: "minus.circle", role: .destructive) {
                draft.colors = colors.enumerated().filter { $0.offset != index }.map(\.element); slot = 0
            }
        }
    }

    /// The system's words for a colour ("light blue"), where its hex would be spelled out.
    private static func spoken(_ hex: String) -> String { UIColor(Color(hex: hex) ?? .gray).accessibilityName }

    private var sliders: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Intensity").font(.headline)
                Slider(value: Binding(get: { draft.tint ?? Look.defaultTint }, set: { draft.tint = $0 }), in: 0...1)
                    .accessibilityLabel("Intensity")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Grain").font(.headline)
                Slider(value: Binding(get: { draft.grain ?? 0 }, set: { draft.grain = $0 > 0.01 ? $0 : nil }), in: 0...1)
                    .accessibilityLabel("Grain")
            }
        }
    }

    private var appearance: some View {
        Picker("Appearance", selection: $draft.appearance) {
            Text("Automatic").tag(String?.none)
            Text("Light").tag(String?.some("light"))
            Text("Dark").tag(String?.some("dark"))
        }
        .pickerStyle(.segmented)
    }

    private var icons: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Icon").font(.headline).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 6) {
                Button { draft.icon = nil } label: { iconTile(selected: draft.icon == nil) { Circle().fill(Color(hex: draft.palette.first) ?? Look.vane).frame(width: 10, height: 10) } }
                    .accessibilityLabel("Colour dot").accessibilityAddTraits(draft.icon == nil ? .isSelected : [])
                ForEach(Look.spaceIcons, id: \.self) { name in
                    Button { draft.icon = name } label: { iconTile(selected: draft.icon == name) { Image(systemName: name) } }
                        // "cup.and.saucer.fill" as words.
                        .accessibilityLabel(name.replacing(".fill", with: "").replacing(".", with: " "))
                        .accessibilityAddTraits(draft.icon == name ? .isSelected : [])
                }
            }
            .buttonStyle(.plain)
            HStack {
                Text("Or an emoji")
                TextField("🙂", text: $emoji).multilineTextAlignment(.trailing).accessibilityLabel("Or an emoji")
                    .onChange(of: emoji) { _, value in
                        if let first = value.last, first.unicodeScalars.first?.properties.isEmojiPresentation == true || first.unicodeScalars.count > 1 {
                            draft.icon = String(first)
                        }
                        if value.count > 1 { emoji = String(value.suffix(1)) }
                    }
            }
            .padding(.horizontal, 12).room(height: 44)
            .background(GroundFill(), in: RoundedRectangle(cornerRadius: Look.rowRadius, style: .continuous))
        }
    }

    private func iconTile<Content: View>(selected: Bool, @ViewBuilder _ content: () -> Content) -> some View {
        content().font(.system(size: 16, weight: .medium)).frame(maxWidth: .infinity).frame(height: 38)
            .background(GroundFill(strength: selected ? 2.4 : 0.8), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .reach(x: 3, y: 3)
    }

    private func set(_ hex: String) {
        var colors = draft.palette
        if colors.indices.contains(slot) { colors[slot] = hex } else { colors = [hex] }
        draft.colors = colors
        draft.colorHex = colors.first
    }
}

extension Color {
    var hex: String {
        let c = UIColor(self).cgColor.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0]
        return String(format: "#%02X%02X%02X", Int(round(c[0] * 255)), Int(round(c[1] * 255)), Int(round(c[2] * 255)))
    }
}

/// The Mac's alternate app icons, from the same Icon Composer files.
struct AppIconPicker: View {
    static let icons: [(name: String?, title: String)] = [
        (nil, "Vane"), ("AppIcon-Dark", "Dark"), ("AppIcon-FlutedGlass", "Fluted Glass"), ("AppIcon-FlutedGlassDark", "Fluted Glass Dark"),
        ("AppIcon-Galaxy", "Galaxy"), ("AppIcon-Luminous", "Luminous"), ("AppIcon-Neon", "Neon"),
        ("AppIcon-Candy", "Candy"), ("AppIcon-Schoolbook", "Schoolbook"),
    ]
    @Binding var current: String?
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .caption2) private var column: CGFloat = 68
    var body: some View {
        let grows = type > .large
        // Every icon at once, in rows, rather than a strip cut off at the card's edge.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: max(68, column)), spacing: 10)], spacing: 14) {
            Group {
                ForEach(Self.icons, id: \.title) { icon in
                    Button {
                        UIApplication.shared.setAlternateIconName(icon.name) { error in
                            if error == nil { Task { @MainActor in current = icon.name } }
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image("Preview-" + (icon.name ?? "AppIcon")).resizable().scaledToFit().frame(width: 56, height: 56)
                                .overlay { if current == icon.name { RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(.primary, lineWidth: 2).padding(-4) } }
                            Text(icon.title).font(.caption2).lineLimit(2, reservesSpace: grows).multilineTextAlignment(.center)
                                .frame(height: grows ? nil : 26, alignment: .top)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(icon.title)
                    .accessibilityAddTraits(current == icon.name ? .isSelected : [])
                }
            }
            .padding(.vertical, 6)
        }
    }
}
