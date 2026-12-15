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
        XCTAssertEqual(themes.surface(dark: false).transparency, 0.6)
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
        defaults.set("#135DB4", forKey: "browserThemeColor")
        defaults.set(true, forKey: "browserSeparateEmptyPageColor")
        defaults.set("#12ABCD", forKey: "browserEmptyPageColor")
        let themes = BrowserThemes(defaults: defaults)
        XCTAssertEqual(themes[true], themes[false])
        XCTAssertEqual(themes[false].sidebar, .color("#135DB4"))
        XCTAssertTrue(themes[false].separateEmpty)
        XCTAssertFalse(themes.glass)
        themes.glass = true
        themes.separate = true
        themes[true].accent = "#903BA3"
        themes[true].sidebar = .color("#8E8E93")
        XCTAssertEqual(themes[true].accentColor?.hex, "#903BA3")
        XCTAssertEqual(themes[false].accentColor?.hex, "#135DB4")
        themes.separate = false
        XCTAssertEqual(themes[true], themes[false])

        let restored = BrowserThemes(defaults: defaults)
        XCTAssertTrue(restored.glass)
        restored.separate = true
        XCTAssertEqual(restored[true].sidebar, .color("#8E8E93"))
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
