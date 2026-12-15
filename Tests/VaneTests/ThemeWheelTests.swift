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
