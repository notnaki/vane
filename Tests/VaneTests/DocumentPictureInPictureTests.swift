import AppKit
import WebKit
import XCTest
@testable import vane

/// `documentPictureInPicture` as a real page sees it. The window is made and filled but never
/// put on screen.
@MainActor final class DocumentPictureInPictureTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var profile = UUID()
    private var tab: Tab!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        DocumentPictureInPicture.show = { _ in }
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        server.pages["/frame"] = "<script>function ask(what = '0,0,0,0') { return open('\(DocumentPictureInPicture.address)' + what) }</script>"
        server.pages["/timer"] = "<!doctype html><title>Timer</title><p id=clock>25:00</p><iframe src='/frame'></iframe>"
        tab = Tab(profileID: profile)
        let url = try server.url("/timer")
        tab.navigate(to: url)
        try await compatibilityWait { self.tab.web.url == url && !self.tab.web.isLoading }
    }

    override func tearDown() async throws {
        tab.tearDown()
        DocumentPictureInPicture.show = { $0.show() }
        server.stop()
        tab = nil; server = nil
    }

    /// The body of an async function in the page. WebKit runs it as a user gesture.
    private func js(_ body: String, in web: WKWebView? = nil) async throws -> String? {
        AutoDownloads.lastInput += 1   // each is new input: a page gets one pop-up per click
        return try await (web ?? tab.web).callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private func open(_ options: String = "{ width: 320, height: 240 }") async throws -> WebsitePopupWindow {
        tab.userInputAt = .now
        _ = try await js("window.pip = await documentPictureInPicture.requestWindow(\(options)); return ''")
        return try XCTUnwrap(DocumentPictureInPicture.window(of: tab))
    }

    func testAPageFillsItsWindowAndHasItsElementsBackWhenItCloses() async throws {
        tab.userInputAt = .now
        let entered = try await js("""
            const entered = new Promise(done => documentPictureInPicture.onenter = done);
            window.pip = await documentPictureInPicture.requestWindow({ width: 320, height: 240 });
            const clock = document.getElementById('clock');
            clock.onclick = () => document.title = 'Clicked';
            pip.document.body.append(clock);
            pip.addEventListener('pagehide', () => document.body.append(clock));
            const event = await entered;
            return [String(event), event.window === pip, documentPictureInPicture.window === pip].join();
            """)
        XCTAssertEqual(entered, "[object DocumentPictureInPictureEvent],true,true")

        XCTAssertNil(tab.userInputAt, "The click is used up")
        let made = try XCTUnwrap(DocumentPictureInPicture.window(of: tab))
        let panel = try XCTUnwrap(made.window as? CallPopoutWindow)
        XCTAssertEqual(panel.frame.size, NSSize(width: 320, height: 240 + CallPopoutWindow.siteHeaderHeight))
        XCTAssertEqual(panel.level, .floating)
        XCTAssertEqual(panel.title, "Picture in Picture")
        XCTAssertFalse(WebsitePopupWindow.owns(panel), "Browser commands act on the browser window behind it")
        let header = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual(header.views.compactMap { ($0 as? NSTextField)?.stringValue }, ["127.0.0.1"], "The window names its site")

        let inside = try await js("""
            document.getElementById('clock').click();
            return [document.compatMode, opener.document.title, matchMedia('(display-mode: picture-in-picture)').matches].join();
            """, in: made.tab.web)
        XCTAssertEqual(inside, "CSS1Compat,Clicked,true")
        TabAudio.setMuted(tab, true)
        XCTAssertTrue(TabAudio.isMuted(made.tab), "Muting the tab mutes its window")
        TabAudio.toggleMute(made.tab)
        XCTAssertFalse(TabAudio.isMuted(tab) || TabAudio.isMuted(made.tab), "Mute Tab in the window is the page's")
        tab.lastActive = .distantPast
        XCTAssertEqual(tab.lastUsed, Tab.usedNow, "In use while its window is open")

        _ = try await js("addEventListener('beforeunload', event => event.preventDefault()); return ''", in: made.tab.web)
        made.tab.touched = true
        XCTAssertTrue(made.tab.canLeave { _ in }, "It closes without a question, as in Chrome")
        panel.performClose(nil)
        try await compatibilityWait {
            try await self.js("return String(pip.closed && documentPictureInPicture.window === null && document.getElementById('clock') !== null)") == "true"
        }
        XCTAssertFalse(DocumentPictureInPicture.isOpen(from: tab))
        _ = await tab.history.flushPendingWrites()
        XCTAssertEqual(tab.history.visits(to: try server.url("/timer").absoluteString).count, 1, "The window is not another visit")
    }

    func testOnlyThePageItselfHasOneWindow() async throws {
        let frame = try await js("return [typeof frames[0].documentPictureInPicture, frames[0].ask()].join()")
        XCTAssertEqual(frame, "undefined,", "A frame has neither the API nor what is behind it")
        let clickless = try await js("return documentPictureInPicture.requestWindow().then(() => 'opened', error => error.name)")
        XCTAssertEqual(clickless, "NotAllowedError", "Nobody has clicked the page")
        XCTAssertFalse(DocumentPictureInPicture.isOpen(from: tab))

        let first = try await open()
        first.tab.userInputAt = .now
        _ = try await js("frames[0].ask('focus'); return ''")
        XCTAssertNotNil(first.tab.userInputAt, "A click in the window is the page's, not a frame's")
        let nested = try await js("""
            try { await documentPictureInPicture.requestWindow(); return 'opened' } catch (error) { return error.name }
            """, in: first.tab.web)
        XCTAssertEqual(nested, "NotAllowedError")
        XCTAssertNil(tab.userInputAt)
        _ = try await js("await documentPictureInPicture.requestWindow(); return ''")   // by that click in the first
        let second = try XCTUnwrap(DocumentPictureInPicture.window(of: tab))
        XCTAssertFalse(first === second)
        XCTAssertTrue(first.tab.tornDown)
        XCTAssertFalse(second.tab.tornDown)
    }

    func testTheWindowEndsWithItsPageAndGoesNowhereItself() async throws {
        let left = try await open()
        _ = try await js("pip.location = '/frame'; return ''")
        try await compatibilityWait { left.tab.tornDown }

        let orphan = try await open()
        tab.navigate(to: try server.url("/frame"))
        try await compatibilityWait { orphan.tab.tornDown }
    }

    func testAPlayerInTheWindowIsStillItsPages() async throws {
        _ = try await js("""
            window.v = document.createElement('video'); window.stopped = false;
            Object.defineProperty(v, 'paused', { get: () => stopped });
            v.pause = () => { stopped = true };
            document.body.append(v); v.dispatchEvent(new Event('play')); return ''
            """)
        try await compatibilityWait { MediaState.shared.info(for: self.tab.id)?.playing == true }
        _ = try await open()
        _ = try await js("pip.document.write('<!doctype html><p>Player</p>'); pip.document.close(); return ''")
        for playing in [false, true] {
            _ = try await js("""
                pip.document.body.append(v); stopped = \(!playing);
                v.dispatchEvent(new Event(stopped ? 'pause' : 'play')); return ''
                """)
            try await compatibilityWait { MediaState.shared.info(for: self.tab.id)?.playing == playing }
        }
        MediaState.shared.send(.pauseAll, to: tab)
        try await compatibilityWait { try await self.js("return String(stopped)") == "true" }
        _ = try await js("stopped = false; v.dispatchEvent(new Event('play')); return ''")
        try await compatibilityWait { MediaState.shared.info(for: self.tab.id)?.playing == true }
        _ = try await js("pip.close(); return ''")   // which stops it without an event, and leaves `paused` false
        try await compatibilityWait { MediaState.shared.info(for: self.tab.id)?.playing == false }
    }

    func testTheSizeAPageCanAskFor() {
        let display = NSSize(width: 1600, height: 1000)
        func size(_ width: Double, _ height: Double) -> NSSize {
            DocumentPictureInPicture.contentSize(NSSize(width: width, height: height), display: display)
        }
        XCTAssertEqual(DocumentPictureInPicture.contentSize(nil, display: display), NSSize(width: 320, height: 320))
        XCTAssertEqual(size(500, 400), NSSize(width: 500, height: 400))
        XCTAssertEqual(size(1, 1), DocumentPictureInPicture.minimum)
        XCTAssertEqual(size(1600, 1000), NSSize(width: 800, height: 500), "A quarter of the display, in the page's shape")
        XCTAssertEqual(size(1e15, 1), NSSize(width: 1280, height: 52), "No side over 80% of the display")

        XCTAssertEqual(DocumentPictureInPicture.Request("300,200,1,1")?.canReturn, false)
        XCTAssertNil(DocumentPictureInPicture.Request("0,0,0,0")?.size)
        for bad in ["", "300,0,0,0", "300,200", "-1,2,0,0", "a,b,0,0"] {
            XCTAssertNil(DocumentPictureInPicture.Request(Substring(bad)), bad)
        }
    }
}
