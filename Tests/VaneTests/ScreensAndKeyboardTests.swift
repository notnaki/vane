import AppKit
import Carbon.HIToolbox
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools
@testable import VaneDevices

/// `getScreenDetails` and `navigator.keyboard` as a real page sees them, in a real tab, with
/// made-up displays, an answer already given and keys that never leave the test. No window,
/// no full screen: what happens on a second display has to be tried on one.
@MainActor final class ScreensAndKeyboardTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var tab: Tab!
    private var displays: (() -> [WindowManagement.Display])!
    private var isFullScreen: ((WKWebView) -> Bool)!
    private let laptop = WindowManagement.Display(id: 1, label: "Laptop", width: 1500, height: 900, availTop: 30, availWidth: 1500,
                                                  availHeight: 870, devicePixelRatio: 2, isPrimary: true, isInternal: true)
    private let projector = WindowManagement.Display(id: 2, label: "Projector", left: 1500, width: 1920, height: 1080,
                                                     availLeft: 1500, availWidth: 1920, availHeight: 1080)

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        displays = WindowManagement.displays
        isFullScreen = WebKeyboard.isFullScreen
        WindowManagement.displays = { [laptop] in [laptop] }
        server = try NavigationHTTPFixture()
        server.pages["/page"] = "<title>Page</title><body><iframe srcdoc='frame'></iframe></body>"
        try await compatibilityWait { self.server.port != nil }
        tab = Tab(isPrivate: false, profileID: UUID())
        try await load("/page")
    }

    override func tearDown() async throws {
        tab.tearDown()
        SitePermissions.resetAll(profileID: tab.profileID)
        WindowManagement.displays = displays
        WebKeyboard.isFullScreen = isFullScreen
        WebKeyboard.endHold()
        server.stop()
    }

    private func load(_ path: String, host: String = "127.0.0.1") async throws {
        let url = try server.url(path, host: host)
        tab.navigate(to: url)
        try await compatibilityWait { self.tab.web.url == url && !self.tab.web.isLoading }
    }

    /// The body of an async function in the page, run as a click; an error comes back as its name and message.
    private func js(_ body: String, clicked: Bool = true) async throws -> String? {
        tab.userInputAt = clicked ? .now : nil
        return try await tab.web.callAsyncJavaScript("""
            try {
              return String(await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('fixture timed out')), 20000))]));
            } catch (error) { return error.name + ': ' + error.message; }
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private func allow(_ answer: Bool?) throws {
        SitePermissions.set(scope: try XCTUnwrap(SitePermissions.scope(for: tab)), type: .windowManagement, answer: answer)
    }

    func testDisplaysAreTheUsersToShowAndAPageFollowsThem() async throws {
        let raw = """
            const bridge = message => webkit.messageHandlers.\(WindowManagement.messageName).postMessage(message);
            const replies = [await bridge({ op: 'details', ask: true }), await bridge({ op: 'watch' }), await bridge({ op: 'fullscreen', screen: 1 })];
            return replies.map(reply => reply.error[0]);
            """
        let state = "return (await navigator.permissions.query({ name: 'window-management' })).state;"
        let first = try await js("return [screen.isExtended, frames[0].getScreenDetails, frames[0].navigator.keyboard];")
        XCTAssertEqual(first, "false,,", "Only the main frame gets either API")
        let unasked = try await js("return await getScreenDetails();", clicked: false)
        XCTAssertEqual(unasked, "NotAllowedError: Transient activation is required to request permission.")
        let forged = try await js(raw, clicked: false)
        XCTAssertEqual(forged, "NotAllowedError,NotAllowedError,NotAllowedError", "What the page says about a click counts for nothing")
        let prompt = try await js(state)
        XCTAssertEqual(prompt, "prompt")
        XCTAssertFalse(SiteControlModel(tab).rows.contains { $0.id == .windowManagement })

        try allow(false)
        let denied = try await js("return await getScreenDetails();")
        XCTAssertEqual(denied, "NotAllowedError: Permission denied.")
        XCTAssertEqual(SiteControlModel(tab).rows.first { $0.id == .windowManagement }?.control, .permission(false))

        try allow(true)
        let granted = try await js(state)
        XCTAssertEqual(granted, "granted")
        let details = try await js("""
            window.log = [];
            Element.prototype.requestFullscreen = function (options) {
              log.push(['real', this.tagName, options.navigationUI, navigator.userActivation.isActive]);
              return Promise.resolve();
            };
            window.details = await getScreenDetails();
            const one = details.currentScreen;
            details.onscreenschange = () => log.push(['screens', details.screens.map(s => s.label).join('+')]);
            details.addEventListener('currentscreenchange', () => log.push(['current']));
            one.onchange = () => log.push(['change', one.width]);
            return [one, details, one.label, one.availTop, one.availHeight, one.devicePixelRatio, one.isPrimary, one.isInternal,
                    one.orientation.type, one instanceof Screen, details === await getScreenDetails()];
            """, clicked: false)
        XCTAssertEqual(details, "[object ScreenDetailed],[object ScreenDetails],Laptop,30,870,2,true,true,landscape-primary,true,true",
                       "With the user's answer no click is needed")

        WindowManagement.displays = { [laptop, projector] in [projector, laptop] }
        WindowManagement.changed()
        try await compatibilityWait { try await self.js("return log.length") == "1" }
        var smaller = laptop
        smaller.width = 1200
        WindowManagement.displays = { [projector, smaller] in [projector, smaller] }
        WindowManagement.changed()
        try await compatibilityWait { try await self.js("return log.length") == "3" }
        let events = try await js("return JSON.stringify([screen.isExtended, ...log.splice(0)]);")
        XCTAssertEqual(events, #"[true,["screens","Laptop+Projector"],["current"],["change",1200]]"#)

        let shown = try await js("""
            const shown = document.body.requestFullscreen({ screen: details.screens[1], navigationUI: 'hide' });
            log.push(['the rest of the click']);
            await shown;
            return JSON.stringify(log);
            """)
        XCTAssertEqual(shown, #"[["the rest of the click"],["real","BODY","hide",true]]"#)
        XCTAssertEqual(WindowManagement.target(tabID: tab.id), 2)

        // Another origin starts from nothing, though this tab's script was written with one display.
        try await load("/page", host: "localhost")
        XCTAssertNil(WindowManagement.target(tabID: tab.id))
        try await compatibilityWait { try await self.js("return screen.isExtended") == "true" }
        let other = try await js("return await getScreenDetails();", clicked: false)
        XCTAssertEqual(other, "NotAllowedError: Transient activation is required to request permission.")
    }

    func testAPageBackFromHistoryIsToldTheDisplaysThereAreNow() async throws {
        // Vane's own call goes past what the page put in its way.
        _ = try await js("window.hooked = false; Symbol.for = () => { hooked = true; return ''; }; globalThis = {};")
        WindowManagement.displays = { [laptop, projector] in [laptop, projector] }
        WindowManagement.changed()
        let both = try await js("return screen.isExtended;")
        XCTAssertEqual(both, "true")
        // The projector goes while another page is up; this one kept its answer.
        WindowManagement.displays = { [laptop] in [laptop] }
        WindowManagement.endDocument(tabID: tab.id)
        try await compatibilityWait { try await self.js("return screen.isExtended;") == "false" }
        let hooked = try await js("return hooked;")
        XCTAssertEqual(hooked, "false")
    }

    func testPopupGoesWhereItWasPutOnlyForASiteThatMayManageWindows() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Needs a display to measure from")
        var opened: [(Popup.Placement, NSPoint?)] = []
        tab.onPopup = { _, placement, _ in opened.append((placement, Popup.spot)); return nil }
        // No input yet, so the two pop-ups below are not two from one click.
        let input = AutoDownloads.lastInput
        AutoDownloads.lastInput = 0
        defer { tab.onPopup = nil; AutoDownloads.lastInput = input }
        let open = "window.open('/page', '_blank', 'left=40,top=50,width=3000,height=2000'); return 1;"
        _ = try await js(open)
        try allow(true)
        _ = try await js(open)
        XCTAssertEqual(opened.map(\.0), [.tab(focus: true), .window])
        XCTAssertNil(opened.first?.1)
        XCTAssertEqual(opened.last?.1, NSPoint(x: 40, y: (NSScreen.screens.first?.frame.maxY ?? 0) - 50))
        XCTAssertNil(Popup.spot)

        let area = NSRect(x: 1500, y: -180, width: 1920, height: 1040)
        XCTAssertEqual(Popup.frame(size: NSSize(width: 400, height: 300), at: NSPoint(x: 1600, y: 700), in: area),
                       NSRect(x: 1600, y: 400, width: 400, height: 300))
        XCTAssertEqual(Popup.frame(size: NSSize(width: 4000, height: 3000), at: NSPoint(x: 0, y: 9000), in: area), area,
                       "Never past the edges of the display")
    }

    func testAPageWithoutTheAPICannotTakeVanesName() async throws {
        let upgrades = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        defer { HTTPSOnly.enabled = upgrades }
        tab.web.loadHTMLString("<title>Plain</title>", baseURL: URL(string: "http://plain.test/"))
        try await compatibilityWait { self.tab.web.title == "Plain" && !self.tab.web.isLoading }
        let taken = try await js("""
            const name = '\(WindowManagement.messageName)';
            try { Object.defineProperty(window, name, { value: 'page' }); } catch {}
            return [isSecureContext, typeof window.getScreenDetails, typeof window[name]];
            """)
        XCTAssertEqual(taken, "false,undefined,function")
    }

    func testLayoutMapReadsTheKeyboardLayout() async throws {
        func layout(_ name: String) throws -> [String: String] {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout." + name] as CFDictionary
            let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            return Dictionary(uniqueKeysWithValues: WebKeyboard.layout(try XCTUnwrap(sources?.first)).map { ($0[0], $0[1]) })
        }
        let us = try layout("US"), french = try layout("French")
        XCTAssertEqual(["KeyQ", "Digit1", "Slash"].map { us[$0] ?? "" }, ["q", "1", "/"])
        XCTAssertEqual(["KeyQ", "Digit1", "Semicolon", "BracketLeft"].map { french[$0] ?? "" }, ["a", "&", "m", "^"],
                       "A dead key is its accent")
        let page = try await js("""
            const map = await navigator.keyboard.getLayoutMap();
            return [map, map.size === [...map].length, map.has('KeyQ'), map.get('Escape'), navigator.keyboard === navigator.keyboard];
            """)
        XCTAssertEqual(page, "[object KeyboardLayoutMap],true,true,,true")
    }

    func testLockedKeysAreThePagesInFullScreenAndEscapeStaysVanesToo() async throws {
        func key(_ code: UInt16, _ typed: String, _ flags: NSEvent.ModifierFlags = []) throws -> String {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, characters: typed,
                charactersIgnoringModifiers: typed, isARepeat: false, keyCode: code))
            guard let answer = DevicesHooks.lockedKey(event) else { return "vane" }
            return answer == nil ? "taken" : "page"
        }
        let wrong = try await js("await navigator.keyboard.lock(['escape']);")
        XCTAssertEqual(wrong, "InvalidAccessError: No valid key codes passed into lock().")
        let twice = try await js("""
            window.log = [];
            addEventListener('keydown', e => log.push(e.target.tagName + ' ' + e.key + ' ' + e.code + ' ' + e.keyCode + ' ' + e.shiftKey));
            const both = [navigator.keyboard.lock(), navigator.keyboard.lock(['Escape', 'KeyW', 'BrowserBack'])];
            return (await Promise.allSettled(both)).map(result => result.reason ? result.reason.name : result.status);
            """)
        XCTAssertEqual(twice, "AbortError,fulfilled")
        XCTAssertEqual(try key(13, "w", .command), "vane", "A lock does nothing outside full screen")

        WebKeyboard.isFullScreen = { _ in true }
        XCTAssertTrue(DevicesHooks.holdsEscape(tab.web))
        XCTAssertEqual([try key(13, "w", .command), try key(17, "t", .command)], ["page", "vane"], "Only the keys it named")
        XCTAssertEqual(try key(53, "\u{1b}", .shift), "taken", "WebKit would end full screen on it")
        try await compatibilityWait { try await self.js("return log") == "BODY Escape Escape 27 true" }

        let all = try await js("return await navigator.keyboard.lock();")
        XCTAssertEqual(all, "undefined")
        XCTAssertEqual([try key(17, "t", .command), try key(12, "q", .command), try key(4, "h", .command), try key(3, "f", [.command, .control])],
                       ["page", "vane", "vane", "vane"], "Quit, Hide and full screen stay the user's")
        _ = try await js("return navigator.keyboard.unlock();")
        XCTAssertEqual(try key(53, "\u{1b}"), "vane")

        _ = try await js("return await navigator.keyboard.lock();")
        let leave = WebKeyboard.leave
        var left = 0
        WebKeyboard.leave = { _ in left += 1 }
        WebKeyboard.holdTime = 0.05
        defer { WebKeyboard.leave = leave; WebKeyboard.holdTime = 1.5 }
        XCTAssertEqual(try key(53, "\u{1b}"), "taken")
        WebKeyboard.endHold()
        XCTAssertEqual(try key(53, "\u{1b}"), "taken")
        try await compatibilityWait { left > 0 }
        XCTAssertEqual(left, 1, "Held, not tapped, it ends full screen")
        try await load("/page", host: "localhost")
        XCTAssertEqual(try key(53, "\u{1b}"), "vane", "A lock ends with its page")
    }
}
