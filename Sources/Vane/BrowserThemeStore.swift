import Foundation

struct BrowserPalettes: Codable {
    var base = BrowserColors()
    var dark: BrowserColors?
    var separate = false
    var glass: Bool? // nil until the user picks Solid or Glass.
}

extension BrowserPalettes {
    /// Key by key, so one unreadable value falls back alone instead of resetting every colour.
    init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? saved.decodeIfPresent(T.self, forKey: key)) ?? nil }
        self.init()
        base = value(.base) ?? base
        dark = value(.dark)
        separate = value(.separate) ?? separate
        glass = value(.glass)
    }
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
        }
        return BrowserPalettes()
    }

    func save(_ palettes: BrowserPalettes) {
        if let data = try? JSONEncoder().encode(palettes) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func clearOverrides() {
        for key in [BrowserPageFrame.hiddenKey, BrowserPageFrame.thicknessKey, BrowserPageFrame.opacityKey,
                    BrowserAppearance.key] {
            defaults.removeObject(forKey: key)
        }
    }
}
