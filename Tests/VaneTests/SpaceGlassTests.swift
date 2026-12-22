import QuartzCore
import XCTest
@testable import vane

/// A swipe between a light and a dark Space blends the window's blur with its colour. It
/// used to flip with the window's appearance, in one frame near the end of the landing.
@MainActor final class SpaceGlassTests: XCTestCase {
    private func wash(_ appearance: String) -> ThemeWash {
        let profile = Profile(id: UUID(), name: "Glass", colorHex: "#336699")
        var space = Space(name: appearance, profileID: profile.id)
        space.appearance = appearance
        return ThemeWash.space(space, fallback: profile, profiles: [profile], systemDark: false, glass: true)
    }

    func testBlurBlendsWithTheSwipeAndRestsOnOneView() {
        let light = wash("light"), dark = wash("dark")
        let surface = ThemeWashSurface(), glass = SpaceGlassSurface()
        surface.addGlass(glass)
        surface.apply(light, duration: 0)
        XCTAssertFalse(glass.light.isHidden)
        XCTAssertTrue(glass.dark.isHidden)

        surface.track(light.mixed(towards: dark, fraction: 0.4))
        XCTAssertEqual(glass.dark.alphaValue, 0.4, accuracy: 0.001)
        XCTAssertFalse(glass.light.isHidden)
        XCTAssertFalse(glass.dark.isHidden)

        let landing = CABasicAnimation(keyPath: "position")
        landing.duration = 0.3
        let token = surface.animateNative(from: light.mixed(towards: dark, fraction: 0.4), to: dark, animation: landing)
        let fade = glass.dark.layer?.animation(forKey: "opacity") as? CABasicAnimation
        XCTAssertEqual(fade?.fromValue as? Float ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(fade?.duration, 0.3)
        XCTAssertFalse(glass.light.isHidden)

        let late = SpaceGlassSurface()
        surface.addGlass(late)
        XCTAssertNotNil(late.dark.layer?.animation(forKey: "opacity"))

        surface.finishNative(token: token, wash: dark)
        XCTAssertNil(glass.dark.layer?.animation(forKey: "opacity"))
        XCTAssertEqual(glass.dark.alphaValue, 1)
        XCTAssertTrue(glass.light.isHidden)
        XCTAssertFalse(glass.dark.isHidden)
    }
}
