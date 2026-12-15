import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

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
        // Vane answers clipboardRead permission checks in MV3, and reads go through the paste prompt.
        let clipboard = try await limitations(["manifest_version": 3, "optional_permissions": ["clipboardRead"]])
        XCTAssertEqual(clipboard, ["clipboardRead: macOS asks you to confirm each paste, as in Safari."])
        XCTAssertFalse(clipboard.contains(where: ExtensionDiagnostics.isUnsupported))
        // Vane provides side panels itself, though WebKit does not know the permission.
        let sidePanel = try await limitations(["permissions": ["sidePanel"], "side_panel": ["default_path": "panel.html"]])
        XCTAssertEqual(sidePanel.count, 1, "\(sidePanel)")
        XCTAssertFalse(sidePanel.contains(where: ExtensionDiagnostics.isUnsupported), "\(sidePanel)")
    }

    func testEmbeddedExtensionPageRecognizesItsOwnOrigin() async throws {
        let url = folder.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        manifest["web_accessible_resources"] = [["resources": ["frame.html", "frame.js"], "matches": ["https://example.test/*"]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        try Data(#"<script src="frame.js"></script>"#.utf8).write(to: folder.appendingPathComponent("frame.html"))
        try Data("parent.postMessage([location.protocol, chrome.runtime.getURL('')], '*')".utf8)
            .write(to: folder.appendingPathComponent("frame.js"))
        let context = try await load()
        let tab = Tab(profileID: profile)
        defer { tab.tearDown() }
        let frame = context.baseURL.appendingPathComponent("frame.html")
        tab.web.loadHTMLString("""
            <script>window.addEventListener('message', e => { window.result = [...e.data, e.origin]; document.title = 'ready'; });</script>
            <iframe src="\(frame.absoluteString)"></iframe>
            """, baseURL: URL(string: "https://example.test/"))
        let limit = ContinuousClock.now + .seconds(5)
        while tab.web.title != "ready", ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        let result = try await tab.web.evaluateJavaScript("window.result")
        XCTAssertEqual(result as? [String], ["safari-web-extension:", context.baseURL.absoluteString,
                                              "safari-web-extension://" + (try XCTUnwrap(context.baseURL.host))])
    }

    func testNewTabOpensTheEnabledExtensionsOwnPage() async throws {
        let manifestURL = folder.appendingPathComponent("manifest.json")
        let bytes = try Data(contentsOf: manifestURL)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        manifest["chrome_url_overrides"] = ["newtab": "options.html?mode=newtab"]
        manifest["permissions"] = ["storage", "system.cpu"]
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let context = try await load()
        let host = ExtensionHost.host(for: profile)
        let path = try XCTUnwrap(host.path(of: context))
        defer { try? host.remove(folder: path) }
        let target = try XCTUnwrap(host.newTabOverride?.url)
        XCTAssertEqual(target.host, context.baseURL.host)
        XCTAssertEqual(target.path, "/options.html")
        XCTAssertEqual(target.query, "mode=newtab")

        let store = TabStore(profileID: profile, session: [])
        defer { TabStore.all.removeAll { $0 === store } }
        store.newTab(nil)
        XCTAssertNil(store.palette)
        let tab = try XCTUnwrap(store.active)
        defer { tab.tearDown() }
        let deadline = ContinuousClock.now + .seconds(8)
        while tab.web.title != "Extension fixture", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(tab.web.title, "Extension fixture")
        XCTAssertEqual(tab.web.url, target)
        let version = try await tab.web.evaluateJavaScript("globalThis.browser?.runtime?.getManifest().version")
        XCTAssertEqual(version as? String, "1.0")
        let bridge = try await tab.web.evaluateJavaScript("typeof chrome.system?.cpu?.getInfo")
        XCTAssertEqual(bridge as? String, "function")

        let extensionWeb = tab.web
        let ordinaryURL = URL(string: "about:blank?ordinary-tab")!
        tab.go(ordinaryURL)
        XCTAssertFalse(tab.web === extensionWeb)
        XCTAssertNil(tab.extensionPageContext)

        store.newTab(nil)
        let replacement = try XCTUnwrap(store.active)
        try host.disable(path)
        XCTAssertNil(host.newTabOverride?.url)
        XCTAssertFalse(store.tabs.contains { $0 === replacement })
        XCTAssertTrue(store.tabs.contains { $0 === tab })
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

    func testWorkerExtensionLoadsDotPrefixedContentResourcesInBothWorlds() async throws {
        let manifest = Data("""
            {
                "manifest_version": 3,
                "name": "Relative content paths",
                "version": "1.0",
                "permissions": ["storage"],
                "background": {"service_worker": "worker.js"},
                "content_scripts": [
                    {"matches": ["https://example.test/*"], "world": "MAIN", "js": ["./main.js"]},
                    {"matches": ["https://example.test/*"], "js": ["././content.js"], "css": ["./content.css"]}
                ]
            }
            """.utf8)
        try manifest.write(to: folder.appendingPathComponent("manifest.json"))
        try Data("""
            const resourceURL = chrome.runtime.getURL;
            if (!resourceURL('content.js')?.endsWith('/content.js')) throw new Error('Unbound getURL');
            """.utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("window.vaneMainFixture = navigator.userAgent;".utf8).write(to: folder.appendingPathComponent("main.js"))
        try Data(":root { --vane-fixture: applied; }".utf8).write(to: folder.appendingPathComponent("content.css"))
        try Data("""
            document.documentElement.dataset.vaneIsolatedAgent = navigator.userAgent;
            chrome.storage.managed.get().then(policy => {
                document.documentElement.dataset.vaneExtension = JSON.stringify(policy);
            });
            """.utf8).write(to: folder.appendingPathComponent("content.js"))

        _ = try await load()
        let tab = Tab(profileID: profile)
        defer { tab.tearDown() }
        tab.web.customUserAgent = safariUA
        tab.web.loadHTMLString("<title>Relative content fixture</title>", baseURL: URL(string: "https://example.test/page"))
        let deadline = ContinuousClock.now + .seconds(10)
        while tab.web.isLoading || tab.web.title != "Relative content fixture" {
            guard ContinuousClock.now < deadline else {
                XCTFail("Relative content fixture did not load")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let applied = try await tab.web.evaluateJavaScript("""
            window.vaneMainFixture === navigator.userAgent &&
            /Safari/.test(navigator.userAgent) && !/Chrom/.test(navigator.userAgent) &&
            /Chrom/.test(document.documentElement.dataset.vaneIsolatedAgent) &&
            document.documentElement.dataset.vaneExtension === '{}' &&
            getComputedStyle(document.documentElement).getPropertyValue('--vane-fixture').trim() === 'applied'
            """)
        XCTAssertEqual(applied as? Bool, true)

        let codeStore = ExtensionCodeStore(profileID: profile)
        let path = folder.resolvingSymlinksInPath().path
        let record = try XCTUnwrap(codeStore.records()[path])
        let acceptedManifest = codeStore.resources(for: record).appendingPathComponent("manifest.json")
        XCTAssertEqual(try Data(contentsOf: acceptedManifest), manifest)
    }

    func testWorkerAdaptationPreservesPublicResourceScopeAndEmptyAction() async throws {
        let externalExtension = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/*"
        let manifest: [String: Any] = [
            "manifest_version": 3, "name": "Manifest fixture", "version": "1",
            "background": ["service_worker": "worker.js"], "action": ["default_popup": "options.html"],
            "commands": ["_execute_action": [String: String]()],
            "web_accessible_resources": [
                ["resources": ["worker.js"], "matches": [externalExtension]],
                ["resources": ["options.html"], "matches": [externalExtension, "https://example.test/*"]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("self.started = true;".utf8).write(to: folder.appendingPathComponent("worker.js"))
        let context = try await load()
        let groups = try XCTUnwrap(context.webExtension.manifest["web_accessible_resources"] as? [[String: [String]]])
        XCTAssertEqual(groups, [["resources": ["options.html"], "matches": ["https://example.test/*"]]])
        XCTAssertTrue(context.commands.contains { $0.id == "_execute_action" })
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
