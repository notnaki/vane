import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

@MainActor final class ExtensionRuntimePermissionTests: XCTestCase {
    private var profile: UUID!
    private var ownedProfiles = Set<UUID>()
    private var folder: URL!
    private var view: WKWebView?

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        ownedProfiles.insert(profile)
        folder = Store.directory.appendingPathComponent("runtime-extension-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Runtime Fixture","version":"1.0","optional_permissions":["cookies"],"optional_host_permissions":["https://example.test/*"],"options_ui":{"page":"options.html"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<title>Runtime fixture</title>".utf8).write(to: folder.appendingPathComponent("options.html"))
    }

    override func tearDown() async throws {
        view?.stopLoading(); view = nil
        func removeInstallations() {
            let host = ExtensionHost.host(for: profile)
            for context in host.installed { host.remove(context) }
            ExtensionHost.forget(profile)
        }
        removeInstallations()
        ScopedPaths.remove(path: folder.path, from: ExtensionHost.key(for: profile))
        try? FileManager.default.removeItem(at: folder)
        let released = ownedProfiles
        ownedProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(released)
    }

    private func load() async throws -> (ExtensionHost, WKWebExtensionContext) {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        return (host, try XCTUnwrap(host.installed.first))
    }

    /// Drive the real AppKit prompt while WebKit awaits the delegate's reply.
    private func answer(_ response: NSApplication.ModalResponse,
                        during operation: () async throws -> Void) async throws {
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSApplication.shared.modalWindow != nil { NSApplication.shared.stopModal(withCode: response) }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try await operation()
    }

    func testAllThreeRuntimeHooksGrantOrRejectOnlyTheRequest() async throws {
        let (host, context) = try await load()
        let cookie = WKWebExtension.Permission(rawValue: "cookies")
        let url = URL(string: "https://example.test/page")!
        let pattern = try XCTUnwrap(WKWebExtension.MatchPattern(string: "https://example.test/*"))
        for allowed in [false, true] {
            try await answer(allowed ? .alertSecondButtonReturn : .alertFirstButtonReturn) {
                let (permissions, date) = await host.webExtensionController(host.controller, promptForPermissions: [cookie], in: nil, for: context)
                XCTAssertEqual(permissions, allowed ? [cookie] : [])
                XCTAssertNil(date)
                let (urls, _) = await host.webExtensionController(host.controller, promptForPermissionToAccess: [url], in: nil, for: context)
                XCTAssertEqual(urls, [], "the addresses of open tabs never put up a dialog")
                let (patterns, _) = await host.webExtensionController(host.controller, promptForPermissionMatchPatterns: [pattern], in: nil, for: context)
                XCTAssertEqual(patterns, allowed ? [pattern] : [])
            }
        }
        XCTAssertTrue(ExtensionConsent.saved(for: folder, profileID: profile)!.isEmpty,
                      "Runtime approval must not silently expand saved manifest consent")
        host.remove(context)
        let (permissions, _) = await host.webExtensionController(host.controller, promptForPermissions: [cookie], in: nil, for: context)
        XCTAssertTrue(permissions.isEmpty, "An unloaded context cannot request access")
    }

    func testRemovalDuringRuntimePromptRejectsThePendingGrant() async throws {
        let (host, context) = try await load()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard NSApplication.shared.modalWindow != nil else { return }
                host.remove(context)
                NSApplication.shared.stopModal(withCode: .alertSecondButtonReturn)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let (permissions, _) = await host.webExtensionController(host.controller,
            promptForPermissions: [WKWebExtension.Permission(rawValue: "cookies")], in: nil, for: context)
        XCTAssertTrue(permissions.isEmpty)
        XCTAssertTrue(host.controller.extensionContexts.isEmpty)
    }

    func testRuntimeGrantsExpireAndDoNotSurviveRestore() async throws {
        let (host, context) = try await load()
        let cookie = WKWebExtension.Permission(rawValue: "cookies")
        let pattern = try XCTUnwrap(WKWebExtension.MatchPattern(string: "https://example.test/*"))
        context.setPermissionStatus(.grantedExplicitly, for: cookie, expirationDate: Date().addingTimeInterval(-1))
        context.setPermissionStatus(.grantedExplicitly, for: pattern, expirationDate: Date().addingTimeInterval(-1))
        XCTAssertFalse(context.hasPermission(cookie))
        XCTAssertFalse(context.hasAccess(to: URL(string: "https://example.test/page")!))
        context.setPermissionStatus(.grantedExplicitly, for: cookie)
        context.setPermissionStatus(.grantedExplicitly, for: pattern)
        XCTAssertTrue(context.hasPermission(cookie))
        ExtensionHost.forget(profile)
        let restoredHost = ExtensionHost.host(for: profile)
        let deadline = ContinuousClock.now + .seconds(10)
        while restoredHost.installed.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let restored = try XCTUnwrap(restoredHost.installed.first)
        XCTAssertFalse(restored.hasPermission(cookie))
        XCTAssertFalse(restored.hasAccess(to: URL(string: "https://example.test/page")!))
        XCTAssertFalse(host.controller.extensionContexts.contains(context))
    }
    func testASiteTurnedOffStaysOffAfterARelaunch() async throws {
        try Data(#"{"manifest_version":3,"name":"Runtime Fixture","version":"1.0","host_permissions":["<all_urls>"]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let off = URL(string: "https://off.test/page")!, on = URL(string: "https://on.test/page")!
        func settle() async { for _ in 0..<5 { await withCheckedContinuation { done in RunLoop.main.perform { done.resume() } } } }
        func relaunched() async throws -> WKWebExtensionContext {
            await settle()
            ExtensionHost.forget(profile)
            let host = ExtensionHost.host(for: profile)
            let deadline = ContinuousClock.now + .seconds(10)
            while host.installed.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return try XCTUnwrap(host.installed.first)
        }
        var (_, context) = try await load()
        XCTAssertTrue(context.hasAccess(to: off))
        context.setPermissionStatus(.deniedExplicitly, for: off)
        context = try await relaunched()
        XCTAssertFalse(context.hasAccess(to: off))
        XCTAssertTrue(context.hasAccess(to: on))
        ExtensionHost.host(for: profile).revokeRuntimeAccess(context)
        XCTAssertFalse(context.hasAccess(to: off), "revoking access gives none back")
        // Allowed again on a site under it, which its being off hid, and that lasts too.
        SiteControl.setAccess(true, of: context, to: URL(string: "https://mail.off.test/page")!)
        context = try await relaunched()
        XCTAssertTrue(context.hasAccess(to: off))
        XCTAssertTrue(context.hasAccess(to: URL(string: "https://mail.off.test/page")!))
        let host = ExtensionHost.host(for: profile)
        context.setPermissionStatus(.deniedExplicitly, for: off)
        await settle()
        XCTAssertEqual(host.deniedSites.count, 1)
        // What the extension's own request turns back on, and so names: nothing for every site.
        func turnedOff(_ site: String) throws -> [String] {
            ExtensionHost.turnedOff(over: [try WKWebExtension.MatchPattern(string: site)], in: context).map(\.string)
        }
        XCTAssertEqual(try turnedOff("https://mail.off.test/x/*"), ["*://*.off.test/*"])
        XCTAssertEqual(try turnedOff("https://on.test/*"), [])
        XCTAssertEqual(try turnedOff("<all_urls>"), [])
        host.remove(context)
        XCTAssertTrue(host.deniedSites.isEmpty, "gone with the extension")
    }

    /// The extension's own request for more sites leaves the ones the user turned off as they are.
    func testAllowingMoreSitesKeepsTheOnesTurnedOff() async throws {
        let sites = "*://*.test/*"
        try Data(#"{"manifest_version":3,"name":"Runtime Fixture","version":"1.0","optional_host_permissions":["\#(sites)"],"options_ui":{"page":"options.html"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let off = URL(string: "https://off.test/page")!, on = URL(string: "https://on.test/page")!
        let (host, context) = try await load()
        context.setPermissionStatus(.deniedExplicitly, for: off)
        try await compatibilityWait { host.deniedSites.count == 1 }
        let web = try await options(context)
        try await answer(.alertSecondButtonReturn) {
            let allowed = try await web.callAsyncJavaScript("return await browser.permissions.request({origins: ['\(sites)']})", contentWorld: .page)
            XCTAssertEqual(allowed as? Bool, true)
        }
        try await compatibilityWait { context.hasAccess(to: on) }
        XCTAssertFalse(context.hasAccess(to: off))
        XCTAssertEqual(host.deniedSites.count, 1, "and it stays off next time")
    }

    /// What an extension set is there before the first page of a new session, and throughout an update.
    func testAnExtensionsProxyHoldsWhileItStartsAndUpdates() async throws {
        try Data(#"{"manifest_version":3,"name":"Runtime Fixture","version":"1.0","permissions":["proxy"]}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let name = "proxy.settings", setting = try XCTUnwrap(ExtensionChromeSettings.settings[name])
        var modes: [String] = []
        ExtensionChromeSettings.settings[name] = .init(permission: setting.permission, read: setting.read, write: {
            modes.append(($1 as? [String: Any])?["mode"] as? String ?? "")
            setting.write($0, $1)
        }, validate: setting.validate)
        defer { ExtensionChromeSettings.settings[name] = setting }
        let (_, context) = try await load()
        let proxy: [String: Any] = ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "http", "host": "127.0.0.1", "port": 9]]]
        _ = try await ExtensionChromeSettings.answer("set", ["name": name, "details": ["value": proxy]],
            manifest: context.webExtension.manifest, owner: context.uniqueIdentifier, profileID: profile)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1)

        ExtensionHost.forget(profile)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 0)
        let host = ExtensionHost.host(for: profile)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1, "before the extension has started")
        try await compatibilityWait { host.installed.count == 1 }
        let path = try XCTUnwrap(host.folders.keys.first)

        modes = []
        _ = try await host.refresh(path) { _ in true }
        XCTAssertEqual(modes, [], "an update leaves it alone")
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1)

        // One that can't start any more gives the user's own back.
        try await host.setEnabled(false, for: path)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 0)
        try await host.setEnabled(true, for: path) { _ in true }
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1)
        ExtensionHost.forget(profile)
        let record = try XCTUnwrap(ExtensionCodeStore(profileID: profile).records()[path])
        try FileManager.default.removeItem(at: ExtensionCodeStore(profileID: profile).code(for: record))
        let broken = ExtensionHost.host(for: profile)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1)
        try await compatibilityWait { broken.failures[path] != nil && !broken.isBusy }
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 0)
    }

    func testAnUpdateThatGivesUpThePermissionGivesUpTheProxy() async throws {
        func publish(_ version: String, _ permissions: String) throws {
            try Data(#"{"manifest_version":3,"name":"Runtime Fixture","version":"\#(version)","permissions":[\#(permissions)]}"#.utf8)
                .write(to: folder.appendingPathComponent("manifest.json"))
        }
        try publish("1.0", #""proxy""#)
        let (host, context) = try await load()
        let proxy: [String: Any] = ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "http", "host": "127.0.0.1", "port": 9]]]
        _ = try await ExtensionChromeSettings.answer("set", ["name": "proxy.settings", "details": ["value": proxy]],
            manifest: context.webExtension.manifest, owner: context.uniqueIdentifier, profileID: profile)
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 1)
        try publish("1.1", "")
        _ = try await host.refresh(try XCTUnwrap(host.folders.keys.first)) { _ in true }
        XCTAssertEqual(ProfileProxies.proxies(for: profile).count, 0)
    }

    /// A sign-in the proxy asks for reaches the listener that runs now, when the one before it has
    /// stopped or was updated with its call still open.
    func testAProxySignInGoesToTheListenerThatRunsNow() async throws {
        final class Sender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
            func cancel(_ challenge: URLAuthenticationChallenge) {}
        }
        let owner = UUID().uuidString, sender = Sender(), id = try XCTUnwrap(profile)
        let manifest = ["permissions": ["proxy", "webRequestAuthProvider"]]
        let proxy: [String: Any] = ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "http", "host": "127.0.0.1", "port": 9]]]
        ExtensionChromeSettings.loaded(owner: owner, profileID: id, manifest: manifest)
        defer { ExtensionChromeSettings.removed(owner: owner, profileID: id) }
        _ = try await ExtensionChromeSettings.answer("set", ["name": "proxy.settings", "details": ["value": proxy]],
            manifest: manifest, owner: owner, profileID: id)
        func next(_ listener: String) -> Task<[String], Never> {
            Task {
                let reply = await ExtensionChromeSettings.proxyAuth("next", ["listener": listener], owner: owner, profileID: id) as? [String: Any]
                return (reply?["challenges"] as? [[String: Any]] ?? []).compactMap { $0["requestId"] as? String }
            }
        }
        func signIn() -> Task<String?, Never> {
            let space = URLProtectionSpace(proxyHost: "127.0.0.1", port: 9, type: NSURLProtectionSpaceHTTPProxy, realm: "vane",
                                           authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                       failureResponse: nil, error: nil, sender: sender)
            return Task { await ExtensionChromeSettings.proxySignIn(challenge, profileID: id, url: nil)?.1?.user }
        }
        func answer(_ challenge: String, as user: String) async {
            _ = await ExtensionChromeSettings.proxyAuth("answer", ["id": challenge, "response": ["authCredentials": ["username": user, "password": "p"]]],
                                                        owner: owner, profileID: id)
        }

        // The worker that held the first call has stopped: nobody hears its answer.
        let stopped = next("first"), waiting = signIn()
        let heard = await stopped.value
        XCTAssertEqual(heard.count, 1)
        let again = await next("second").value
        XCTAssertEqual(again, heard)
        await answer(try XCTUnwrap(again.first), as: "second")
        let user = await waiting.value
        XCTAssertEqual(user, "second")

        // An update ends the calls of the version before, and the sign-in waits for the new one.
        let old = next("second")
        try await Task.sleep(for: .milliseconds(50))
        ExtensionChromeSettings.unloaded(owner: owner, profileID: id, returning: true)
        let during = signIn()
        let none = await old.value
        XCTAssertEqual(none, [])
        ExtensionChromeSettings.loaded(owner: owner, profileID: id, manifest: manifest)
        let updated = await next("third").value
        XCTAssertEqual(updated.count, 1)
        await answer(try XCTUnwrap(updated.first), as: "third")
        let after = await during.value
        XCTAssertEqual(after, "third")

        // One that no longer answers them leaves the sign-in to the user.
        ExtensionChromeSettings.unloaded(owner: owner, profileID: id, returning: true)
        ExtensionChromeSettings.loaded(owner: owner, profileID: id, manifest: ["permissions": ["proxy"]])
        let own = await signIn().value
        XCTAssertNil(own)
        XCTAssertEqual(ProfileProxies.proxies(for: id).count, 1)
        ExtensionChromeSettings.loaded(owner: owner, profileID: id, manifest: [:])
        XCTAssertEqual(ProfileProxies.proxies(for: id).count, 1, "the update may still fail")
        ExtensionChromeSettings.giveUp(owner: owner, profileID: id, manifest: [:])
        XCTAssertEqual(ProfileProxies.proxies(for: id).count, 0, "the proxy goes with its permission")
    }

    /// Its sign-in listener hears which page it is for only on a site it has access to.
    func testAProxySignInNamesThePageOnlyWhereTheExtensionHasAccess() async throws {
        let (_, context) = try await load()
        let page = URL(string: "https://one.test:8443/account?id=7")!
        func shown() -> String { ExtensionChromeSettings.address(page, for: context.uniqueIdentifier, profile) }
        XCTAssertEqual(shown(), "https://one.test:8443/")
        context.setPermissionStatus(.grantedExplicitly, for: page)
        XCTAssertEqual(shown(), page.absoluteString)
        XCTAssertEqual(ExtensionChromeSettings.address(nil, for: context.uniqueIdentifier, profile), "")
    }

    /// Pages wait until the PAC script has been read.
    func testPagesWaitForTheProxyScript() async throws {
        let setting = try XCTUnwrap(ExtensionChromeSettings.settings["proxy.settings"])
        defer { setting.write(profile, ["mode": "system"]) }
        let slow = """
            const end = Date.now() + 2000; while (Date.now() < end) {}
            function FindProxyForURL(url, host) { return host === "only.example" ? "PROXY 127.0.0.1:9" : "DIRECT"; }
            """
        setting.write(profile, ["mode": "pac_script", "pacScript": ["data": slow]])
        for proxies in [ProfileProxies.proxies(for: profile), ProfileManager.dataStore(for: profile).proxyConfigurations] {
            XCTAssertEqual(proxies.map(\.matchDomains), [[]], "every page waits for it meanwhile")
        }
        try await compatibilityWait { ProfileProxies.proxies(for: self.profile).map(\.matchDomains) == [["only.example"]] }
    }

    private func options(_ context: WKWebExtensionContext) async throws -> WKWebView {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: try XCTUnwrap(context.webViewConfiguration))
        view = web
        web.load(URLRequest(url: try XCTUnwrap(context.optionsPageURL)))
        let deadline = ContinuousClock.now + .seconds(10)
        while web.isLoading || web.title != "Runtime fixture" {
            if ContinuousClock.now >= deadline { throw ExtensionHost.Failure("Timed out loading runtime fixture") }
            try await Task.sleep(for: .milliseconds(20))
        }
        return web
    }

    func testUnsupportedHostCapabilitiesAreDisclosedAndCannotBeGranted() async throws {
        try Data(#"{"manifest_version":3,"name":"Unsupported Fixture","version":"1.0","permissions":["downloads","nativeMessaging","contextMenus"],"options_ui":{"page":"options.html"},"commands":{"fixture":{"suggested_key":{"default":"Ctrl+Shift+Y"},"description":"Fixture shortcut"}}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { review in
            XCTAssertTrue(review.limitations.contains { $0.contains("downloads") })
            XCTAssertTrue(review.limitations.contains { $0.contains("nativeMessaging") })
            XCTAssertFalse(review.limitations.contains { $0.contains("contextMenus") })
            XCTAssertFalse(review.limitations.contains { $0.contains("sidebar tab menus") })
            XCTAssertFalse(review.limitations.contains { $0.contains("commands") })
            return true
        }
        let context = try XCTUnwrap(host.installed.first)
        // As in Chrome, the API exists and fails with "host not found" (`ExtensionNativeMessagingErrors`).
        XCTAssertTrue(context.hasPermission(WKWebExtension.Permission(rawValue: "nativeMessaging")))
        let web = try await options(context)
        let shown = try await web.evaluateJavaScript("typeof browser.runtime.sendNativeMessage + ':' + typeof browser.contextMenus")
        XCTAssertEqual(shown as? String, "function:object")
        let (granted, _) = await host.webExtensionController(host.controller,
            promptForPermissions: [WKWebExtension.Permission(rawValue: "nativeMessaging")], in: nil, for: context)
        XCTAssertTrue(granted.isEmpty)
    }
}
