import AppKit
import ExtensionResourceBridge
import CryptoKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

@MainActor final class ExtensionUserAgentTests: XCTestCase {
    private var profile: UUID!
    private var ownedProfiles: Set<UUID> = []
    private var folder: URL!
    private var previousUserAgent: Any?
    private var forcedBackgroundUserAgent: String?
    #if DEBUG
    private var backgroundObservations: [ObjectIdentifier: BackgroundObservation] = [:]
    private var backgroundObservers: [BackgroundObserver] = []

    @MainActor private final class BackgroundObserver {
        weak var host: ExtensionHost?
        let previous: ((WKWebView, WKWebExtensionContext) -> Void)?

        init(host: ExtensionHost, previous: ((WKWebView, WKWebExtensionContext) -> Void)?) {
            self.host = host
            self.previous = previous
        }

        func restore() { host?.backgroundCreationObserver = previous }
    }

    private func observeBackgroundCreation(of host: ExtensionHost) throws {
        guard !backgroundObservers.contains(where: { $0.host === host }) else { return }
        let expectedStore = try XCTUnwrap(host.controller.configuration.defaultWebsiteDataStore)
        let previous = host.backgroundCreationObserver
        backgroundObservers.append(BackgroundObserver(host: host, previous: previous))
        // The observer stays active through the actual popup/worker reply, including
        // WebKit background recreation. Teardown restores every still-live host.
        host.backgroundCreationObserver = { [weak self] web, context in
            previous?(web, context)
            guard let self else { return }
            let identity = ObjectIdentifier(context)
            self.backgroundObservations[identity] = BackgroundObservation(web, context: context, expectedStore: expectedStore)
            if let forced = self.forcedBackgroundUserAgent { web.customUserAgent = forced }
        }
    }

    // Inspect only the real callback view. The snapshot retains no WebKit object.
    @MainActor private final class BackgroundObservation {
        weak var context: WKWebExtensionContext?
        let controllerMatchesContext: Bool
        let identifiersMatch: Bool
        let persistenceMatches: Bool

        init(_ web: WKWebView, context: WKWebExtensionContext, expectedStore: WKWebsiteDataStore) {
            self.context = context
            let configuration = web.configuration
            controllerMatchesContext = configuration.webExtensionController === context.webExtensionController
            let actualStore = configuration.websiteDataStore
            identifiersMatch = actualStore.identifier == expectedStore.identifier
            persistenceMatches = actualStore.isPersistent == expectedStore.isPersistent
        }
    }

    private func assertBackgroundOwnership(for context: WKWebExtensionContext,
                                           file: StaticString = #filePath, line: UInt = #line) {
        guard let observation = backgroundObservations[ObjectIdentifier(context)], observation.context === context else {
            XCTFail("Background ownership must be observed for this actual context", file: file, line: line)
            return
        }
        XCTAssertTrue(observation.controllerMatchesContext, "Background must use its context controller", file: file, line: line)
        XCTAssertTrue(observation.identifiersMatch, "Background must use the selected profile's store identifier", file: file, line: line)
        XCTAssertTrue(observation.persistenceMatches, "Background must retain the selected profile's persistence", file: file, line: line)
    }
    #endif

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        previousUserAgent = UserDefaults.vane.object(forKey: "userAgent")
        UserDefaults.vane.removeObject(forKey: "userAgent")
        profile = UUID()
        ownedProfiles.insert(profile)
        folder = Store.directory.appendingPathComponent("user-agent-extension-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        #if DEBUG
        for observer in backgroundObservers { observer.restore() }
        backgroundObservers.removeAll()
        #endif
        func removeInstallations() {
            let host = ExtensionHost.host(for: profile)
            for context in host.installed { host.remove(context) }
            ExtensionHost.forget(profile)
        }
        removeInstallations()
        #if DEBUG
        backgroundObservations.removeAll()
        #endif
        UserDefaults.vane.set(previousUserAgent, forKey: "userAgent")
        Settings.apply()
        try? FileManager.default.removeItem(at: folder)
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    private func install(version: Int, in targetProfile: UUID? = nil, module: Bool = false, generated: Bool = false, workerPath: String = "background.js", hashbang: Bool = false, strict: Bool = false, reusePage: Bool = false, cycle: Bool = false, importsDependency: Bool = false, pageBackground: Bool = false, popupContent: String = "") async throws -> WKWebExtensionContext {
        #if DEBUG
        backgroundObservations.removeAll()
        #endif
        var manifest: [String: Any] = ["manifest_version": version, "name": "User Agent Fixture",
            "version": "1.0", "permissions": ["storage"], "optional_permissions": ["alarms", "notifications"]]
        manifest[version == 2 ? "browser_action" : "action"] = ["default_popup": "popup.html"]
        manifest["background"] = version == 2
            ? ["scripts": importsDependency ? ["dependency.js", workerPath] : [workerPath], "persistent": true] as [String: Any]
            : (module ? ["service_worker": workerPath, "type": "module"] : ["service_worker": workerPath])
        if generated || pageBackground {
            var background: [String: Any] = ["scripts": pageBackground && importsDependency ? ["dependency.js", workerPath] : [workerPath],
                "preferred_environment": [pageBackground ? "document" : "service_worker"]]
            if module { background["type"] = "module" }
            manifest["background"] = background
        }
        if reusePage { manifest["options_ui"] = ["page": "reused.html"] }
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let workerURL = folder.appendingPathComponent(workerPath)
        try FileManager.default.createDirectory(at: workerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dependencySource = (module && cycle ? "import './\(workerURL.lastPathComponent)';\n" : "") + "globalThis.dependencyStartupIdentity = navigator.userAgent;" + (module ? " globalThis.dependencyURL = import.meta.url;" : "")
        let dependencyDirectory = generated && !module && importsDependency ? folder! : workerURL.deletingLastPathComponent()
        try Data(dependencySource.utf8).write(to: dependencyDirectory.appendingPathComponent("dependency.js"))
        try Data("<title>Reused worker source</title><script \(module ? "type='module'" : "") src='/\(workerPath)'></script>".utf8)
            .write(to: folder.appendingPathComponent("reused.html"))
        let dependency = (hashbang ? "#!/usr/bin/env javascript\n" : "") + (strict ? "'use strict';\n" : "") + (module ? "import './dependency.js';\n" : importsDependency && version == 3 && !pageBackground ? "importScripts('./dependency.js');\n" : "")
        let cycleCounter = cycle ? "globalThis.vendorEntryExecutions = (globalThis.vendorEntryExecutions ?? 0) + 1;\n" : ""
        try Data((dependency + cycleCounter + """
            const startupUserAgent = globalThis.dependencyStartupIdentity ?? navigator.userAgent;
            globalThis.entryStartupIdentity = startupUserAgent;
            const birthNonce = crypto.randomUUID();
            const sourceURL = \(module ? "import.meta.url" : "self.location.href");
            const strictAtStartup = (function() { return this === undefined; })();
            browser.runtime.onMessage.addListener(async () => ({startup: startupUserAgent, current: navigator.userAgent,
              nonce: birthNonce, saved: (await chrome.storage.local.get('workerSaved')).workerSaved ?? 'missing',
              aliases: String(chrome.runtime.id === browser.runtime.id), strict: String(strictAtStartup),
              url: sourceURL, workerURL: self.location.href, entryRuns: String(globalThis.vendorEntryExecutions ?? 1), revision: globalThis.packageRevision ?? 'initial', cache: self.registration?.updateViaCache ?? 'none', scope: self.registration?.scope ?? 'none', activeURL: self.registration?.active?.scriptURL ?? 'none', dependencyURL: globalThis.dependencyURL ?? 'none'}));
            """).utf8).write(to: workerURL)
        try Data("<title>UA fixture</title><script src='popup.js'></script>\(popupContent)".utf8)
            .write(to: folder.appendingPathComponent("popup.html"))
        try Data("""
            window.startupUserAgent = navigator.userAgent;
            browser.runtime.sendMessage('identity').then(reply => { window.backgroundIdentity = reply; });
            """.utf8).write(to: folder.appendingPathComponent("popup.js"))
        let host = ExtensionHost.host(for: targetProfile ?? profile)
        #if DEBUG
        try observeBackgroundCreation(of: host)
        #endif
        let accepted = try await host.load(folder, installing: true) { _ in true }
        XCTAssertTrue(accepted)
        let context = try XCTUnwrap(host.loaded.first { $0.path == folder.path }?.context)
        #if DEBUG
        assertBackgroundOwnership(for: context)
        #endif
        return context
    }

    private func popup(_ context: WKWebExtensionContext, for tab: Tab? = nil) async throws -> (WKWebExtension.Action, WKWebView) {
        let host = ExtensionHost.host(for: profile)
        let action = try XCTUnwrap(host.action(context, for: tab))
        let web = try XCTUnwrap(host.popupWebView(for: action))
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if !web.isLoading {
                let ready = (try? await web.evaluateJavaScript("typeof window.backgroundIdentity === 'object'")) as? Bool == true
                if ready { return (action, web) }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "ExtensionUserAgentTests.PopupTimeout", code: 1)
    }

    private func assertIdentity(in web: WKWebView, context: WKWebExtensionContext, expected: String, startup: String? = nil,
                                scenario: String = "Extension", expectedStore: WKWebsiteDataStore? = nil,
                                checkingBackgroundIdentity: Bool = true,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let configuration = web.configuration
        XCTAssertTrue(configuration.webExtensionController === context.webExtensionController,
                      "\(scenario): popup must use its context controller", file: file, line: line)
        assertStore(configuration.websiteDataStore,
                    matches: expectedStore ?? ExtensionHost.host(for: profile).controller.configuration.defaultWebsiteDataStore,
                    scenario: "\(scenario) popup", file: file, line: line)
        let identity = try await web.evaluateJavaScript("({popup:window.startupUserAgent, background:window.backgroundIdentity.startup, current:window.backgroundIdentity.current})") as? [String: String]
        #if DEBUG
        assertBackgroundOwnership(for: context, file: file, line: line)
        #endif
        XCTAssertEqual(identity?["popup"], expected, "\(scenario): Popup startup", file: file, line: line)
        if checkingBackgroundIdentity {
            XCTAssertEqual(identity?["background"], startup ?? expected, "\(scenario): Background startup", file: file, line: line)
            XCTAssertEqual(identity?["current"], expected, "\(scenario): Background current", file: file, line: line)
        }
    }

    private func assertStore(_ actual: WKWebsiteDataStore, matches expected: WKWebsiteDataStore,
                             scenario: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(actual.identifier == expected.identifier, "\(scenario): store identifier", file: file, line: line)
        XCTAssertEqual(actual.isPersistent, expected.isPersistent, "\(scenario): persistence", file: file, line: line)
        // Nil identifiers alone cannot distinguish different ephemeral stores.
        if !expected.isPersistent {
            XCTAssertTrue(actual === expected, "\(scenario): private session", file: file, line: line)
        }
    }

    func testBrowserAndExtensionControllersPreserveProfileStorageIsolation() async throws {
        let otherProfile = UUID()
        ownedProfiles.insert(otherProfile)
        defer { ExtensionHost.forget(otherProfile) }
        let browser = Tab.configuration(profileID: profile, blocking: false)
        let otherBrowser = Tab.configuration(profileID: otherProfile, blocking: false)
        let privateBrowser = Tab.configuration(isPrivate: true, blocking: false)
        let extensions = ExtensionHost.host(for: profile).controller
        let otherExtensions = ExtensionHost.host(for: otherProfile).controller
        let privateExtensions = ExtensionHost.host(for: Profile.incognito.id).controller
        let seed = try XCTUnwrap(extensions.configuration.webViewConfiguration)
        let otherSeed = try XCTUnwrap(otherExtensions.configuration.webViewConfiguration)
        let privateSeed = try XCTUnwrap(privateExtensions.configuration.webViewConfiguration)

        XCTAssertFalse(extensions === otherExtensions)
        XCTAssertFalse(extensions === privateExtensions)
        XCTAssertFalse(otherExtensions === privateExtensions)
        XCTAssertTrue(browser.websiteDataStore === ProfileManager.dataStore(for: profile))
        XCTAssertTrue(otherBrowser.websiteDataStore === ProfileManager.dataStore(for: otherProfile))
        XCTAssertFalse(browser.websiteDataStore === otherBrowser.websiteDataStore)
        XCTAssertTrue(extensions.configuration.defaultWebsiteDataStore === browser.websiteDataStore)
        XCTAssertTrue(otherExtensions.configuration.defaultWebsiteDataStore === otherBrowser.websiteDataStore)
        XCTAssertTrue(browser.websiteDataStore.isPersistent)
        XCTAssertTrue(otherBrowser.websiteDataStore.isPersistent)
        XCTAssertFalse(privateBrowser.websiteDataStore.isPersistent)
        XCTAssertFalse(privateExtensions.configuration.defaultWebsiteDataStore.isPersistent)
        XCTAssertFalse(privateBrowser.websiteDataStore === browser.websiteDataStore)
        XCTAssertFalse(privateExtensions.configuration.defaultWebsiteDataStore === browser.websiteDataStore)
        XCTAssertNotNil(browser.websiteDataStore.identifier)
        XCTAssertNotNil(otherBrowser.websiteDataStore.identifier)
        XCTAssertFalse(browser.websiteDataStore.identifier == otherBrowser.websiteDataStore.identifier)
        assertStore(seed.websiteDataStore, matches: browser.websiteDataStore, scenario: "Normal seed")
        assertStore(otherSeed.websiteDataStore, matches: otherBrowser.websiteDataStore, scenario: "Other profile seed")
        assertStore(privateSeed.websiteDataStore, matches: privateExtensions.configuration.defaultWebsiteDataStore,
                    scenario: "Private seed")
        XCTAssertNil(privateSeed.websiteDataStore.identifier)
        do {
            _ = try await ExtensionHost.host(for: Profile.incognito.id).load(folder, installing: true) { _ in true }
            XCTFail("Private hosts must continue rejecting extension installation")
        } catch is CancellationError { }
        XCTAssertTrue(privateExtensions.extensionContexts.isEmpty)

        ExtensionHost.forget(otherProfile)
        let replacement = ExtensionHost.host(for: otherProfile).controller
        XCTAssertFalse(replacement === otherExtensions)
        XCTAssertTrue(replacement.configuration.defaultWebsiteDataStore === otherBrowser.websiteDataStore)
        assertStore(replacement.configuration.webViewConfiguration.websiteDataStore,
                    matches: otherBrowser.websiteDataStore, scenario: "Recreated other profile seed")
        let context = try await install(version: 2, in: otherProfile)
        let (action, web) = try await popup(context)
        try await assertIdentity(in: web, context: context, expected: safariUA,
                                 scenario: "Other profile", expectedStore: otherBrowser.websiteDataStore)
        action.closePopup()
        ExtensionHost.host(for: otherProfile).remove(context)
    }

    /// The former advisory is required coverage for the selected worker identity
    /// at startup and after a custom-to-Safari selection change.
    func testServiceWorkerNavigatorIdentityAcrossSelections() async throws {
        for (identity, stage) in [(safariUA, "default Safari worker"),
                                  ("Vane Prior Worker Identity/1.0 (no Safari token)", "custom worker"),
                                  (safariUA, "Safari worker after custom worker")] {
            Settings.userAgent = identity
            let context = try await install(version: 3)
            let (action, web) = try await popup(context)
            let result = try await web.evaluateJavaScript("window.backgroundIdentity") as? [String: String]
            XCTAssertEqual(result?["startup"], identity, "MV3 navigator identity: \(stage) startup")
            XCTAssertEqual(result?["current"], identity, "MV3 navigator identity: \(stage) current")
            action.closePopup()
            ExtensionHost.host(for: profile).remove(context)
        }
    }

    func testPopupIframeLoadsWithCustomUserAgent() async throws {
        let userAgent = "Vane Extension Frame Fixture/1"
        Settings.userAgent = userAgent
        try Data("<title>Frame fixture</title>".utf8).write(to: folder.appendingPathComponent("frame.html"))
        let context = try await install(version: 3, popupContent: "<iframe src='frame.html'></iframe>")
        let (action, web) = try await popup(context)
        defer { action.closePopup() }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let title = try await web.evaluateJavaScript("document.querySelector('iframe').contentDocument?.title")
            if title as? String == "Frame fixture" {
                let identity = try await web.evaluateJavaScript("window.startupUserAgent")
                XCTAssertEqual(identity as? String, userAgent)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The extension iframe did not load")
    }
}
