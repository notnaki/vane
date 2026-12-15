import XCTest
@testable import vane

final class ThemeWheelTests: XCTestCase {
}

extension ThemeWheelTests {

    func testP3PaletteSurvivesPersistenceAndLegacyChangesInvalidateIt() throws {
        var space = Space(name: "Theme", profileID: UUID())
        let green = ThemeColor(red: 0, green: 1, blue: 0)
        Spaces.setPalette([green], on: &space)
        let restored = try JSONDecoder().decode(Space.self, from: JSONEncoder().encode(space))
        XCTAssertEqual(Spaces.palette(of: restored), [green])
        XCTAssertEqual(restored.colorHex, green.hex)
        Spaces.setThemeColors(["#808080"], on: &space)
        XCTAssertNil(space.themePalette)
        XCTAssertEqual(Spaces.palette(of: space), [ThemeColor(hex: "#808080")!])
    }

    func testGroundStaysReadableAgainstItsAppearance() {
        let black = ThemeColor(red: 0, green: 0, blue: 0), white = ThemeColor(red: 1, green: 1, blue: 1)
        XCTAssertGreaterThanOrEqual(black.ground(strength: 1, dark: false).luminance, ThemeColor.lightGroundFloor - 0.005)
        XCTAssertLessThanOrEqual(white.ground(strength: 1, dark: true).luminance, ThemeColor.darkGroundCeiling + 0.005)
        // Colours already on the right side, and preset swatches, are left alone.
        XCTAssertEqual(white.ground(strength: 1, dark: false), white)
        XCTAssertEqual(black.ground(strength: 1), black)
    }
}

extension ThemeWheelTests {
    func testSwitchingToSpaceColorsPreservesSharedColorAcrossLaunches() throws {
        var colors = BrowserColors()
        XCTAssertTrue(colors.usesSpaceColors)
        colors.sidebar = "#3657AF"
        colors.usesSpaceColors = true
        XCTAssertNil(colors.sidebarColor)
        var restored = try JSONDecoder().decode(BrowserColors.self, from: JSONEncoder().encode(colors))
        restored.usesSpaceColors = false
        XCTAssertEqual(restored.sidebar, "#3657AF")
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

    func testBackgroundStyleIsIndependentOfColorSource() throws {
        var colors = BrowserColors()
        for perSpace in [true, false] {
            colors.usesSpaceColors = perSpace
            colors.transparency = 0.75
            XCTAssertEqual(colors.backgroundOpacity(glass: false), 1)
            XCTAssertEqual(colors.backgroundOpacity(glass: true), 0.25)
        }
        let legacy = Data(##"{"sidebar":"#135DB4","opacity":0.5,"accent":"","command":"","border":"","separateEmpty":false,"empty":""}"##.utf8)
        let restored = try JSONDecoder().decode(BrowserColors.self, from: legacy)
        XCTAssertEqual(restored.backgroundOpacity(glass: true), 0.2, accuracy: 0.001)
        XCTAssertEqual(restored.backgroundOpacity(glass: false), 1)
    }

    @MainActor func testSidebarPreviewOnlyPersistsFinalPalette() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = BrowserThemes(defaults: defaults)
        themes[false].sidebar = "#135DB4"
        themes.separate = true
        var live = themes[true]
        for step in 1...8 {
            live.transparency = Double(step) / 10
            themes.previewSidebar(live, dark: true)
        }
        XCTAssertEqual(themes.surface(dark: true), live)
        XCTAssertEqual(themes.surface(dark: false).transparency, 0.6)
        XCTAssertEqual(BrowserThemes(defaults: defaults)[true].transparency, 0.6)
        themes.finishPreview()
        XCTAssertEqual(BrowserThemes(defaults: defaults)[true], live)

        live.sidebar = "#FA413B"
        themes.previewSidebar(live, dark: true)
        themes.separate = false
        XCTAssertEqual(themes.surface(dark: true).sidebar, "#135DB4")
        themes.separate = true
        XCTAssertEqual(themes[true], live)
        themes.previewSidebar(live, dark: false)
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
        XCTAssertEqual(restored[false].sidebar, "#135DB4")
        XCTAssertEqual(restored[true].sidebar, "#903BA3")
    }

    @MainActor func testOlderMixedSidebarSourcesKeepDarkSwatch() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = BrowserColors()
        var dark = base
        dark.sidebar = "#903BA3"
        let data = try JSONEncoder().encode(["base": base, "dark": dark])
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        saved["separate"] = true
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "browserColorPalettes")
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertTrue(themes[true].usesSpaceColors)
        themes.usesSpaceColors = false
        XCTAssertEqual(themes[true].sidebar, "#903BA3")
    }

    @MainActor func testBrowserPalettesKeepIndependentDarkOverridesWhenRelinked() throws {
        let suite = "vane.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("#135DB4", forKey: "browserThemeColor")
        defaults.set(true, forKey: "browserSeparateEmptyPageColor")
        defaults.set("#12ABCD", forKey: "browserEmptyPageColor")
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertEqual(themes[true], themes[false])
        XCTAssertEqual(themes[false].sidebar, "#135DB4")
        XCTAssertTrue(themes[false].separateEmpty)
        XCTAssertFalse(themes.glass)
        themes.glass = true
        themes.separate = true
        themes[true].accent = "#903BA3"
        themes[true].sidebar = "#8E8E93"
        XCTAssertEqual(themes[true].accentColor?.hex, "#903BA3")
        XCTAssertEqual(themes[false].accentColor?.hex, "#135DB4")
        themes.separate = false
        XCTAssertEqual(themes[true], themes[false])

        let restored = BrowserThemes(defaults: defaults)
        XCTAssertTrue(restored.glass)
        restored.separate = true
        XCTAssertEqual(restored[true].sidebar, "#8E8E93")
        XCTAssertEqual(restored[false].empty, "#12ABCD")
        defaults.set(true, forKey: BrowserPageFrame.hiddenKey)
        restored.reset()
        let reset = BrowserThemes(defaults: defaults)
        XCTAssertFalse(reset.separate)
        XCTAssertFalse(reset.glass)
        XCTAssertEqual(reset[true], BrowserColors())
        XCTAssertFalse(defaults.bool(forKey: BrowserPageFrame.hiddenKey))
    }
}
