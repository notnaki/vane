import AppKit
import XCTest
import NativeTestHostBootstrap

// Also keeps the bootstrap's constructor object linked into the test bundle.
@MainActor final class NativeApplicationLoopSmokeTests: XCTestCase {
    func testNativeHostBootstrapPrecedesAppKit() throws {
        XCTAssertTrue(VaneNativeTestHostBootstrapRan(), "The test-only bootstrap object must be linked")
        XCTAssertTrue(VaneNativeTestHostBootstrapWasEarly(), "The workaround must run before NSApplication is created")
        XCTAssertTrue(VaneNativeTestHostBootstrapConfigured(), "Late or ineffective AppKit setup must fail clearly")
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let enabled = try XCTUnwrap(arguments["NSEventConcurrentProcessingEnabled"] as? Bool)
        XCTAssertFalse(enabled, "Only this process's volatile argument domain configures the test host")
    }
}
