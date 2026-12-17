import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// An extension page framed in a website asks for its tab and reaches the page's content
/// script the way Chrome extensions do, without WebKit ending the site's process.
@MainActor final class ExtensionFrameTabsTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var stores: [TabStore] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-frame-tabs-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            {"manifest_version": 3, "name": "Frame Tabs Fixture", "version": "1.0", "permissions": ["tabs"],
             "host_permissions": ["https://example.test/*"], "background": {"service_worker": "worker.js"},
             "content_scripts": [{"matches": ["https://example.test/*"], "js": ["content.js"]}],
             "web_accessible_resources": [{"resources": ["frame.html", "frame.js"], "matches": ["https://example.test/*"]}]}
            """.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        // The extension's own listener must never see the relay's messages: its wrong answer would win.
        // It names the other tab, which the frame must not reach.
        try Data("""
            chrome.runtime.onMessage.addListener((message, sender, reply) => {
              if (message !== 'other') return reply({value: 'wrong'});
              chrome.tabs.query({url: 'https://example.test/other'}).then(([tab]) => reply(tab?.id));
              return true;
            });
            chrome.runtime.onConnect.addListener(port => port.disconnect());
            """.utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("""
            chrome.runtime.onMessage.addListener((message, sender, reply) => { if (message === 'hi') reply('hello'); });
            chrome.runtime.onConnect.addListener(port => port.onMessage.addListener(message => port.postMessage(message + ':' + port.name)));
            """.utf8).write(to: folder.appendingPathComponent("content.js"))
        try Data(#"<script src="frame.js"></script>"#.utf8).write(to: folder.appendingPathComponent("frame.html"))
        try Data("""
            (async () => {
              const tab = await chrome.tabs.getCurrent();
              const called = await new Promise(resolve => chrome.tabs.getCurrent(resolve));
              const sent = await chrome.tabs.sendMessage(tab.id, 'hi', {frameId: 0});
              const port = chrome.tabs.connect(tab.id, {name: 'view', frameId: 0});
              const echoed = await new Promise(resolve => {
                port.onMessage.addListener((message, from) => resolve([message, from === port, from.name].join()));
                port.postMessage('ping');
              });
              // Another tab is out of reach: its content script would answer if the relay let it.
              const other = await chrome.runtime.sendMessage('other');
              const elsewhere = await chrome.tabs.sendMessage(other, 'hi', {frameId: 0}).then(reply => 'sent:' + reply, () => 'refused');
              const otherPort = chrome.tabs.connect(other, {name: 'view', frameId: 0});
              const closed = await new Promise(resolve => {
                otherPort.onMessage.addListener(message => resolve('echoed:' + message));
                otherPort.onDisconnect.addListener(() => resolve('closed'));
                try { otherPort.postMessage('ping'); } catch {}
              });
              parent.postMessage([String(Number.isInteger(tab.id) && tab.id === called?.id), sent, echoed,
                String(Number.isInteger(other) && other !== tab.id), elsewhere, closed], '*');
            })().catch(error => parent.postMessage(['error', String(error)], '*'));
            """.utf8).write(to: folder.appendingPathComponent("frame.js"))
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

    func testFramedExtensionPageReachesItsTabThroughTheWorker() async throws {
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        var failure: (any Error)?
        do { try await check() } catch { failure = error }
        ExtensionHost.forget(profile)
        do { try await loop.close() }
        catch { if failure == nil { failure = error } else { XCTFail("AppKit cleanup also failed: \(error)") } }
        if let failure { throw failure }
    }

    private func check() async throws {
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)

        let store = TabStore(profileID: profile, session: [])
        let window = NSWindow(contentRect: NSRect(x: 120, y: 150, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        windows.append(window)
        stores.append(store)
        let other = store.newBlankTab()
        let tab = store.newBlankTab()
        host.sync()
        other.web.loadHTMLString("<title>other</title>", baseURL: URL(string: "https://example.test/other"))
        try await wait("other tab") { other.web.title == "other" }
        let frame = context.baseURL.appendingPathComponent("frame.html")
        tab.web.loadHTMLString("""
            <script>window.addEventListener('message', e => { window.result = e.data; document.title = 'ready'; });</script>
            <iframe src="\(frame.absoluteString)"></iframe>
            """, baseURL: URL(string: "https://example.test/"))
        try await wait("framed extension page") { tab.web.title == "ready" }
        let result = try await tab.web.evaluateJavaScript("window.result")
        XCTAssertEqual(result as? [String], ["true", "hello", "ping:view,true,view", "true", "refused", "closed"])
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done() {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
