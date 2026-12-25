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
    private var log: [String] = []

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        log = []
        DocumentPictureInPicture.show = { [unowned self] panel in
            guard let made = WebsitePopupWindow.tab(in: panel) else { log.append("no page in the window"); return }
            log.append("made, url \(made.web.url?.absoluteString ?? "nil")")
            made.navigationStageObserver = { [unowned self] in log.append("\($0.stage) \($0.detail)") }
        }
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
        do { return try await (web ?? tab.web).callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) as? String }
        catch {
            let seen = "log \(log); placement \(String(describing: tab.pictureInPicturePlacement)); input \(AutoDownloads.lastInput) last \(String(describing: tab.popupInput)); user \(tab.hasRecentUserInput); open \(WebsitePopupWindow.live.count)"
            tab.onPopup = { [unowned self] _, _, features in log.append("onPopup \(features)"); return nil }
            log = []
            var tries: [String] = []
            for address in ["about:blank", "about:blank#x", DocumentPictureInPicture.address + "0,0,0,0"] {
                AutoDownloads.lastInput += 1
                let got = try? await tab.web.callAsyncJavaScript("const w = open(address); const s = String(w && w.closed); w?.close(); return s", arguments: ["address": address], in: nil, contentWorld: .page)
                tries.append("\(address) -> \(got ?? "threw") \(log)"); log = []
            }
            XCTFail("\(error)\n\(seen)\n\(tries.joined(separator: "\n"))")
            throw error
        }
    }

    private func open(_ options: String = "{ width: 320, height: 240 }") async throws -> WebsitePopupWindow {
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
        XCTAssertFalse(DocumentPictureInPicture.isOpen(from: tab))

        let first = try await open()
        first.tab.userInputAt = .now
        _ = try await js("frames[0].ask('focus'); return ''")
        XCTAssertNotNil(first.tab.userInputAt, "A click in the window is the page's, not a frame's")
        let nested = try await js("""
            try { await documentPictureInPicture.requestWindow(); return 'opened' } catch (error) { return error.name }
            """, in: first.tab.web)
        XCTAssertEqual(nested, "NotAllowedError")
        let second = try await open()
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

    /// Prints what each address arrives as.
    func testWhatAnAddressArrivesAs() async throws {
        final class Spy: NSObject, WKUIDelegate, WKNavigationDelegate {
            var log: [String] = [], made: [WKWebView] = []
            func webView(_ w: WKWebView, createWebViewWith cfg: WKWebViewConfiguration, for action: WKNavigationAction,
                         windowFeatures: WKWindowFeatures) -> WKWebView? {
                let raw = (action.value(forKey: "request") as? NSURLRequest)?.url
                log.append("asked swift=\(action.request.url?.absoluteString ?? "nil") objc=\((raw as NSURL?)?.absoluteString ?? "nil") size=\(String(describing: windowFeatures.width))x\(String(describing: windowFeatures.height))")
                let web = WKWebView(frame: .zero, configuration: cfg)
                web.navigationDelegate = self
                made.append(web)
                return web
            }
            func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
                log.append("policy \(action.request.url?.absoluteString ?? "nil") type=\(action.navigationType.rawValue) url=\(w.url?.absoluteString ?? "nil")")
                decisionHandler(.allow)
            }
            func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) { log.append("commit \(w.url?.absoluteString ?? "nil")") }
        }
        let spy = Spy(), old = tab.web.uiDelegate
        tab.web.uiDelegate = spy
        defer { tab.web.uiDelegate = old }
        var out: [String] = []
        for address in ["about:blank#vane-picture-in-picture:0,0,0,0", "about:blank#x", "about:blank?vane-picture-in-picture:0,0,0,0", "about:blank?x",
                        "about:blank?x#y", "about:blank", "", try server.url("/frame").absoluteString + "#x"] {
            AutoDownloads.lastInput += 1
            let got = try? await tab.web.callAsyncJavaScript("""
                const w = open(address, '', 'popup,width=320,height=240');
                if (!w) return 'null';
                await new Promise(done => setTimeout(done, 300));
                try {
                  const a = w.document.createElement('a'); a.href = '/x.png';
                  return [w.location.href, w.document.URL, w.document.baseURI, a.href, w.origin, w.opener === window, w.document.compatMode].join(' ');
                } catch (error) { return String(error) }
                """, arguments: ["address": address], in: nil, contentWorld: .page)
            out.append("\(address) -> \(got ?? "threw") | \(URL(string: address)?.absoluteString ?? "nil") | \(spy.log)"); spy.log = []
        }
        print("ADDRESS " + out.joined(separator: "\nADDRESS "))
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
