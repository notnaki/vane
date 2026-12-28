import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneExtensions

/// Where Vane makes WebKit's extension APIs behave as Chrome's do: what an extension sets up
/// once at install outlives the loaded extension, and it hears of navigations as in Chrome.
/// Windowless: no window is ever ordered in.
@MainActor final class ExtensionParityTests: XCTestCase {
    private var profile = UUID()
    private var folder: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        folder = Store.directory.appendingPathComponent("extension-parity-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest(version: "1.0")
        try Data("""
            chrome.runtime.onInstalled.addListener(async details => {
              const {reasons = []} = await chrome.storage.local.get('reasons');
              await chrome.storage.local.set({reasons: [...reasons, details.reason]});
              if (reasons.length) return;
              chrome.contextMenus.create({id: 'parent', title: 'Parent', contexts: ['all']});
              chrome.contextMenus.create({id: '12', parentId: 'parent', title: 'Child', contexts: ['all']});
              chrome.contextMenus.create({id: 'gone', title: 'Gone', contexts: ['all']});
              await chrome.contextMenus.remove('gone');
              await chrome.contextMenus.update('parent', {title: 'Renamed'});
              await chrome.alarms.create('daily', {when: Date.now() + 3600000, periodInMinutes: 1440});
              await chrome.alarms.create('cleared', {delayInMinutes: 60});
              await chrome.alarms.clear('cleared');
              await chrome.storage.local.set({ready: true});
            });
            """.utf8).write(to: folder.appendingPathComponent("worker.js"))
        try Data("<title>Fixture page</title>".utf8).write(to: folder.appendingPathComponent("page.html"))
    }

    private func manifest(version: String) throws {
        try Data(#"""
            {"manifest_version":3,"name":"Parity Fixture","version":"\#(version)","default_locale":"en",
             "permissions":["alarms","contextMenus","storage","tabs","scripting","webNavigation","notifications"],
             "host_permissions":["http://127.0.0.1/*"],"background":{"service_worker":"worker.js"},
             "commands":{"copy":{"suggested_key":{"default":"Alt+S"},"description":"Copy"},"copy-all":{"suggested_key":{"default":"Alt+Shift+S"},"description":"Copy all"},
                         "second":{"suggested_key":{"default":"Alt+Shift+2"},"description":"Second"}}}
            """#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let messages = folder.appendingPathComponent("_locales/en")
        try FileManager.default.createDirectory(at: messages, withIntermediateDirectories: true)
        try Data(#"{"blocked":{"message":"$1 trackers on $2"}}"#.utf8).write(to: messages.appendingPathComponent("messages.json"))
    }

    override func tearDown() async throws {
        ExtensionHost.forget(profile)
        for store in TabStore.all.filter({ $0.profileID == profile }) {
            store.window = nil
            store.everyTab.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
        }
        windows.forEach { $0.close() }
        windows.removeAll()
        try? FileManager.default.removeItem(at: folder)
        ExtensionChromeSettings.defaults.removeObject(forKey: ProfileManager.defaultsKey(ExtensionStartup.key, profile))
        try await NativeFixtureProfileCleanup.release([profile])
    }

    private func wait(_ description: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !(try await ready()) {
            guard ContinuousClock.now < deadline else { throw ExtensionHost.Failure("Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ script: String, in page: WKWebView) async throws -> String? {
        try await page.callAsyncJavaScript("try { " + script + " } catch (error) { return 'threw: ' + error?.message; }",
                                           arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private func page(_ context: WKWebExtensionContext) async throws -> WKWebView {
        let page = WKWebView(frame: .zero, configuration: try XCTUnwrap(context.webViewConfiguration))
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await wait("extension page") { !page.isLoading && page.title == "Fixture page" }
        return page
    }

    private func browser() -> TabStore {
        let store = TabStore(profileID: profile, session: [])
        let window = NSWindow(contentRect: NSRect(x: 120, y: 150, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        windows.append(window)
        return store
    }

    private func titles(_ context: WKWebExtensionContext, _ tab: ExtTab) -> [String] {
        func titles(_ items: [NSMenuItem]) -> [String] { items.flatMap { [$0.title] + titles($0.submenu?.items ?? []) } }
        return titles(context.menuItems(for: tab))
    }

    func testMenusAndAlarmsComeBackAndInstallIsSaidOnce() async throws {
        let store = browser()
        let tab = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        // In its first 5 s WebKit takes any load for a launch, which installs nothing.
        try await Task.sleep(for: .seconds(5.5))
        _ = try await host.load(folder, installing: true) { _ in true }
        var context = try XCTUnwrap(host.installed.first)
        var page = try await page(context)
        try await wait("install") { try await self.run("return String((await chrome.storage.local.get('ready')).ready)", in: page) == "true" }
        let owner = context.uniqueIdentifier
        try await wait("kept") {
            let state = ExtensionStartup.state(owner: owner, profileID: profile)
            return state.menus.map(\.id) == ["parent", "12"] && state.menus[0].item.contains("Renamed") && Array(state.alarms.keys) == ["daily"]
        }
        let due = try await run("return String((await chrome.alarms.get('daily')).scheduledTime)", in: page)
        page.stopLoading()

        // Turned off and on, then as at the next launch: a new host for the profile's saved extensions.
        for relaunch in [false, true] {
            var now = host
            if relaunch {
                ExtensionHost.forget(profile)
                now = ExtensionHost.host(for: profile)
            } else {
                try host.disable(folder.path)
                await host.enable(path: folder.path)
            }
            try await wait("loaded again") { !now.installed.isEmpty }
            context = try XCTUnwrap(now.installed.first)
            page = try await self.page(context)
            defer { page.stopLoading() }
            now.sync()
            try await wait("alarm") { try await self.run("return String((await chrome.alarms.getAll()).length)", in: page) == "1" }
            let again = try await run("return String((await chrome.alarms.get('daily')).scheduledTime)", in: page)
            XCTAssertEqual(again, due, "the alarm keeps its time")
            let shim = now.adapter(for: tab, in: store)
            try await wait("menus") { self.titles(context, shim).contains("Child") }
            XCTAssertTrue(titles(context, shim).contains("Renamed"))
            XCTAssertFalse(titles(context, shim).contains("Gone"))
            let reasons = try await run("return (await chrome.storage.local.get('reasons')).reasons.join()", in: page)
            XCTAssertEqual(reasons, "install", "loading it again is no install")
        }
    }

    func testAnUpdateDropsTheUserScriptsTheOldVersionRegistered() async throws {
        let host = ExtensionHost.host(for: profile), owner = profile
        _ = try await host.load(folder, installing: true) { _ in true }
        let path = try XCTUnwrap(host.loaded.first?.path)
        defer { ExtensionUserScriptsAPI.forget(path: path, profileID: owner) }
        let script: [String: Any] = ["id": "a", "matches": ["https://example.com/*"], "js": [["code": "1"]]]
        try host.userScripts.save(path, scripts: [script], worlds: [["messaging": false]])
        try host.disable(path)
        await host.enable(path: path)
        XCTAssertEqual(host.userScripts.saved(path).scripts.count, 1, "turned off and on, it keeps them")
        try manifest(version: "1.1")
        _ = try await host.load(folder, installing: false, replacing: true) { _ in true }
        XCTAssertEqual(host.installed.first?.webExtension.version, "1.1")
        XCTAssertTrue(host.userScripts.saved(path).scripts.isEmpty, "so that it can register them again under the same IDs")
        XCTAssertEqual(host.userScripts.saved(path).worlds.count, 1)
    }

    /// A background page never asks for "startup.restore", so its version is kept here.
    func testAnExtensionWithABackgroundPageHearsOfAnUpdateOnce() async throws {
        try manifest(version: "2.0")
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        ExtensionStartup.update(owner: context.uniqueIdentifier, profileID: profile) {
            $0.installed = true
            $0.version = "1.0"
            $0.menus = [ExtensionStartup.Menu(id: "old", item: "{}")]
        }
        func told() throws -> [String: String]? {
            try ExtensionStartup.answer("startup.installed", ["reason": "install"], extras: ExtensionExtrasState(), for: context, profileID: profile) as? [String: String]
        }
        XCTAssertEqual(try told(), ["reason": "update", "previousVersion": "1.0"])
        XCTAssertNil(try told(), "turned off and on again")
        XCTAssertTrue(ExtensionStartup.state(owner: context.uniqueIdentifier, profileID: profile).menus.isEmpty)
    }

    func testNavigationsAndMessagesAsInChrome() async throws {
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await wait("server") { server.port != nil }
        server.pages["/one"] = "<!doctype html><title>One</title>"
        server.pages["/other"] = "<!doctype html><title>Other</title>"
        let store = browser()
        let tab = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = try await page(context)
        defer { page.stopLoading() }
        _ = try await run("""
            globalThis.told = [];
            const path = url => url && new URL(url).pathname;
            chrome.tabs.onUpdated.addListener((id, info, tab) => { if (info.status || info.url) told.push([info.status, path(info.url), path(tab.url)]); });
            chrome.webNavigation.onHistoryStateUpdated.addListener(details => told.push(['history', path(details.url)]));
            """, in: page)
        func told(_ count: Int) async throws -> String? {
            try await wait("\(count) events") { try await self.run("return String(told.length >= \(count))", in: page) == "true" }
            return try await run("return JSON.stringify(told.splice(0))", in: page)
        }
        tab.navigate(to: try server.url("/one"))
        let load = try await told(2)
        XCTAssertEqual(load, #"[["loading","/one","/one"],["complete",null,"/one"]]"#)
        _ = try await tab.web.evaluateJavaScript("history.pushState({}, '', '/two'); 0")
        let push = try await told(3)
        XCTAssertEqual(push, #"[["loading","/two","/two"],["history","/two"],["complete",null,"/two"]]"#)
        // A document on the same site is no history change.
        tab.navigate(to: try server.url("/other"))
        let next = try await told(2)
        XCTAssertEqual(next, #"[["loading","/other","/other"],["complete",null,"/other"]]"#)

        let answers = try await run("""
            const [{id}] = await chrome.tabs.query({title: 'Other'}), out = [];
            const send = () => chrome.tabs.sendMessage(id, 'ping').then(reply => String(reply), error => error.message);
            out.push(await send());
            await chrome.scripting.executeScript({target: {tabId: id}, func: () => { chrome.runtime.onMessage.addListener(() => {}); }});
            out.push(await send());
            await chrome.scripting.executeScript({target: {tabId: id}, func: () => { chrome.runtime.onMessage.addListener((message, sender, reply) => { reply(message + ' pong'); }); }});
            out.push(await send());
            out.push(chrome.i18n.getMessage('blocked', [12, 'example.com']));
            out.push(await chrome.permissions.contains({permissions: ['notifications', 'tabs']}), (await chrome.permissions.getAll()).permissions.includes('notifications'));
            const child = await chrome.tabs.create({url: 'about:blank', openerTabId: id, active: false});
            out.push(await chrome.tabs.update(child.id, {muted: true}).then(tab => tab.openerTabId === id, error => error.message));
            for (const zoom of [1.5, 0]) { await chrome.tabs.setZoom(id, zoom); out.push(await chrome.tabs.getZoom(id)); }
            return JSON.stringify(out);
            """, in: page)
        XCTAssertEqual(answers, #"["Could not establish connection. Receiving end does not exist.","undefined","ping pong","12 trackers on example.com",true,true,true,1.5,1]"#)

        // A reload takes the tab's badge with it, and says so for the extension to put it back.
        _ = try await run("""
            globalThis.arrivals = [];
            chrome.webNavigation.onCommitted.addListener(details => arrivals.push(details.transitionType));
            chrome.webNavigation.onBeforeNavigate.addListener(() => arrivals.push('before'));
            """, in: page)
        server.heldPaths.insert("/other")
        tab.reload()
        try await wait("a reload to set off") { try await self.run("return String(arrivals.length)", in: page) == "1" }
        _ = try await run("await chrome.notifications.getPermissionLevel();", in: page)   // answered after what was asked before it
        server.heldPaths.remove("/other")
        try await wait("the reload") { try await self.run("return String(arrivals.length)", in: page) == "2" }
        let arrivals = try await run("return arrivals.join()", in: page)
        XCTAssertEqual(arrivals, "before,reload")

        func command(_ flags: NSEvent.ModifierFlags, _ typed: String, _ code: UInt16) throws -> String? {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: typed, charactersIgnoringModifiers: typed, isARepeat: false, keyCode: code))
            return ExtensionCommands.command(for: event, in: context)?.id
        }
        XCTAssertEqual(try command(.option, "s", 1), "copy")
        XCTAssertEqual(try command([.option, .shift], "S", 1), "copy-all")
        XCTAssertEqual(try command([.option, .shift], "@", 19), "second")
        XCTAssertNil(try command([.option, .command], "s", 1))
    }

    func testAStyleForAnEmbeddedFrameLandsInThatFrame() async throws {
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await wait("server") { server.port != nil }
        server.pages["/framed"] = "<!doctype html><title>Framed</title><p>Top</p><iframe src='/inner'></iframe>"
        server.pages["/inner"] = "<!doctype html><title>Inner</title><p>Inner</p>"
        let tab = browser().newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        host.sync()
        let page = try await page(try XCTUnwrap(host.installed.first))
        defer { page.stopLoading() }
        tab.navigate(to: try server.url("/framed"))
        let plain = "Innerrgb(0, 0, 0) Toprgb(0, 0, 0)"
        try await wait("both frames") {
            try await self.run("""
                const [{id}] = await chrome.tabs.query({title: 'Framed'});
                globalThis.colors = async () => (await chrome.scripting.executeScript({target: {tabId: id, allFrames: true},
                  func: () => { const p = document.querySelector('p'); return p && p.textContent + getComputedStyle(p).color; }})).map(item => item.result).sort().join(' ');
                const frames = await chrome.webNavigation.getAllFrames({tabId: id});
                globalThis.style = {css: 'p { color: rgb(1, 2, 3) }', target: {tabId: id, frameIds: frames.filter(frame => frame.frameId).map(frame => frame.frameId)}};
                return await colors();
                """, in: page) == plain
        }
        let styled = try await run("await chrome.scripting.insertCSS(style); return await colors();", in: page)
        XCTAssertEqual(styled, "Innerrgb(1, 2, 3) Toprgb(0, 0, 0)")
        let removed = try await run("await chrome.scripting.removeCSS(style); return await colors();", in: page)
        XCTAssertEqual(removed, plain)
    }

    func testATabOpenedFromAnExtensionsPopupWindowGoesToTheBrowserWindow() async throws {
        let store = browser()
        _ = store.newBlankTab()
        let host = ExtensionHost.host(for: profile)
        _ = try await host.load(folder, installing: true) { _ in true }
        let context = try XCTUnwrap(host.installed.first)
        host.sync()
        let page = try await page(context), before = store.tabs.count
        let shown = ExtensionWindowPresentation(web: page, context: context, parentStore: store, parentTab: nil, title: "Popup") { _ in }
        let window = ExtensionRequestedWindow(shown)
        host.requestedWindows[ObjectIdentifier(shown)] = window
        defer { host.requestedWindows.removeAll(); context.didCloseWindow(window); shown.close() }
        context.didOpenWindow(window)
        let answer = try await run("""
            const own = await chrome.windows.getCurrent(), tab = await chrome.tabs.create({url: 'about:blank'});
            return [own.type, tab.windowId === own.id].join();
            """, in: page)
        XCTAssertEqual(answer, "popup,false")
        XCTAssertEqual(store.tabs.count, before + 1)
    }

    func testAnAlarmsNextTime() {
        var alarm = ExtensionStartup.Alarm(time: 1_000_000, exact: true, period: 1)
        XCTAssertEqual(alarm.due, 1_000_000)
        alarm.fired = 1_000_500
        XCTAssertEqual(alarm.due, 1_060_000)
        alarm.fired = 1_185_000
        XCTAssertEqual(alarm.due, 1_240_000, "late, it keeps to its own times")
        alarm.period = nil
        XCTAssertNil(alarm.due, "a single alarm is over once it has fired")
    }

    func testAlarmsAreMadeAgainAfterTheMacSlept() async throws {
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        let extras = ExtensionExtrasState()
        func ask(_ operation: String, _ arguments: [String: Any] = [:]) throws -> [String: Any]? {
            try ExtensionStartup.answer(operation, arguments, extras: extras, for: context, profileID: profile) as? [String: Any]
        }
        XCTAssertNotNil(try ask("startup.restore"))
        _ = try ask("startup.menus", ["ops": [["create": ["id": "a"]]]])
        _ = try ask("alarms.when", ["name": "missed", "time": 1_000, "exact": true])
        XCTAssertNil(try ask("startup.restore"), "a worker starts many times a day")
        extras.restored[ObjectIdentifier(context)] = ExtensionStartup.asleep - 3600
        let before = Date.now.timeIntervalSince1970 * 1000 - 1
        let again = try XCTUnwrap(try ask("startup.restore"))
        XCTAssertEqual((again["menus"] as? [Any])?.count, 0, "the menus are still there")
        let alarms = try XCTUnwrap(again["alarms"] as? [[String: Any]])
        XCTAssertEqual(alarms.map { $0["name"] as? String ?? "" }, ["missed"])
        XCTAssertGreaterThanOrEqual(alarms.first?["when"] as? Double ?? 0, before, "it comes now, not in the past")
        XCTAssertNil(try ask("startup.restore"))
        ExtensionStartup.removed(owner: context.uniqueIdentifier, profileID: profile)
    }

    func testAClickedMenuItemKeepsItsCheckmark() {
        var menus: [ExtensionStartup.Menu] = []
        let items: [[String: Any]] = [
            ["id": "box", "type": "checkbox"],
            ["id": "a", "type": "radio", "checked": true], ["id": "under", "type": "radio", "checked": true, "parentId": "box"],
            ["id": "b", "type": "radio"], ["id": "line", "type": "separator"], ["id": "c", "type": "radio", "checked": true]
        ]
        for item in items { ExtensionStartup.apply(["create": item], to: &menus) }
        ExtensionStartup.apply(["update": "box", "item": ["checked": true]], to: &menus)
        ExtensionStartup.apply(["update": "b", "item": ["checked": true]], to: &menus)
        let checked = menus.filter { $0.item.contains(#""checked":true"#) }.map(\.id)
        XCTAssertEqual(checked, ["box", "under", "b", "c"], "only the radio item beside it lost its own")
    }

    func testRemovingAMenuTakesTheOnesUnderIt() {
        var menus: [ExtensionStartup.Menu] = []
        for item in [["id": "a", "title": "A"], ["id": "b", "parentId": "a"], ["id": "c", "parentId": "b"], ["id": "d"]] {
            ExtensionStartup.apply(["create": item], to: &menus)
        }
        ExtensionStartup.apply(["create": ["id": "a"]], to: &menus)
        ExtensionStartup.apply(["update": "a", "item": ["title": "New"]], to: &menus)
        XCTAssertEqual(menus.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(menus[0].item, #"{"id":"a","title":"New"}"#)
        ExtensionStartup.apply(["remove": "a"], to: &menus)
        XCTAssertEqual(menus.map(\.id), ["d"])
        ExtensionStartup.apply(["clear": true], to: &menus)
        XCTAssertTrue(menus.isEmpty)
    }
}
