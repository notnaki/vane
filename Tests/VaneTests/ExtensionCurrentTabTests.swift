import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// `tabs.getCurrent()` from a Chrome package's pages: undefined in an action popup, as in
/// Chrome, and the tab itself in an extension page shown in a tab.
@MainActor final class ExtensionCurrentTabTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var stores: [TabStore] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-current-tab-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Current Tab Fixture","version":"1.0","permissions":["tabs"],"action":{"default_popup":"popup.html"},"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("".utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture popup</title>".utf8).write(to: folder.appendingPathComponent("popup.html"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        for store in TabStore.all.filter({ store in store.profileID == profile || stores.contains { $0 === store } }) {
            store.window?.close()
            store.window = nil
            store.everyTab.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        stores.removeAll()
        windows.forEach { $0.close() }
        windows.removeAll()
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ script: String, in page: WKWebView) async throws -> String? {
        try await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    func testPopupHasNoCurrentTabAndATabPageHasItself() async throws { try await running { try await self.check() } }

    func testTheFirstExtensionDoesNotHearThatTheTabInFrontWasSwitchedTo() async throws { try await running { try await self.checkTabInFront() } }

    private func running(_ check: () async throws -> Void) async throws {
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        var failure: (any Error)?
        do { try await check() } catch { failure = error }
        ExtensionHost.forget(profile)
        do { try await loop.close() }
        catch { if failure == nil { failure = error } else { XCTFail("AppKit cleanup also failed: \(error)") } }
        if let failure { throw failure }
    }

    private func openWindow() -> (store: TabStore, tab: Tab) {
        let store = TabStore(profileID: profile, session: [])
        let window = NSWindow(contentRect: NSRect(x: 120, y: 150, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        windows.append(window)
        stores.append(store)
        let tab = store.newBlankTab()
        tab.navigate(to: URL(string: "about:blank")!)
        return (store, tab)
    }

    private func checkTabInFront() async throws {
        try Data(#"{"manifest_version":3,"name":"Open Tabs Fixture","version":"1.0","permissions":["tabs","storage"],"background":{"service_worker":"worker.js"}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("""
            const activated = [];
            chrome.tabs.onActivated.addListener(({tabId}) => { activated.push(tabId); chrome.storage.session.set({activated}); });
            """.utf8).write(to: folder.appendingPathComponent("worker.js"))
        let store = openWindow().store
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()

        let page = store.newBlankTab(loading: context.baseURL.appendingPathComponent("page.html"), extensionContext: context)
        try await wait("extension page in a tab") { !page.web.isLoading && page.web.title == "Fixture page" }
        let heard = try await run("""
            const own = (await chrome.tabs.getCurrent()).id;
            const activated = async () => (await chrome.storage.session.get('activated')).activated ?? [];
            for (let tries = 0; tries < 200 && !(await activated()).includes(own); tries++) await new Promise(resolve => setTimeout(resolve, 50));
            await new Promise(resolve => setTimeout(resolve, 300));
            const ids = await activated();
            return [ids.includes(own), ids.length].join();
            """, in: page.web)
        XCTAssertEqual(heard, "true,1", "Only the tab opened after the extension started was switched to")
    }

    private func check() async throws {
        let (store, tab) = openWindow()

        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()

        let action = try XCTUnwrap(host.action(context, for: tab))
        let popup = try XCTUnwrap(host.popupWebView(for: action))
        defer { action.closePopup() }
        try await wait("popup") { !popup.isLoading && popup.title == "Fixture popup" }
        // Search by Image's Chrome build closes "its" tab when the popup is done: with the
        // page's tab as the answer, the page itself closed.
        let inPopup = try await run("""
            const promised = await chrome.tabs.getCurrent();
            const called = await new Promise(resolve => chrome.tabs.getCurrent(resolve));
            return [promised === undefined, called === undefined].join();
            """, in: popup)
        XCTAssertEqual(inPopup, "true,true", "An action popup has no current tab")

        let page = store.newBlankTab(loading: context.baseURL.appendingPathComponent("page.html"), extensionContext: context)
        try await wait("extension page in a tab") { !page.web.isLoading && page.web.title == "Fixture page" }
        let inTab = try await run("""
            const current = await chrome.tabs.getCurrent();
            const [listed] = await chrome.tabs.query({url: location.href});
            return String(current?.id !== undefined && current.id === listed?.id);
            """, in: page.web)
        XCTAssertEqual(inTab, "true", "An extension page in a tab is that tab")
    }
}
