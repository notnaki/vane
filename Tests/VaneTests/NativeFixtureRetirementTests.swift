import XCTest
@testable import vane

// scripts/run-native-tests.py calls this by name to retire fixture backends; not a regression test.
@MainActor final class NativeFixtureRetirementTests: XCTestCase {
    func testRetireManifest() async throws {
        try await NativeFixtureRetirement.retireManifest()
    }
}
