import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// The Chromium APIs Vane adds (#881) called by a real installed MV3 extension, in its page
/// and its service worker: each call must reach the host and come back with Chrome's answer,
/// not just exist. Windowless: the store's window is never ordered in.
/// Never comes to the front, should a tab call (`tabs.highlight`, `tabs.update`) activate its window.
@MainActor private final class OffscreenWindow: NSWindow {
    var fronted = 0
    override func makeKeyAndOrderFront(_ sender: Any?) { fronted += 1 }
    override func orderFront(_ sender: Any?) { fronted += 1 }
}

@MainActor final class ExtensionAddedAPIsEndToEndTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var store: TabStore?
    private var window: OffscreenWindow?
    private var server: NavigationHTTPFixture!

    /// One probe per namespace; each answers a short string, or `ERR: message`.
    private static let probe = #"""
        globalThis.probe = async () => {
          const out = {};
          const run = async (name, body) => {
            try { out[name] = String(await body()); } catch (error) { out[name] = 'ERR: ' + (error?.message ?? error); }
          };
          const within = (promise, ms = 8000) => Promise.race([promise, new Promise((_, reject) => setTimeout(() => reject(new Error('timed out')), ms))]);
          const tab = (await chrome.tabs.query({})).find(tab => /^http/.test(tab.url ?? ''));
          await run('tabLanguage', () => chrome.tabs.detectLanguage(tab.id));
          await run('tabs.query', () => tab ? 'tab' : 'no tab');
          await run('bookmarkHierarchy', async () => {
            const api = chrome.bookmarks;
            const root = await api.create({title: 'Root ' + Math.random()});
            try {
              const folder = await api.create({title: 'Nested ' + Math.random(), parentId: root.id});
              const page = await api.create({title: 'Child', url: 'https://child.example/' + Math.random(),
                                            parentId: root.id, index: 0});
              const children = await api.getChildren(root.id);
              if (children[0]?.id !== page.id || children[1]?.id !== folder.id) return 'wrong order';
              try { await api.move(root.id, {parentId: folder.id}); return 'cycle accepted'; } catch {}
              await api.move(page.id, {parentId: folder.id});
              try { await api.remove(root.id); return 'removed nonempty folder'; } catch {}
              const rejected = await new Promise(resolve => api.remove(root.id, () => resolve(Boolean(chrome.runtime.lastError?.message))));
              if (!rejected) return 'missing lastError';
              const [tree] = await api.getSubTree(root.id);
              return tree.children[0]?.children[0]?.id === page.id;
            } finally { await api.removeTree(root.id); }
          });
          await run('topSitesOptions', async () => {
            try { await chrome.topSites.get({}); return 'accepted'; } catch { return 'rejected'; }
          });
          if (typeof document === 'undefined') await run('workerTab', async () => {
            const value = await chrome.tabs.getCurrent();
            return value === undefined;
          });
          await run('bookmarks', async () => {
            const heard = new Promise(resolve => chrome.bookmarks.onCreated.addListener((id, node) => resolve(node.title)));
            const node = await chrome.bookmarks.create({title: 'Probe ' + typeof document, url: 'https://probe.example/' + Math.random()});
            const found = await chrome.bookmarks.search({title: node.title});
            const tree = await chrome.bookmarks.getTree();
            const event = await within(heard);
            await chrome.bookmarks.remove(node.id);
            return [found.length > 0, tree.length === 1, event === node.title].join();
          });
          await run('history', async () => {
            const url = 'https://history.example/' + Math.random();
            await chrome.history.addUrl({url});
            const hits = await chrome.history.search({text: 'history.example', startTime: 0});
            const visits = await chrome.history.getVisits({url});
            await chrome.history.deleteUrl({url});
            const after = await chrome.history.search({text: url, startTime: 0});
            return [hits.some(item => item.url === url), visits.length > 0, after.length === 0].join();
          });
          await run('topSites', async () => Array.isArray(await chrome.topSites.get()));
          await run('sessions', async () => Array.isArray(await chrome.sessions.getRecentlyClosed()));
          await run('browsingData', async () => {
            const removed = await chrome.browsingData.removeCache({since: Date.now()});
            const {dataToRemove} = await chrome.browsingData.settings();
            return [removed === undefined, dataToRemove !== null && typeof dataToRemove === 'object'].join();
          });
          await run('search', () => typeof chrome.search.query);
          await run('pageCapture', async () => tab ? (await chrome.pageCapture.saveAsMHTML({tabId: tab.id})).size > 0 : 'no tab');
          await run('management', async () => {
            const all = await chrome.management.getAll();
            const self = await chrome.management.getSelf();
            return [all.some(item => item.id === chrome.runtime.id), self.id === chrome.runtime.id].join();
          });
          await run('omnibox', async () => { await chrome.omnibox.setDefaultSuggestion({description: 'Probe'}); return 'set'; });
          await run('userScripts', async () => {
            try { await chrome.userScripts.getScripts(); return 'allowed'; }
            catch (error) { return 'off: ' + error.message; }
          });
          await run('contentSettings', async () => {
            const primaryUrl = 'https://content.example/';
            await chrome.contentSettings.popups.set({primaryPattern: 'https://content.example/*', setting: 'allow'});
            const set = (await chrome.contentSettings.popups.get({primaryUrl})).setting;
            await chrome.contentSettings.popups.clear({});
            return set;
          });
          await run('privacy', async () => typeof (await chrome.privacy.services.searchSuggestEnabled.get({})).value);
          await run('proxy', async () => (await chrome.proxy.settings.get({})).value.mode);
          await run('fontSettings', async () => typeof (await chrome.fontSettings.getMinimumFontSize({})).pixelSize);
          await run('system.cpu', async () => (await chrome.system.cpu.getInfo()).numOfProcessors > 0);
          await run('system.memory', async () => (await chrome.system.memory.getInfo()).capacity > 0);
          await run('system.storage', async () => Array.isArray(await chrome.system.storage.getInfo()));
          await run('system.display', async () => Array.isArray(await chrome.system.display.getInfo()));
          await run('power', async () => { chrome.power.requestKeepAwake('system'); chrome.power.releaseKeepAwake(); return 'ok'; });
          await run('idle', async () => ['active', 'idle', 'locked'].includes(await chrome.idle.queryState(60)));
          // A macOS voice, not only the fixture's own engine voice.
          await run('tts', async () => (await chrome.tts.getVoices()).some(voice => !voice.extensionId && voice.voiceName));
          await run('ttsEngine', () => { chrome.ttsEngine.onSpeak.addListener(() => {}); return 'listening'; });
          await run('i18n.detectLanguage', async () =>
            (await chrome.i18n.detectLanguage('Bonjour tout le monde, comment allez-vous aujourd\'hui ?')).languages[0]?.language);
          await run('storage.managed', async () => JSON.stringify(await chrome.storage.managed.get()));
          await run('tabs.zoom', async () => tab ? await chrome.tabs.getZoom(tab.id) : 'no tab');
          await run('tabs.highlight', async () => tab ? typeof (await chrome.tabs.highlight({tabs: [tab.index]}))?.id : 'no tab');
          await run('badgeTextColor', async () => {
            // Each context its own colour, so the worker's call cannot pass on the page's.
            await chrome.action.setBadgeTextColor({color: typeof document === 'object' ? [255, 0, 0, 255] : [0, 0, 255, 255]});
            return (await chrome.action.getBadgeTextColor({})).join();
          });
          await run('addHostAccessRequest', async () => {
            if (!tab) return 'no tab';
            await chrome.permissions.addHostAccessRequest({tabId: tab.id});
            return 'requested';
          });
          return JSON.stringify(out);
        };
        """#

    /// What each probe must answer, in the page and the worker alike.
    private static let expected: [String: String] = [
        "tabs.query": "tab",
        "bookmarks": "true,true,true", "bookmarkHierarchy": "true", "tabLanguage": "fr", "topSitesOptions": "rejected",
        "history": "true,true,true",
        "topSites": "true",
        "sessions": "true",
        "browsingData": "true,true",
        "search": "function",
        "pageCapture": "true",
        "management": "true,true",
        "omnibox": "set",
        "contentSettings": "allow",
        "privacy": "boolean",
        "proxy": "system",
        "fontSettings": "number",
        "system.cpu": "true",
        "system.memory": "true",
        "system.storage": "true",
        "system.display": "true",
        "power": "ok",
        "idle": "true",
        "tts": "true",
        "ttsEngine": "listening",
        "i18n.detectLanguage": "fr",
        "storage.managed": "{}",
        "tabs.zoom": "1",
        "tabs.highlight": "number",
        // Chrome's own refusal: the fixture already has the probed site.
        "addHostAccessRequest": "ERR: Extension cannot add a host access request for a host it already has access to."
    ]

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        server = try NavigationHTTPFixture()
        server.pages["/page"] = "<!doctype html><html lang=fr><title>Probe page</title><p>Probed.</p>"
        folder = Store.directory.appendingPathComponent("extension-added-apis-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let permissions = ["tabs", "webNavigation", "storage", "bookmarks", "history", "topSites", "sessions", "browsingData", "search", "pageCapture",
                           "management", "userScripts", "contentSettings", "privacy", "proxy", "fontSettings", "system.cpu",
                           "system.memory", "system.storage", "system.display", "power", "idle", "tts", "ttsEngine",
                           "declarativeNetRequestWithHostAccess"]
        let manifest: [String: Any] = [
            "manifest_version": 3, "name": "Added APIs Fixture", "version": "1.0",
            "permissions": permissions, "host_permissions": ["http://127.0.0.1/*"],
            "background": ["service_worker": "worker.js"], "omnibox": ["keyword": "probe"], "action": [:],
            "tts_engine": ["voices": [["voice_name": "Probe Voice", "lang": "en-US", "event_types": ["end"]]]]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        try Data(Self.probe.utf8).write(to: folder.appendingPathComponent("probe.js"))
        try Data("""
            importScripts('probe.js');
            const changes = [];
            chrome.webNavigation.onHistoryStateUpdated.addListener(d => changes.push('history:' + d.url), {url: [{schemes: ['http']}]});
            chrome.webNavigation.onReferenceFragmentUpdated.addListener(d => changes.push('hash:' + d.url));
            chrome.runtime.onMessage.addListener((message, sender, respond) => {
                if (message === 'changes') { respond(changes); return; }
                if (message !== 'probe') return;
                probe().then(respond, error => respond('ERR: ' + error.message));
                return true;
            });
            """.utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data(#"<title>Fixture page</title><script src="probe.js"></script>"#.utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey("extensionBookmarkTree", profile))
        if let store {
            store.window = nil
            store.everyTab.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        window?.close()
        server.stop()
        try? FileManager.default.removeItem(at: folder)
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, seconds: Int = 15, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func results(_ script: String, in page: WKWebView) async throws -> [String: String] {
        let value = try await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        let text = try XCTUnwrap(value as? String)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String], text)
    }

    private func openFixture() async throws -> (TabStore, OffscreenWindow, WKWebView) {
        let store = TabStore(profileID: profile, session: [])
        self.store = store
        let tab = store.newBlankTab()
        // Never ordered in: the extension sees a window without one on screen.
        let window = OffscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        self.window = window
        store.window = window
        try await wait("loopback server") { server.port != nil }
        tab.navigate(to: try server.url("/page"))
        try await wait("probe page") { !tab.web.isLoading && tab.web.title == "Probe page" }

        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()

        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        return (store, window, page)
    }

    func testWorkerReceivesSameDocumentChangesOnExistingTab() async throws {
        let (store, _, page) = try await openFixture()
        defer { page.stopLoading() }
        let tab = try XCTUnwrap(store.active)
        var expected: [String] = []
        for (command, kind, path) in [("history.pushState(null, '', '/route')", "history", "/route"),
                                      ("location.hash = 'anchor'", "hash", "/route#anchor"),
                                      ("history.replaceState(null, '', '/page')", "history", "/page")] {
            _ = try await tab.web.evaluateJavaScript(command)
            expected.append(kind + ":" + (try server.url(path)).absoluteString)
            var received: [String] = []
            try await wait("worker receives " + path, seconds: 5) {
                let value = try await page.callAsyncJavaScript("return await chrome.runtime.sendMessage('changes');",
                                                               arguments: [:], in: nil, contentWorld: .page)
                received = try XCTUnwrap(value as? [String])
                return received.count >= expected.count
            }
            XCTAssertEqual(received, expected)
        }
    }

    func testLanguageDoesNotSamplePreviousDocumentDuringNavigation() async throws {
        let (store, _, page) = try await openFixture()
        let other = try NavigationHTTPFixture()
        defer { page.stopLoading(); other.stop() }
        other.heldPaths.insert("/pending")
        try await wait("second origin") { other.port != nil }
        let tab = try XCTUnwrap(store.active)
        let host = ExtensionHost.host(for: profile)
        let context = try XCTUnwrap(host.installed.first)
        let adapter = host.adapter(for: tab, in: store)
        let initial = try await adapter.detectWebpageLocale(for: context)
        XCTAssertEqual(initial?.identifier, "fr")
        tab.navigate(to: try other.url("/pending"))
        try await wait("provisional navigation") { tab.web.isLoading && !other.requests.isEmpty }
        let provisional = try await adapter.detectWebpageLocale(for: context)
        XCTAssertNil(provisional)
        tab.web.stopLoading()
    }

    /// Claude in Chrome's `navigate`: it opens a blank tab, installs session rules with
    /// alternations WebKit refuses, and loads the address only once every rule reads back.
    func testSessionRulesWithAlternationsInstallBlockAndLetABlankTabNavigate() async throws {
        let (store, _, page) = try await openFixture()
        defer { page.stopLoading() }
        for path in ["/checkcaptcha", "/getcaptcha/a", "/plain"] { server.pages[path] = "ok" }
        let installed = try await page.callAsyncJavaScript(#"""
            const blank = await chrome.tabs.create({url: 'chrome://newtab/', active: false});
            const types = Object.values(chrome.declarativeNetRequest.ResourceType).filter(type => type !== 'main_frame');
            const rule = (id, type, regexFilter) => ({id, priority: type === 'allow' ? 2 : 1, action: {type},
              condition: {resourceTypes: types, regexFilter, isUrlFilterCaseSensitive: false}});
            const addRules = [rule(1000, 'block', '%(3[0-9]|[46][1-9a-f]|[57][0-9a]|5f|2d)'),
                              rule(1001, 'allow', String.raw`^https?://[^/?#]+/(getcaptcha/|checksiteconfig\?)`),
                              rule(1002, 'block', '/(get|check)captcha|%(3[0-9]|[46][1-9a-f]|[57][0-9a]|5f|2d)')];
            // Twice: the second update replaces every rule the first one left.
            for (let i = 0; i < 2; i++)
              await chrome.declarativeNetRequest.updateSessionRules({removeRuleIds: [1000, 1001, 1002], addRules});
            const read = await chrome.declarativeNetRequest.getSessionRules({ruleIds: [1000, 1001, 1002]});
            const all = await chrome.declarativeNetRequest.getSessionRules();
            const same = addRules.every(rule => {
              const condition = read.find(({id}) => id === rule.id)?.condition;
              return condition?.regexFilter === rule.condition.regexFilter && String(condition.resourceTypes) === String(types);
            });
            await chrome.tabs.update(blank.id, {url});
            return [read.length, all.length, same].join();
            """#, arguments: ["url": try server.url("/page").absoluteString], in: nil, contentWorld: .page) as? String
        XCTAssertEqual(installed, "3,3,true")

        let tab = try XCTUnwrap(store.tabs.last)
        try await wait("blank tab navigates") { tab.existingWeb?.title == "Probe page" && !tab.web.isLoading }
        let fetches = """
            const paths = ['/plain', '/checkcaptcha', '/getcaptcha/a', '/plain?%5F', '/plain?%7E'];
            const load = path => fetch(path, {cache: 'no-store'}).then(() => 'loaded', () => 'blocked');
            return (await Promise.all(paths.map(load))).join();
            """
        func settles(on expected: String) async throws {
            try await wait(expected) {
                try await tab.web.callAsyncJavaScript(fetches, arguments: [:], in: nil, contentWorld: .page) as? String == expected
            }
        }
        try await settles(on: "loaded,blocked,loaded,blocked,loaded")

        let left = try await page.callAsyncJavaScript("""
            await chrome.declarativeNetRequest.updateSessionRules({removeRuleIds: [1000, 1001, 1002]});
            return (await chrome.declarativeNetRequest.getSessionRules()).length;
            """, arguments: [:], in: nil, contentWorld: .page) as? Int
        XCTAssertEqual(left, 0)
        try await settles(on: "loaded,loaded,loaded,loaded,loaded")   // no split part outlives its rule
    }

    func testEveryAddedAPIAnswersInTheExtensionsPageAndWorker() async throws {
        let (store, window, page) = try await openFixture()
        defer { page.stopLoading() }

        let inPage = try await results("return await probe();", in: page)
        let inWorker = try await results("return await chrome.runtime.sendMessage('probe');", in: page)
        for (name, value) in Self.expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(inPage[name], value, "page: \(name)")
            XCTAssertEqual(inWorker[name], value, "worker: \(name)")
        }
        XCTAssertEqual(inWorker["workerTab"], "true")
        XCTAssertEqual(inPage["badgeTextColor"], "255,0,0,255")
        XCTAssertEqual(inWorker["badgeTextColor"], "0,0,255,255")
        XCTAssertEqual(window.fronted, 0, "No probe tried to bring a window forward")
        XCTAssertTrue(inPage["userScripts"]?.hasPrefix("off: ") == true, "page: \(inPage["userScripts"] ?? "nil")")
        XCTAssertEqual(inPage["userScripts"], inWorker["userScripts"])
        XCTAssertEqual(store.tabs.count, 1, "Bridge requests never become tabs")
    }
}
