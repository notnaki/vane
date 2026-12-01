import AppKit
import WebKit
import XCTest
@testable import vane

/// Bundle B's APIs through a real extension page and the host bridge: a content rule decides
/// a site's camera until the extension is removed; system, idle, language and managed storage answer.
@MainActor final class ExtensionSettingsSystemNativeTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-settings-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Settings Fixture","version":"1.0","permissions":["contentSettings","system.cpu","system.display","idle","fontSettings","storage"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data().write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    func testAnExtensionPageReachesTheHost() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        let deadline = ContinuousClock.now + .seconds(10)
        while page.isLoading || page.title != "Fixture page" {
            guard ContinuousClock.now < deadline else { return XCTFail("extension page never loaded") }
            try await Task.sleep(for: .milliseconds(20))
        }
        defer { page.stopLoading() }
        let result = try await page.callAsyncJavaScript("""
            await chrome.contentSettings.camera.set({primaryPattern: 'https://meet.example.com/*', setting: 'block'});
            const javascript = await chrome.contentSettings.javascript.set({primaryPattern: '<all_urls>', setting: 'block'})
              .then(() => 'set', error => error.message);
            const camera = (await chrome.contentSettings.camera.get({primaryUrl: 'https://meet.example.com/'})).setting;
            const cpu = await chrome.system.cpu.getInfo();
            const displays = await chrome.system.display.getInfo();
            const layout = await chrome.system.display.getDisplayLayout();
            const touch = await chrome.system.display.setMirrorMode({mode: 'off'}).then(() => 'ok', error => error.message);
            const idle = await chrome.idle.queryState(60);
            const language = (await chrome.i18n.detectLanguage('Das ist ein ganz normaler deutscher Satz über das Wetter.')).languages[0]?.language;
            const managed = JSON.stringify(await chrome.storage.managed.get(null));
            const size = await chrome.fontSettings.getMinimumFontSize({});
            const fonts = (await chrome.fontSettings.getFontList()).length > 0;
            return JSON.stringify({javascript, camera, processors: cpu.processors.length === cpu.numOfProcessors && cpu.numOfProcessors > 0,
                                   displays: displays.length === layout.length, touch, idle, language, managed,
                                   level: size.levelOfControl, fonts});
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        let answers = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(result).utf8)) as? [String: Any])
        XCTAssertEqual(answers["camera"] as? String, "block")
        XCTAssertTrue((answers["javascript"] as? String)?.contains("cannot change the javascript setting") == true, "\(answers)")
        XCTAssertEqual(answers["processors"] as? Bool, true)
        XCTAssertEqual(answers["displays"] as? Bool, true)
        XCTAssertEqual(answers["touch"] as? String, "Function available only for ChromeOS.")
        XCTAssertTrue(["active", "idle", "locked"].contains(answers["idle"] as? String ?? ""))
        XCTAssertEqual(answers["language"] as? String, "de")
        XCTAssertEqual(answers["managed"] as? String, "{}")
        XCTAssertEqual(answers["level"] as? String, "controllable_by_this_extension")
        XCTAssertEqual(answers["fonts"] as? Bool, true)

        let site = try XCTUnwrap(SitePermissions.Scope(url: URL(string: "https://meet.example.com/"), profileID: profile))
        XCTAssertEqual(SitePermissions.effective(scope: site, type: .camera), false, "the extension's rule decides")
        host.remove(context)
        XCTAssertNil(SitePermissions.effective(scope: site, type: .camera), "removed: the user's answer (Ask) is back")
        XCTAssertTrue(ExtensionContentSettings.rules(profile).isEmpty)
    }
}
