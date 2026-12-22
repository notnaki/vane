import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

extension WKWebView {
    /// Runs WebKit's garbage collector in the page's process.
    @MainActor func collectGarbage() throws {
        let pool = configuration.processPool, collect = NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting")
        try XCTSkipUnless(pool.responds(to: collect))
        pool.perform(collect)
    }
}

/// The media tray and picture in picture remember a page's last players, but must not keep one
/// the page has removed. Windowless and muted.
@MainActor final class RemovedPlayerLeakTests: XCTestCase {
    func testAPlayerThePageRemovedIsLetGo() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        addTeardownBlock { @MainActor in tab.tearDown() }
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://player.example.test/")!),
                                     responseHTML: "<!doctype html><title>Players</title><body>")
        try await compatibilityWait { !tab.web.isLoading && tab.web.title == "Players" }
        let played = try await tab.web.callAsyncJavaScript("""
            // One second of silence.
            const wav = new Uint8Array(8044), view = new DataView(wav.buffer), text = (at, value) => [...value].forEach((c, i) => wav[at + i] = c.charCodeAt());
            text(0, 'RIFF'); view.setUint32(4, 8036, true); text(8, 'WAVEfmt '); view.setUint32(16, 16, true); view.setUint16(20, 1, true);
            view.setUint16(22, 1, true); view.setUint32(24, 8000, true); view.setUint32(28, 8000, true); view.setUint16(32, 1, true);
            view.setUint16(34, 8, true); text(36, 'data'); view.setUint32(40, 8000, true); wav.fill(128, 44);
            const url = URL.createObjectURL(new Blob([wav], {type: 'audio/wav'}));
            globalThis.gone = [];
            for (let i = 0; i < 5; i++) {
              const video = document.createElement('video'), audio = new Audio(url);
              audio.loop = audio.muted = true;
              document.body.append(video, audio);
              await Promise.race([audio.play(), new Promise(resolve => setTimeout(resolve, 500))]);
              if (i % 2) Object.defineProperty(video, 'webkitPresentationMode', {value: 'picture-in-picture'});
              video.dispatchEvent(new Event('webkitpresentationmodechanged', {bubbles: true}));
              await new Promise(resolve => setTimeout(resolve, 50));
              audio.pause();
              gone.push(new WeakRef(video), new WeakRef(audio));
              video.remove(); audio.remove();
            }
            return true;
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(played, true)
        var left = 10
        for _ in 0..<50 where left > 0 {
            try tab.web.collectGarbage()
            try await Task.sleep(for: .milliseconds(100))
            left = try await tab.web.evaluateJavaScript("gone.filter(player => player.deref()).length") as? Int ?? 10
        }
        XCTAssertEqual(left, 0)
    }
}

/// A listener an extension leaves on any of its events must not keep the page it ran in: WebKit
/// never drops one (`ExtensionChromiumGaps.releaseWithPage`). Real extensions, every way their
/// code gets into a page. Each opens frames in one page, removes them and watches them go.
/// Windowless.
@MainActor final class ExtensionPageLeakEndToEndTests: XCTestCase {
    private let profile = UUID()
    private var folder: URL!
    private var tab: Tab!
    private var server: NavigationHTTPFixture!
    private static let frames = 5

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        server = try NavigationHTTPFixture()
        for path in ["/", "/manifest", "/registered", "/files", "/func", "/plain"] { server.pages[path] = "<!doctype html><title>Leak fixture</title>" }
        folder = Store.directory.appendingPathComponent("extension-leaks-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let server = server!
        try await compatibilityWait { server.port != nil }
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        store?.window = nil
        store?.everyTab.forEach { $0.tearDown() }
        TabStore.all.removeAll { $0 === store }
        window?.close()
        server.stop()
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private var store: TabStore?
    private var window: NSWindow?

    /// An installed extension and one of its own pages, with the tab open since before it.
    private func open(_ manifest: [String: Any], _ files: [String: String]) async throws -> WKWebView {
        let store = TabStore(profileID: profile, session: [])
        self.store = store
        tab = store.newBlankTab()
        // Never ordered in: `chrome.tabs` lists only tabs in a window.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        store.window = window
        self.window = window
        tab.navigate(to: try server.url("/"))
        try await compatibilityWait { !self.tab.web.isLoading && self.tab.web.title == "Leak fixture" }
        let manifest = manifest.merging(["manifest_version": 3, "name": "Leak Fixture", "version": "1.0",
                                         "host_permissions": ["http://127.0.0.1/*"]]) { $1 }
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        for (name, text) in files.merging(["page.html": "<!doctype html><title>Extension page</title>"], uniquingKeysWith: { a, _ in a }) {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await compatibilityWait { !page.isLoading && page.title == "Extension page" }
        return page
    }

    private func call(_ web: WKWebView, _ script: String) async throws -> Any? {
        try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
    }

    private func openFrames(_ path: String, in web: WKWebView) async throws {
        _ = try await call(web, """
            globalThis.frames_ = await Promise.all(Array.from({length: \(Self.frames)}, () => new Promise(resolve => {
              const frame = document.createElement('iframe');
              frame.onload = () => resolve(frame);
              frame.src = '\(path)';
              document.documentElement.append(frame);
            })));
            """)
    }

    /// Every frame says its listener was added, then goes; its document must go too.
    private func expectFramesFreed(_ route: String, in web: WKWebView, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await compatibilityWait(file: file, line: line) {
            try await self.call(web, "return frames_.every(frame => frame.contentDocument.documentElement.dataset.listening === 'yes');") as? Bool == true
        }
        _ = try await call(web, """
            globalThis.gone = frames_.map(frame => new WeakRef(frame.contentDocument));
            for (const frame of frames_) frame.remove();
            delete globalThis.frames_;
            """)
        var left = Self.frames
        for _ in 0..<50 where left > 1 {
            try web.collectGarbage()
            try await Task.sleep(for: .milliseconds(100))
            left = try await call(web, "return gone.filter(document => document.deref()).length;") as? Int ?? Self.frames
        }
        // The collector scans the stack loosely, which can hold one document by chance.
        XCTAssertLessThanOrEqual(left, 1, "\(route): documents kept after their frames went", file: file, line: line)
    }

    private static let listen = """
        chrome.runtime.onMessage.addListener(() => {}); chrome.storage.onChanged.addListener(() => {});
        document.documentElement.dataset.listening = 'yes';
        """

    func testContentScriptsReleaseTheirPagesHoweverTheyWereAdded() async throws {
        let page = try await open(
            ["permissions": ["storage", "tabs", "scripting"], "background": ["service_worker": "worker.js"],
             "content_scripts": [["matches": ["http://127.0.0.1/*"], "js": ["manifest.js"], "all_frames": true, "run_at": "document_start"]]],
            ["worker.js": "", "manifest.js": "if (location.pathname === '/manifest') { \(Self.listen) }",
             "registered.js": "if (location.pathname === '/registered') { \(Self.listen) }",
             "files.js": "if (location.pathname === '/files') { \(Self.listen) } location.pathname"])

        try await openFrames("/manifest", in: tab.web)
        try await expectFramesFreed("content_scripts", in: tab.web)

        let registered = try await call(page, """
            await chrome.scripting.registerContentScripts([{id: 'a', js: ['registered.js'], matches: ['http://127.0.0.1/*'], allFrames: true}]);
            await chrome.scripting.updateContentScripts([{id: 'a', js: ['./registered.js']}]);
            return JSON.stringify((await chrome.scripting.getRegisteredContentScripts()).map(script => script.js));
            """) as? String
        XCTAssertEqual(registered, #"[["registered.js"]]"#, "The extension sees only its own files")
        try await openFrames("/registered", in: tab.web)
        try await expectFramesFreed("registerContentScripts", in: tab.web)

        let find = "const tab = (await chrome.tabs.query({})).find(tab => /^http/.test(tab.url ?? '')), target = {tabId: tab.id, allFrames: true};"
        try await openFrames("/files", in: tab.web)
        let files = try await call(page, find + "return (await chrome.scripting.executeScript({target, files: ['files.js']})).map(item => item.result).sort().join();")
        XCTAssertEqual(files as? String, "/" + String(repeating: ",/files", count: Self.frames))
        try await expectFramesFreed("executeScript files", in: tab.web)

        try await openFrames("/func", in: tab.web)
        let function = try await call(page, find + """
            return (await chrome.scripting.executeScript({target, args: ['/func', 7], func: async (path, number) => {
              if (location.pathname === path) { \(Self.listen) }
              return number;
            }})).map(item => item.result).join();
            """)
        XCTAssertEqual(function as? String, "7" + String(repeating: ",7", count: Self.frames))
        try await expectFramesFreed("executeScript func", in: tab.web)
    }

    /// With no extension at all: none of Vane's own page scripts keeps a frame that has gone.
    func testVanesOwnPageScriptsReleaseFrames() async throws {
        let store = TabStore(profileID: profile, session: [])
        self.store = store
        tab = store.newBlankTab()
        tab.navigate(to: try server.url("/"))
        try await compatibilityWait { !self.tab.web.isLoading && self.tab.web.title == "Leak fixture" }
        try await openFrames("/plain", in: tab.web)
        _ = try await call(tab.web, "for (const frame of frames_) frame.contentDocument.documentElement.dataset.listening = 'yes';")
        try await expectFramesFreed("Vane's scripts", in: tab.web)
    }

    /// Loaded as it came, without Vane's resources; and into a tab opened before it.
    func testContentScriptsOfAnExtensionWithoutAWorkerReleaseTheirPages() async throws {
        _ = try await open(
            ["permissions": ["storage"], "content_scripts": [["matches": ["http://127.0.0.1/*"], "js": ["plain.js"], "all_frames": true, "run_at": "document_start"]]],
            ["plain.js": "if (location.pathname === '/plain') { \(Self.listen) }"])
        try await openFrames("/plain", in: tab.web)
        try await expectFramesFreed("no worker", in: tab.web)
    }

    func testExtensionPagesReleaseThemselves() async throws {
        let page = try await open(
            ["permissions": ["storage", "tabs", "webNavigation", "webRequest", "alarms"], "background": ["service_worker": "worker.js"]],
            ["worker.js": "", "frame.html": "<!doctype html><script src=frame.js></script>", "frame.js": Self.listen + """
                for (const event of [chrome.tabs.onUpdated, chrome.windows.onFocusChanged, chrome.webNavigation.onCommitted,
                                     chrome.alarms.onAlarm, chrome.runtime.onConnect]) event.addListener(() => {});
                chrome.webRequest.onCompleted.addListener(() => {}, {urls: ['<all_urls>']});
                """])
        try await openFrames("frame.html", in: page)
        try await expectFramesFreed("extension page", in: page)
    }

    /// WebKit keeps an event's prototype only weakly: a collection before the extension's first
    /// listener once took the patch on it away, and every page it happened to leaked.
    func testPagesThatListenAfterACollectionReleaseThemselves() async throws {
        let page = try await open(
            ["permissions": ["storage", "tabs", "webNavigation", "webRequest"], "background": ["service_worker": "worker.js"]],
            ["worker.js": "", "frame.html": "<!doctype html><script src=frame.js></script>", "frame.js": """
                globalThis.listen = () => {
                  \(Self.listen)
                  chrome.windows.onFocusChanged.addListener(() => {});
                  chrome.webNavigation.onCommitted.addListener(() => {});
                  chrome.webRequest.onCompleted.addListener(() => {}, {urls: ['<all_urls>']});
                };
                """])
        try await openFrames("frame.html", in: page)
        for _ in 0..<3 {
            try page.collectGarbage()
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await call(page, "for (const frame of frames_) frame.contentWindow.listen();")
        try await expectFramesFreed("listening after a collection", in: page)
    }
}
