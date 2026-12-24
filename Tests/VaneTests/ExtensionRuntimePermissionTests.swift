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
