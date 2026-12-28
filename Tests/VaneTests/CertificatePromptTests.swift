import XCTest
@testable import vane

@MainActor final class CertificatePromptTests: XCTestCase {
    func testOnlyTheExactHTTPSNavigationOriginCanPrompt() {
        let destination = URL(string: "https://EXAMPLE.com:8443/article")!
        XCTAssertTrue(CertificateTrust.shouldPrompt(host: "example.com", port: 8443,
                                                    navigationURL: destination))
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "example.com", port: 443,
                                                     navigationURL: destination))
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "cdn.example.com", port: 8443,
                                                     navigationURL: destination))
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "example.com.evil.test", port: 8443,
                                                     navigationURL: destination))
    }

    func testCommittedOrMissingNavigationCannotPrompt() {
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "example.com", port: 443,
                                                     navigationURL: nil))
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "example.com", port: 443,
                                                     navigationURL: URL(string: "http://example.com")))
        XCTAssertFalse(CertificateTrust.shouldPrompt(host: "example.com", port: 443,
                                                     navigationURL: URL(string: "about:blank")))
    }

    func testDefaultHTTPSPortAndCaseInsensitiveHostStillPrompt() {
        XCTAssertTrue(CertificateTrust.shouldPrompt(host: "EXAMPLE.COM", port: 443,
            navigationURL: URL(string: "https://example.com")))
        XCTAssertTrue(CertificateTrust.shouldPrompt(host: "example.com", port: 0,
            navigationURL: URL(string: "https://example.com:443")))
    }

    func testAProfileHasSomethingToForgetOnlyWhileItKeepsAnException() throws {
        let suite = "vane-cert-\(UUID())", previous = CertificateTrust.defaults
        CertificateTrust.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { CertificateTrust.defaults = previous; UserDefaults.dropScratchSuite(suite) }
        let profile = UUID(), other = UUID()
        XCTAssertFalse(CertificateTrust.remembersAny(profile: profile))
        let scope = try XCTUnwrap(CertificateTrust.Scope(profileID: profile, host: "router.test", port: 443))
        CertificateTrust.defaults.set("kept", forKey: CertificateTrust.key(scope: scope, fingerprint: "aa", fault: .selfSigned))
        XCTAssertTrue(CertificateTrust.remembersAny(profile: profile))
        XCTAssertFalse(CertificateTrust.remembersAny(profile: other))
        CertificateTrust.forget(profile: profile)
        XCTAssertFalse(CertificateTrust.remembersAny(profile: profile))
    }
}
