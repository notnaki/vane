import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class BrowserIdentityTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        TestEnvironment.prepare()
    }

    private func withUserAgent(_ value: String?, run: () async throws -> Void) async throws {
        let previous = UserDefaults.vane.object(forKey: "userAgent")
        UserDefaults.vane.set(value, forKey: "userAgent")
        defer { UserDefaults.vane.set(previous, forKey: "userAgent") }
        try await run()
    }

    func testExplicitAlternateIdentitiesArePreserved() async throws {
        for choice in Settings.userAgents.dropFirst() {
            try await withUserAgent(choice.value) {
                let tab = Tab(isPrivate: true)
                defer { tab.tearDown() }
                XCTAssertEqual(tab.web.customUserAgent, choice.value)
            }
        }
    }

    func testSafariUpdateCanLeadTheOperatingSystemVersion() {
        let system = OperatingSystemVersion(majorVersion: 26, minorVersion: 2, patchVersion: 0)
        XCTAssertEqual(BrowserIdentity.safariVersion(installed: "26.4", system: system), "26.4")
        XCTAssertEqual(BrowserIdentity.safariVersion(installed: "27.0.1", system: system), "27.0.1")
    }

    func testMissingOrInvalidSafariMetadataFallsBackToSystemVersion() {
        let system = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 2)
        for installed in [nil, "", "27..1", "27.beta", "18.0", "27.-1"] as [String?] {
            XCTAssertEqual(BrowserIdentity.safariVersion(installed: installed, system: system), "27.1")
        }
    }

    func testChoosingDefaultPersistsAnAutomaticIdentity() async throws {
        try await withUserAgent(Settings.userAgents[1].value) {
            Settings.userAgent = safariUA
            XCTAssertEqual(UserDefaults.vane.string(forKey: "userAgent"), "")
            XCTAssertEqual(Settings.userAgent, safariUA)
        }
    }
}
