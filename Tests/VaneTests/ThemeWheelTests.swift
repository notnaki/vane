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

}
