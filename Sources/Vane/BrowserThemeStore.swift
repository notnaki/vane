import Foundation

struct BrowserPalettes: Codable {
    var base = BrowserColors()
    var dark: BrowserColors?
    var separate = false
    var glass: Bool? // Absent in older saved palettes.
}

@MainActor struct BrowserThemeStore {
    private static let key = "browserColorPalettes"
    let defaults: UserDefaults

    func load() -> BrowserPalettes {
        if let data = defaults.data(forKey: Self.key),
           var saved = try? JSONDecoder().decode(BrowserPalettes.self, from: data) {
            // Older versions allowed conflicting sources. Follow the base rule;
            // usesSpaceColors retains the inactive Global swatch for each mode.
            saved.dark?.usesSpaceColors = saved.base.usesSpaceColors
            return saved
        } else {
            var colors = BrowserColors()
            colors.sidebar = .init(stored: defaults.string(forKey: "browserThemeColor") ?? "")
            colors.empty = defaults.string(forKey: "browserEmptyPageColor") ?? ""
            colors.separateEmpty = defaults.bool(forKey: "browserSeparateEmptyPageColor")
            colors.border = defaults.string(forKey: "windowBorderColor") ?? ""
            return BrowserPalettes(base: colors)
        }
    }

    func save(_ palettes: BrowserPalettes) {
        if let data = try? JSONEncoder().encode(palettes) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func clearOverrides() {
        for key in [BrowserPageFrame.hiddenKey, BrowserPageFrame.thicknessKey, BrowserPageFrame.opacityKey,
                    BrowserAppearance.key, "browserThemeColor", "browserEmptyPageColor",
                    "browserSeparateEmptyPageColor", "windowBorderColor"] {
            defaults.removeObject(forKey: key)
        }
    }
}
