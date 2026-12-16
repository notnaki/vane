import XCTest
@testable import vane

final class BrowserThemesTests: XCTestCase {
    func testSwitchingToSpaceColorsPreservesSharedColorAcrossLaunches() throws {
        var colors = BrowserColors()
        XCTAssertTrue(colors.usesSpaceColors)
        colors.sidebar = .color("#3657AF")
        colors.usesSpaceColors = true
        XCTAssertNil(colors.sidebarColor)
        var restored = try JSONDecoder().decode(BrowserColors.self, from: JSONEncoder().encode(colors))
        restored.usesSpaceColors = false
        XCTAssertEqual(restored.sidebar, .color("#3657AF"))
    }

    func testDefaultGlobalSwatchStaysNeutralAcrossSourceChanges() throws {
        var colors = BrowserColors()
        colors.usesSpaceColors = false
        XCTAssertFalse(colors.usesSpaceColors)
        XCTAssertNil(colors.sidebarColor)
        colors.globalSwatch = "#135DB4"
        XCTAssertNotNil(colors.accentColor)
        colors.globalSwatch = ""
        XCTAssertFalse(colors.usesSpaceColors)
        XCTAssertNil(colors.accentColor)
        colors.usesSpaceColors = true
        var restored = try JSONDecoder().decode(BrowserColors.self, from: JSONEncoder().encode(colors))
        restored.usesSpaceColors = false
        XCTAssertFalse(restored.usesSpaceColors)
        XCTAssertEqual(restored.globalSwatch, "")
    }

    func testNeutralSidebarShadesRemainDistinctInBothAppearances() {
        let shades = ["#000000", "#8E8E93", "#FFFFFF"].compactMap(ThemeColor.init(hex:))
        for dark in [false, true] {
            let levels = shades.map { $0.browserSurface(dark: dark).luminance }
            XCTAssertEqual(levels.count, 3)
            XCTAssertTrue(zip(levels, levels.dropFirst()).allSatisfy { $0 < $1 })
            XCTAssertTrue(levels.allSatisfy { dark ? $0 < 0.08 : $0 > 0.42 })
        }
    }

    func testBackgroundStyleIsIndependentOfColorSource() {
        var colors = BrowserColors()
        for perSpace in [true, false] {
            colors.usesSpaceColors = perSpace
            colors.transparency = 0.75
            XCTAssertEqual(colors.backgroundOpacity(glass: false, dark: true), 1)
            XCTAssertEqual(colors.backgroundOpacity(glass: true, dark: true), 0.25)
        }
    }

    /// An update must not change an existing window: unset glass keeps the original wash.
    @MainActor func testUnsetBackgroundKeepsOriginalGlassWash() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertTrue(themes.glass)
        let colors = themes[false]
        XCTAssertNil(colors.transparency)
        for dark in [false, true] {
            for strength in [0.0, Look.defaultTint, 1] {
                XCTAssertEqual(colors.backgroundOpacity(glass: true, dark: dark, strength: strength),
                               Look.groundOpacity(dark: dark, strength: strength))
            }
            XCTAssertEqual(colors.shownTransparency(dark: dark), 1 - Look.groundOpacity(dark: dark))
        }
        XCTAssertLessThan(Look.groundOpacity(dark: true, strength: 0), Look.groundOpacity(dark: true, strength: 1))
        XCTAssertEqual(BrowserPageFrame.opacity(stored: nil, border: ""), 0)
        XCTAssertEqual(BrowserPageFrame.opacity(stored: nil, border: "#135DB4"), BrowserPageFrame.defaultOpacity)
        XCTAssertEqual(BrowserPageFrame.opacity(stored: 0.5, border: ""), 0.5)

        themes.glass = false
        XCTAssertFalse(BrowserThemes(defaults: defaults).glass)
        themes.glass = true
        themes[false].transparency = 0.2
        XCTAssertEqual(BrowserThemes(defaults: defaults)[false].backgroundOpacity(glass: true, dark: true), 0.8,
                       accuracy: 0.001)
    }

    @MainActor func testUnreadableKeysFallBackOneByOne() throws {
        let colors = try JSONDecoder().decode(BrowserColors.self, from: Data(##"{"border":"#135DB4","accent":5}"##.utf8))
        XCTAssertEqual(colors.border, "#135DB4")
        XCTAssertEqual(colors.accent, "")
        XCTAssertTrue(colors.usesSpaceColors)
        XCTAssertNil(colors.transparency)

        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(##"{"base":{"sidebar":"#903BA3","separateEmpty":"yes"},"separate":"yes","glass":false}"##.utf8),
                     forKey: "browserColorPalettes")
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertEqual(themes[false].sidebar, .color("#903BA3"))
        XCTAssertFalse(themes[false].separateEmpty)
        XCTAssertFalse(themes.separate)
        XCTAssertFalse(themes.glass)
    }

    @MainActor func testColorPreviewOnlyPersistsFinalPalette() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = BrowserThemes(defaults: defaults)
        themes[false].sidebar = .color("#135DB4")
        themes.separate = true
        var live = themes[true]
        let original = live
        live.accent = "#FA413B"
        live.command = "#12ABCD"
        live.border = "#135DB4"
        live.separateEmpty = true
        live.empty = "#903BA3"
        for step in 1...8 {
            live.transparency = Double(step) / 10
            themes.previewColors(live, dark: true)
        }
        XCTAssertEqual(themes.surface(dark: true), live)
        XCTAssertNil(themes.surface(dark: false).transparency)
        XCTAssertEqual(BrowserThemes(defaults: defaults)[true], original)
        themes.finishPreview()
        XCTAssertEqual(BrowserThemes(defaults: defaults)[true], live)

        live.sidebar = .color("#FA413B")
        themes.previewColors(live, dark: true)
        themes.separate = false
        XCTAssertEqual(themes.surface(dark: true).sidebar, .color("#135DB4"))
        themes.separate = true
        XCTAssertEqual(themes[true], live)
        themes.previewColors(live, dark: false)
        themes.reset()
        themes.finishPreview()
        XCTAssertEqual(BrowserThemes(defaults: defaults)[false], BrowserColors())
    }

    @MainActor func testSidebarSourceIsSharedAcrossModesAndRestoresEachPalette() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = BrowserThemes(defaults: defaults)
        themes.separate = true
        themes.usesSpaceColors = false
        themes[false].globalSwatch = "#135DB4"
        themes[true].globalSwatch = "#903BA3"
        themes.usesSpaceColors = true
        XCTAssertTrue(themes[false].usesSpaceColors)
        XCTAssertTrue(themes[true].usesSpaceColors)

        let restored = BrowserThemes(defaults: defaults)
        restored.separate = false
        restored.usesSpaceColors = false
        restored.separate = true
        XCTAssertEqual(restored[false].sidebar, .color("#135DB4"))
        XCTAssertEqual(restored[true].sidebar, .color("#903BA3"))
    }

    @MainActor func testOlderMixedSidebarSourcesKeepDarkSwatch() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = BrowserColors()
        var dark = base
        dark.sidebar = .color("#903BA3")
        let data = try JSONEncoder().encode(["base": base, "dark": dark])
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        saved["separate"] = true
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "browserColorPalettes")
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertTrue(themes[true].usesSpaceColors)
        themes.usesSpaceColors = false
        XCTAssertEqual(themes[true].sidebar, .color("#903BA3"))
    }

    @MainActor func testBrowserPalettesKeepIndependentDarkOverridesWhenRelinked() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = BrowserThemes(defaults: defaults)
        themes[false].sidebar = .color("#135DB4")
        themes[false].separateEmpty = true
        themes[false].empty = "#12ABCD"
        XCTAssertEqual(themes[true], themes[false])
        XCTAssertTrue(themes.glass)
        themes.glass = false
        themes.separate = true
        themes[true].accent = "#903BA3"
        themes[true].sidebar = .color("#8E8E93")
        XCTAssertEqual(themes[true].accentColor?.hex, "#903BA3")
        XCTAssertEqual(themes[false].accentColor?.hex, "#135DB4")
        themes.separate = false
        XCTAssertEqual(themes[true], themes[false])

        let restored = BrowserThemes(defaults: defaults)
        XCTAssertFalse(restored.glass)
        restored.separate = true
        XCTAssertEqual(restored[true].sidebar, .color("#8E8E93"))
        XCTAssertEqual(restored[false].empty, "#12ABCD")
        defaults.set(true, forKey: BrowserPageFrame.hiddenKey)
        restored.reset()
        let reset = BrowserThemes(defaults: defaults)
        XCTAssertFalse(reset.separate)
        XCTAssertTrue(reset.glass)
        XCTAssertEqual(reset[true], BrowserColors())
        XCTAssertFalse(defaults.bool(forKey: BrowserPageFrame.hiddenKey))
    }
}
