import AppKit
import CryptoKit
import Security
import XCTest
@testable import vane

/// Set up once, before any app singleton can resolve its paths or defaults suite.
@MainActor enum TestEnvironment {
    private static let cleanup: FixtureCleanup = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vane-search-tests-\(UUID())")
        setenv("VANE_DATA_DIR", dir.path, 1)
        let cleanup = FixtureCleanup(directory: dir)
        XCTestObservationCenter.shared.addTestObserver(cleanup)
        return cleanup
    }()

    private static let resourceBaseline: Void = {
        NativeFixtureDiagnostics.emit("resource baseline: " + NativeFixtureDiagnostics.resourceSnapshot())
    }()

    /// CI starts xctest as a launchd job, not from a visible app, so between window-presenting
    /// fixtures it is App Nap eligible: its timers coalesce. Started with `launchctl submit` on
    /// an idle Mac, 64 of its 20ms sleeps in 40s overran 100ms (worst 0.54s); with this
    /// activity, 3 (0.12s). Keeps real-time fixture deadlines independent of how the runner
    /// launched the process.
    private static let appNapOptOut = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .latencyCritical], reason: "Native fixtures measure real-time deadlines")

    /// No test reads or writes the real keychain's Touch ID opt-out markers.
    private static var markersSwapped = false

    static func prepare() {
        _ = appNapOptOut
        _ = cleanup
        NativeFixtureRetirement.registerHostIfEnabled()
        // Deny by default: mounting the Passwords pane prompts, and no fixture may show a
        // real Touch ID sheet. Tests that need a grant install their own.
        #if DEBUG
        if Passwords.authenticator == nil { Passwords.authenticator = { _, done in done(false) } }
        #endif
        if !markersSwapped {
            SecurityOptOut.markers = .memory()
            SecurityOptIn.markers = .memory()
            let fixed = SymmetricKey(size: .bits256)
            LocalSecret.load = { _ in fixed }
            PasswordSeal.setLoader { fixed }
            markersSwapped = true
        }
        _ = resourceBaseline
        _ = approvedPasswordFills
    }

    /// Skips when this machine's keychain takes no items. Asked without Vane's own save, so a
    /// save that broke fails its tests instead of skipping them.
    static func requireKeychain() throws {
        let probe: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "vane-test-probe-\(UUID())"]
        var item = probe
        item[kSecValueData as String] = Data("probe".utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw XCTSkip("Isolated Keychain unavailable: \(status)") }
        SecItemDelete(probe as CFDictionary)
    }

    /// Fixtures that fill a saved password have nobody to answer a system prompt. Cases
    /// about the prompt itself give their tab a gate of its own.
    private static let approvedPasswordFills: Void = {
        PasswordFillGate.shared.authenticate = { _, done in done(true); return nil }
    }()
}

private final class FixtureCleanup: NSObject, XCTestObservation {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    func testBundleDidFinish(_ testBundle: Bundle) {
        UserDefaults.dropScratchSuite(UserDefaults.suiteName(forDataDir: directory.path))
        try? FileManager.default.removeItem(at: directory)
        // cfprefsd writes each emptied suite's plist back when this process exits.
        UserDefaults.sweepScratchSuites()
    }
}
