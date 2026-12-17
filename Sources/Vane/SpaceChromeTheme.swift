import AppKit
import os
import SwiftUI

/// Window-local surfaces and accents follow the large primary dot. Interaction
/// overlays stay neutral, so hovering lifts the surface without adding another hue.
package struct SpaceChromeTheme: Equatable {
    var primary: ThemeColor?
    /// Mac style's command bar and chrome menus: system material, label colours, and the
    /// accent for selection, instead of the Space-tinted near-black bubble. See `floating`.
    var system = false

    package init(primary: ThemeColor? = nil) { self.primary = primary }
    var sidebar: ThemeColor?

    @MainActor package init(space: Space?, fallback: String, dark: Bool? = nil) {
        let systemDark = dark ?? (NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        let colors = BrowserThemes.shared[space?.appearance.map { $0 == "dark" } ?? systemDark]
        sidebar = colors.usesSpaceColors
            ? space.flatMap { Spaces.palette(of: $0).first } ?? ThemeColor(hex: fallback)
            : colors.sidebarColor
        primary = ThemeColor(hex: colors.accent) ?? sidebar
    }

    private func tone(_ lightness: Double, saturation: Double = 1) -> Color {
        guard let primary else { return Color(white: lightness) }
        let hsl = primary.hsl
        return ThemeColor.hsl(h: hsl.h, s: hsl.s * saturation, l: lightness).color
    }

    var favoriteSelected: Color { Look.ink(0.32) }
    package var pillFill: Color { Look.pillFill }
    package var controlFill: Color { Look.controlFill }
    package var cardFill: Color { Look.cardFill }
    package var barFill: Color { system ? MacSurface.fill : primary == nil ? Look.barFill : bubble }
    package var barSelected: Color { system ? .accentColor : Look.barSelected }
    /// The command bar's selected row, which Arc paints in the Space's own colour: a grey
    /// Space gets a dark grey, a vivid one a vivid block. Saturation lifts the lightness so
    /// strong hues stay strong, and the luminance cap keeps white text readable on yellows.
    package var barHighlight: Color {
        if system { return .accentColor }
        guard let primary else { return Look.barHighlight }
        let hsl = primary.hsl
        // HSL calls a barely tinted near-white fully saturated; chroma does not.
        let s = min(hsl.s, 2 * hsl.s * (1 - abs(2 * hsl.l - 1)))
        return ThemeColor.hsl(h: hsl.h, s: s, l: 0.24 + 0.3 * s)
            .bounded(luminance: 0.03...0.12).color
    }
    var barHovered: Color { system ? MacSurface.hovered : Look.barHovered }
    package var accentSelected: Color { primary == nil ? Look.accentSelected : tone(0.58).opacity(0.16) }
    var paneFrame: Color { primary == nil ? Look.paneFrame : tone(0.62).opacity(0.5) }
    var dropHalf: Color { primary == nil ? Look.dropHalf : tone(0.58).opacity(0.22) }
    /// Keep native tinted controls readable even when the primary dot is near black
    /// or white. Preserve its hue while bounding luminance for both pale and dark UI.
    package var accent: Color {
        guard let primary else { return .accentColor }
        return Self.accents.withLock { known in
            if let accent = known[primary] { return accent }
            let accent = Self.accent(for: primary)
            // A handful of Space colours per session; a live theme drag adds its samples.
            if known.count >= 256 { known.removeAll(keepingCapacity: true) }
            known[primary] = accent
            return accent
        }
    }

    /// The window root asks for its tint on every store publication, and each answer is a
    /// fourteen-step search through colour-space conversions. The answer depends on nothing
    /// but the primary colour.
    private static let accents = OSAllocatedUnfairLock<[ThemeColor: Color]>(initialState: [:])

    private static func accent(for primary: ThemeColor) -> Color {
        primary.bounded(luminance: 0.16...0.22).color
    }
    package var hovered: Color { Look.hovered }
    package var selected: Color { Look.selected }
    var selectedEdge: Color { primary == nil ? Look.selectedEdge : tone(0.62).opacity(0.65) }
    // Keep floating surfaces near black in lighter spaces, while allowing dark
    // primaries to take them all the way to black without a brightness floor.
    package var bubble: Color {
        system ? MacSurface.fill : tone(min(0.08, (primary?.hsl.l ?? 0.5) * 0.16), saturation: 0.65)
    }
    var bubbleHint: Color { tone(0.80, saturation: 0.35) }
    package var bubbleHover: Color { system ? .accentColor : Color.white.opacity(0.14) }
    /// This theme for the command bar and chrome menus: the system variant in Mac style.
    var floating: SpaceChromeTheme {
        var theme = self
        theme.system = Look.mac
        return theme
    }
}

private struct SpaceChromeThemeKey: EnvironmentKey {
    static let defaultValue = SpaceChromeTheme()
}

extension EnvironmentValues {
    package var spaceChromeTheme: SpaceChromeTheme {
        get { self[SpaceChromeThemeKey.self] }
        set { self[SpaceChromeThemeKey.self] = newValue }
    }
}

/// Native floating panels need the same window-local context as the main SwiftUI tree.
private struct SpaceChromeModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @ChromeObserved var store: TabStore
    @ProfileChromeObserved private var profiles = ProfileManager.shared

    func body(content: Content) -> some View {
        let theme = SpaceChromeTheme(space: store.chromeSpace, fallback: store.profile.colorHex,
                                     dark: scheme == .dark)
        content.environment(\.spaceChromeTheme, theme)
            .tint(theme.accent)
            .accentColor(theme.accent)
    }
}

extension View {
    package func spaceChrome(_ store: TabStore) -> some View {
        modifier(SpaceChromeModifier(store: store))
    }
}
