import JavaScriptCore
import XCTest
@testable import VaneExtensions

/// WebKit keeps a content script's `runtime.onMessage` listener, and through it the whole
/// page, after the tab moves on. Claude in Chrome's indicator does this on every site, which
/// grew one GitHub tab past 4 GB. Vane's prelude drops an extension's listeners with the page
/// and puts them back if the page returns from the back-forward cache.
final class ExtensionContentScriptLeakTests: XCTestCase {
    /// The prelude, run over stand-ins for WebKit's events: one prototype shared by every event,
    /// as WebKit's are, and `pagehide`/`pageshow` handlers the test fires itself.
    private func prelude(_ script: String = ExtensionChromiumGaps.contentScript) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JavaScript: \(error?.toString() ?? "?")") }
        context.evaluateScript("""
            const live = new Map(), handlers = {};
            function Event(name) { this.name = name; live.set(name, new Set()); }
            Event.prototype.addListener = function (listener) { live.get(this.name).add(listener); };
            Event.prototype.removeListener = function (listener) { live.get(this.name).delete(listener); };
            Event.prototype.hasListener = function (listener) { return live.get(this.name).has(listener); };
            globalThis.addEventListener = (type, handler) => { (handlers[type] ??= []).push(handler); };
            const fire = (type, init) => handlers[type]?.forEach(handler => handler({isTrusted: true, persisted: false, ...init}));
            const count = name => live.get(name).size;
            globalThis.chrome = {
              runtime: {onMessage: new Event('message'), onConnect: new Event('connect'), getManifest: () => ({manifest_version: 3})},
              storage: {onChanged: new Event('storage'), local: {onChanged: new Event('local'), get() {}}}
            };
            const port = new Event('port');
            // WebKit gives windows' events a class of their own.
            function WindowsEvent(name) { this.name = name; live.set(name, new Set()); }
            Object.assign(WindowsEvent.prototype, {addListener: Event.prototype.addListener, removeListener: Event.prototype.removeListener});
            Object.assign(chrome, {tabs: {onUpdated: new Event('tabs')}, windows: {onCreated: new WindowsEvent('windows')}});
            """)
        context.evaluateScript(script)
        // An extension's own content script, after the prelude.
        context.evaluateScript("""
            const listener = () => {};
            for (const event of [chrome.runtime.onMessage, chrome.runtime.onConnect, chrome.storage.onChanged,
                                 chrome.storage.local.onChanged, port]) event.addListener(listener);
            """)
        return context
    }

    private func counts(_ context: JSContext) -> [Int] {
        (context.evaluateScript("['message', 'connect', 'storage', 'local', 'port'].map(count)").toArray() as? [Int]) ?? []
    }

    func testListenersGoWithThePageAndComeBackWithIt() throws {
        let context = try prelude()
        XCTAssertEqual(counts(context), [1, 1, 1, 1, 1])
        context.evaluateScript("fire('pagehide')")
        // A port's events go with its port, so they are left to WebKit.
        XCTAssertEqual(counts(context), [0, 0, 0, 0, 1])
        // Added while hidden: held until the page is shown again.
        context.evaluateScript("chrome.runtime.onMessage.addListener(() => {})")
        XCTAssertEqual(counts(context), [0, 0, 0, 0, 1])
        context.evaluateScript("fire('pageshow', {persisted: true})")
        XCTAssertEqual(counts(context), [2, 1, 1, 1, 1])
    }

    func testExtensionPagesDropEveryAPIsListeners() throws {
        let context = try prelude(ExtensionChromiumGaps.script)
        context.evaluateScript("for (const event of [chrome.tabs.onUpdated, chrome.windows.onCreated]) event.addListener(listener); fire('pagehide')")
        XCTAssertEqual(counts(context), [0, 0, 0, 0, 1])
        XCTAssertEqual(context.evaluateScript("count('tabs') + ',' + count('windows')")?.toString(), "0,0")
        context.evaluateScript("fire('pageshow', {persisted: true})")
        XCTAssertEqual(context.evaluateScript("count('tabs') + ',' + count('windows')")?.toString(), "1,1")
    }

    func testRemovedListenersStayRemoved() throws {
        let context = try prelude()
        context.evaluateScript("chrome.runtime.onMessage.removeListener(listener); fire('pagehide'); fire('pageshow', {persisted: true})")
        XCTAssertEqual(counts(context), [0, 1, 1, 1, 1])
    }

    func testAPageCannotCutAnExtensionOff() throws {
        let context = try prelude()
        context.evaluateScript("fire('pagehide', {isTrusted: false})")
        XCTAssertEqual(counts(context), [1, 1, 1, 1, 1])
    }

    func testAFreshPageShowRestoresNothingTwice() throws {
        let context = try prelude()
        context.evaluateScript("fire('pageshow', {persisted: false}); fire('pageshow', {persisted: true})")
        XCTAssertEqual(counts(context), [1, 1, 1, 1, 1])
    }

    /// WebKit drops a port's disconnect that comes before its listener. Searching the API for
    /// the event's owner first took long enough to lose it, and a framed page then waited forever.
    func testAPortsListenersAreAddedBeforeTheAPIIsSearched() throws {
        let context = try prelude()
        context.evaluateScript("""
            let searched = false;
            Object.defineProperty(chrome, 'probe', {enumerable: true, get() { searched = true; return {}; }});
            const late = new Event('late');
            late.addListener(listener); late.addListener(() => {});
            const early = !searched && count('late') === 2;
            """)
        XCTAssertEqual(context.evaluateScript("early")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("searched")?.toBool(), true)
        // Added and gone within one turn: the page's return must not bring it back.
        context.evaluateScript("const brief = () => {}; chrome.runtime.onMessage.addListener(brief); chrome.runtime.onMessage.removeListener(brief)")
        // Added in the turn the page leaves: still let go.
        context.evaluateScript("chrome.runtime.onConnect.addListener(() => {}); fire('pagehide')")
        XCTAssertEqual(counts(context), [0, 0, 0, 0, 1])
        context.evaluateScript("fire('pageshow', {persisted: true})")
        XCTAssertEqual(counts(context), [1, 2, 1, 1, 1])
    }

    /// WebKit never closes a port a page leaves behind, and closes one nothing refers to at once.
    func testPortsCloseWithThePage() throws {
        let context = try prelude()
        context.evaluateScript("""
            let opened = 0;
            const closed = [], heard = [];
            // Shared by both: a new API after an update makes ports the same way.
            var connect = function ({name}) {
              const id = 'port ' + opened++, port = {name, onMessage: new Event(id + ' message'), onDisconnect: new Event(id + ' gone')};
              port.disconnect = () => { if (closed.includes(name)) return; closed.push(name); live.get(id + ' gone').forEach(call => call(port)); };
              return port;
            };
            const api = () => ({runtime: {onMessage: new Event('new message'), onConnect: new Event('new connect'), connect, getManifest: () => ({manifest_version: 3})}});
            globalThis.chrome = api();
            """)
        context.evaluateScript(ExtensionChromiumGaps.contentScript)
        func state() -> String? { context.evaluateScript("closed.join() + ' heard ' + heard.join()")?.toString() }
        context.evaluateScript("""
            const open = name => { const port = chrome.runtime.connect({name}); port.onDisconnect.addListener(() => heard.push(name)); return port; };
            open('left'); open('ended by itself').disconnect();
            """)
        XCTAssertEqual(state(), "ended by itself heard ended by itself")
        context.evaluateScript("fire('pagehide')")
        XCTAssertEqual(state(), "ended by itself heard ended by itself", "The page may still say goodbye")
        context.evaluateScript("open('goodbye'); fire('visibilitychange'); open('too late')")
        XCTAssertEqual(state(), "ended by itself,left,goodbye,too late heard ended by itself")
        context.evaluateScript("fire('pageshow', {persisted: true}); open('back again')")
        XCTAssertEqual(state(), "ended by itself,left,goodbye,too late heard ended by itself")
    }

    /// After an update the same page has the new version's API: its listeners go with the page too.
    func testAReplacedAPIIsReleasedAsWell() throws {
        let context = try prelude()
        context.evaluateScript("globalThis.chrome = {runtime: {onMessage: new Event('updated'), onConnect: new Event('updated connect'), getManifest: () => ({manifest_version: 3})}}")
        context.evaluateScript(ExtensionChromiumGaps.contentScript)
        context.evaluateScript("chrome.runtime.onMessage.addListener(listener)")
        XCTAssertEqual(context.evaluateScript("count('updated')")?.toInt32(), 1)
        context.evaluateScript("fire('pagehide')")
        XCTAssertEqual(context.evaluateScript("count('updated')")?.toInt32(), 0)
        context.evaluateScript("fire('pageshow', {persisted: true})")
        XCTAssertEqual(context.evaluateScript("count('updated')")?.toInt32(), 1)
    }
}
