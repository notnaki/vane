import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class ExtensionCompatibilityTests: XCTestCase {
    private var profile: UUID!
    private var ownedProfiles = Set<UUID>()
    private var folder: URL!
    private var views: [WKWebView] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        ownedProfiles.insert(profile)
        folder = Store.directory.appendingPathComponent("compat-extension-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Compatibility Fixture","version":"1.0","permissions":["storage"],"options_ui":{"page":"options.html"},"content_scripts":[{"matches":["https://example.test/*"],"js":["content.js"]}]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<title>Extension fixture</title><p>Synthetic extension</p>".utf8)
            .write(to: folder.appendingPathComponent("options.html"))
        try Data("document.documentElement.dataset.vaneExtension='executed';".utf8)
            .write(to: folder.appendingPathComponent("content.js"))
    }

    override func tearDown() async throws {
        for view in views { view.stopLoading(); view.removeFromSuperview() }
        views.removeAll()
        func removeInstallations() {
            let host = ExtensionHost.host(for: profile)
            for context in host.installed { host.remove(context) }
            ExtensionHost.forget(profile)
        }
        removeInstallations()
        ScopedPaths.remove(path: folder.path, from: ExtensionHost.key(for: profile))
        ExtensionConsent.remove(for: folder, profileID: profile)
        try? FileManager.default.removeItem(at: folder)
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    func testDeletingProfileRemovesOnlyItsExtensionIdentities() {
        let manager = ProfileManager.shared
        let deleted = manager.create(name: "Extension deletion fixture")
        let retained = manager.create(name: "Extension retained fixture")
        let deletedKey = ProfileManager.defaultsKey("extensionIdentifiers", deleted.id)
        let retainedKey = ProfileManager.defaultsKey("extensionIdentifiers", retained.id)
        defer {
            _ = manager.delete(deleted.id)
            _ = manager.delete(retained.id)
            UserDefaults.vane.removeObject(forKey: deletedKey)
            UserDefaults.vane.removeObject(forKey: retainedKey)
        }
        UserDefaults.vane.set([folder.path: UUID().uuidString], forKey: deletedKey)
        UserDefaults.vane.set([folder.path: UUID().uuidString], forKey: retainedKey)
        XCTAssertTrue(manager.delete(deleted.id))
        XCTAssertNil(UserDefaults.vane.object(forKey: deletedKey))
        XCTAssertNotNil(UserDefaults.vane.object(forKey: retainedKey))
    }

    private func load() async throws -> WKWebExtensionContext {
        let host = ExtensionHost.host(for: profile)
        let accepted = try await host.load(folder, installing: true) { _ in true }
        XCTAssertTrue(accepted)
        return try XCTUnwrap(host.installed.first)
    }

    func testBlockingWebRequestIsDisclosedEvenWhenWebKitRecognizesThePermission() async throws {
        let manifest: [String: Any] = ["manifest_version": 2, "name": "Request filter", "version": "1",
            "permissions": ["webRequest", "webRequestBlocking", "<all_urls>"]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let ext = try await WKWebExtension(resourceBaseURL: folder)
        let limitations = ExtensionDiagnostics.limitations(manifest, extension: ext)
        XCTAssertTrue(limitations.contains { $0.contains("webRequestBlocking") && $0.contains("cannot cancel") },
            "Recognizing MV2 is insufficient: consent must disclose ineffective request cancellation")
    }

    func testMissingCapabilitiesAndKeysCountAsUnsupportedButPartialSupportDoesNot() async throws {
        func limitations(_ extra: [String: Any]) async throws -> [String] {
            let manifest = (["manifest_version": 2, "name": "Fixture", "version": "1"] as [String: Any]).merging(extra) { $1 }
            try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
            let ext = try await WKWebExtension(resourceBaseURL: folder)
            return ExtensionDiagnostics.limitations(manifest, extension: ext)
        }
        let recognized = try await limitations(["permissions": ["storage", "tabs"]])
        XCTAssertFalse(recognized.contains(where: ExtensionDiagnostics.isUnsupported), "\(recognized)")
        let partial = try await limitations(["permissions": ["webRequestBlocking"]]).filter { $0.contains("cannot cancel") }
        XCTAssertEqual(partial.count, 1)
        XCTAssertFalse(partial.contains(where: ExtensionDiagnostics.isUnsupported), "A partial-support note alone is not a missing feature")
        // Saved records hold these lines verbatim, so the wording must not drift.
        let tabCapture = try await limitations(["permissions": ["tabCapture"]])
        XCTAssertEqual(tabCapture, ["tabCapture: this WebKit version does not recognize this capability."])
        for extra: [String: Any] in [["permissions": ["tabCapture"]], ["permissions": ["nativeMessaging"]], ["omnibox": [:]]] {
            let missing = try await limitations(extra)
            XCTAssertTrue(missing.contains(where: ExtensionDiagnostics.isUnsupported), "\(extra): \(missing)")
        }
        // Vane provides side panels itself, though WebKit does not know the permission.
        let sidePanel = try await limitations(["permissions": ["sidePanel"], "side_panel": ["default_path": "panel.html"]])
        XCTAssertEqual(sidePanel.count, 1, "\(sidePanel)")
        XCTAssertFalse(sidePanel.contains(where: ExtensionDiagnostics.isUnsupported), "\(sidePanel)")
    }

    private func options(_ context: WKWebExtensionContext) async throws -> WKWebView {
        let config = try XCTUnwrap(context.webViewConfiguration)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 500, height: 300), configuration: config)
        views.append(view)
        view.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isLoading || view.title != "Extension fixture" {
            if ContinuousClock.now >= deadline { throw NSError(domain: "ExtensionLoadTimeout", code: 1) }
            try await Task.sleep(for: .milliseconds(20))
        }
        return view
    }

    func testApprovedContentScriptExecutesOnlyInItsProfileAndMatchingOrigin() async throws {
        _ = try await load()
        let tab = Tab(profileID: profile)
        let otherProfile = UUID()
        ownedProfiles.insert(otherProfile)
        let other = Tab(profileID: otherProfile)
        let privateTab = Tab(isPrivate: true)
        defer {
            tab.tearDown(); other.tearDown(); privateTab.tearDown()
            ExtensionHost.forget(other.profileID)
        }
        for candidate in [tab, other, privateTab] {
            candidate.web.loadHTMLString("<title>Content fixture</title>", baseURL: URL(string: "https://example.test/page"))
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while [tab, other, privateTab].contains(where: { $0.web.isLoading || $0.web.title != "Content fixture" }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let executed = try await tab.web.evaluateJavaScript("document.documentElement.dataset.vaneExtension ?? 'missing'")
        XCTAssertEqual(executed as? String, "executed")
        for candidate in [other, privateTab] {
            let isolated = try await candidate.web.evaluateJavaScript("document.documentElement.dataset.vaneExtension ?? 'missing'")
            XCTAssertEqual(isolated as? String, "missing")
        }
        tab.web.loadHTMLString("<title>Other origin</title>", baseURL: URL(string: "https://other.test/"))
        while tab.web.isLoading || tab.web.title != "Other origin" {
            if ContinuousClock.now >= deadline { throw NSError(domain: "ContentScriptTimeout", code: 1) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let unmatched = try await tab.web.evaluateJavaScript("document.documentElement.dataset.vaneExtension ?? 'missing'")
        XCTAssertEqual(unmatched as? String, "missing")
    }

}

@MainActor final class ExtensionAccessPromptTests: XCTestCase {
    func testReturnDeniesRuntimeAccess() {
        let buttons = ExtensionHost.accessAlert("Fixture", ["tabs"]).buttons
        XCTAssertEqual(buttons.map(\.title), ["Deny", "Allow"])
        XCTAssertEqual(buttons[0].keyEquivalent, "\r")
        XCTAssertNotEqual(buttons[1].keyEquivalent, "\r")
        XCTAssertEqual(ExtensionHost.accessRows(["tabs", "https://example.com/", "<all_urls>"]).map(\.title),
                       ["All websites", "https://example.com/", "Read tab titles and URLs"])
    }
}
