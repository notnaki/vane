import AppKit
import Observation

/// Empty overrides follow the next level: Space → sidebar → controls.
package struct BrowserColors: Codable, Equatable {
    // An empty stored sidebar follows the Space. Global can instead opt out
    // of tinting without changing the source or overwriting a Space palette.
    static let defaultSidebar = "default"
    var sidebar = ""
    package var globalSwatch: String {
        get { sidebar == Self.defaultSidebar ? "" : sidebar }
        set { sidebar = newValue.isEmpty ? Self.defaultSidebar : newValue }
    }
    // Optional so palettes saved before the source picker still decode.
    private var previousSidebar: String?
    package var usesSpaceColors: Bool {
        get { sidebar.isEmpty }
        set {
            guard newValue != usesSpaceColors else { return }
            if newValue {
                previousSidebar = sidebar
                sidebar = ""
            } else {
                sidebar = previousSidebar ?? Self.defaultSidebar
            }
        }
    }
    // Older palettes stored the tint opacity before a fixed 40% glass multiplier.
    private var opacity: Double?
    private var glassTransparency: Double?
    package var transparency: Double {
        get { glassTransparency ?? (1 - 0.4 * (opacity ?? 1)) }
        set {
            glassTransparency = min(1, max(0, newValue))
            opacity = nil
        }
    }

    func backgroundOpacity(glass: Bool) -> Double {
        glass ? 1 - transparency : 1
    }

    package var accent = ""
    package var command = ""
    package var border = ""
    package var separateEmpty = false
    package var empty = ""

    package var sidebarColor: ThemeColor? { ThemeColor(hex: globalSwatch) }
    package var accentColor: ThemeColor? { ThemeColor(hex: accent) ?? sidebarColor }
}

/// One shared palette until the user opts into editing Light and Dark independently.
/// Keep the inactive dark palette when relinking, just like the separate empty page.
@MainActor @Observable package final class BrowserThemes {
    package static let shared = BrowserThemes(defaults: .vane)
    private static let key = "browserColorPalettes"
    private let defaults: UserDefaults

    private struct Palettes: Codable {
        var base = BrowserColors()
        var dark: BrowserColors?
        var separate = false
        var glass: Bool? // Absent in older saved palettes.
    }

    private var palettes: Palettes {
        didSet {
            if let data = try? JSONEncoder().encode(palettes) {
                defaults.set(data, forKey: Self.key)
            }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           var saved = try? JSONDecoder().decode(Palettes.self, from: data) {
            // Older versions allowed conflicting sources. Follow the base rule;
            // usesSpaceColors retains the inactive Global swatch for each mode.
            saved.dark?.usesSpaceColors = saved.base.usesSpaceColors
            palettes = saved
        } else {
            var colors = BrowserColors()
            colors.sidebar = defaults.string(forKey: "browserThemeColor") ?? ""
            colors.empty = defaults.string(forKey: "browserEmptyPageColor") ?? ""
            colors.separateEmpty = defaults.bool(forKey: "browserSeparateEmptyPageColor")
            colors.border = defaults.string(forKey: "windowBorderColor") ?? ""
            palettes = Palettes(base: colors)
        }
    }

    // Only the wash and the editor observe intermediate slider/wheel samples.
    // Standard controls and their inherited accents update once on release.
    private var preview: (dark: Bool, colors: BrowserColors)?
    @ObservationIgnored private var settle: Task<Void, Never>?

    package func surface(dark: Bool) -> BrowserColors {
        if let preview, preview.dark == (dark && separate) { return preview.colors }
        return self[dark]
    }

    package func previewSidebar(_ colors: BrowserColors, dark: Bool) {
        let slot = dark && separate
        if let preview, preview.dark != slot { finishPreview() }
        guard surface(dark: dark) != colors else { return }
        preview = (slot, colors)
        settle?.cancel()
        // Keyboard and accessibility adjustments need not send a drag end.
        settle = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.finishPreview()
        }
    }

    package func finishPreview() {
        guard let preview else { return }
        self[preview.dark] = preview.colors
    }

    private func discardPreview() {
        settle?.cancel()
        settle = nil
        preview = nil
    }

    package var glass: Bool {
        get { palettes.glass ?? false }
        set {
            guard newValue != glass else { return }
            palettes.glass = newValue
        }
    }

    /// One sidebar policy for every window, even with separate color palettes.
    package var usesSpaceColors: Bool {
        get { palettes.base.usesSpaceColors }
        set {
            guard newValue != usesSpaceColors else { return }
            finishPreview()
            var next = palettes
            next.base.usesSpaceColors = newValue
            next.dark?.usesSpaceColors = newValue
            palettes = next
        }
    }

    package var separate: Bool {
        get { palettes.separate }
        set {
            guard newValue != separate else { return }
            finishPreview()
            var next = palettes
            if newValue, next.dark == nil { next.dark = next.base }
            next.separate = newValue
            palettes = next
        }
    }

    package subscript(dark: Bool) -> BrowserColors {
        get { dark && separate ? palettes.dark ?? palettes.base : palettes.base }
        set {
            if preview?.dark == (dark && separate) { discardPreview() }
            guard newValue != self[dark] else { return }
            var next = palettes
            if dark && separate {
                next.dark = newValue
                next.base.usesSpaceColors = newValue.usesSpaceColors
            } else {
                next.base = newValue
                next.dark?.usesSpaceColors = newValue.usesSpaceColors
            }
            palettes = next
        }
    }

    package func reset() {
        discardPreview()
        palettes = Palettes()
        for key in [BrowserPageFrame.hiddenKey, BrowserPageFrame.thicknessKey, BrowserPageFrame.opacityKey,
                    BrowserAppearance.key, "browserThemeColor", "browserEmptyPageColor",
                    "browserSeparateEmptyPageColor", "windowBorderColor"] {
            defaults.removeObject(forKey: key)
        }
    }
}
