import AppKit
import Combine
import WebKit
import XCTest
@testable import vane

/// What the page scripts say about players and Picture in Picture. Windowless, and the media
/// state is played by the page: nothing here waits on a real decoder.
@MainActor final class MediaPageScriptTests: XCTestCase {
    private func page(_ html: String) async throws -> Tab {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true, profileID: UUID())
        addTeardownBlock { @MainActor in tab.tearDown() }
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://player.example.test/")!),
                                     responseHTML: "<!doctype html><title>Players</title><body>" + html)
        try await compatibilityWait { !tab.web.isLoading && tab.web.title == "Players" }
        return tab
    }

    /// One character past U+00FF, an em dash in a comment say, and WebKit keeps the whole script at
    /// two bytes a character: in Vane for each loaded tab, and again in the page's process.
    func testPageScriptsTakeOneByteACharacter() {
        TestEnvironment.prepare()
        let scripts = Tab.contentController(profileID: Profile.incognito.id).userScripts
        XCTAssertGreaterThan(scripts.count, 20)
        let wide = scripts.filter { script in script.source.unicodeScalars.contains { $0.value > 0xFF } }
        XCTAssertEqual(wide.map { String($0.source.prefix(120)) }, [])
    }

    func testAPlayerThePageRemovesIsNoLongerPlaying() async throws {
        let tab = try await page("<video id=v></video>")
        _ = try await tab.web.evaluateJavaScript("""
            var v = document.getElementById('v'), stopped = false;
            Object.defineProperty(v, 'paused', { get: () => stopped });
            v.dispatchEvent(new Event('play')); true
            """)
        try await compatibilityWait { MediaState.shared.info(for: tab.id)?.playing == true }
        // WebKit pauses it after the removal, so the event stays on the element.
        _ = try await tab.web.evaluateJavaScript("v.remove(); stopped = true; v.dispatchEvent(new Event('pause')); true")
        try await compatibilityWait { MediaState.shared.info(for: tab.id)?.playing != true }
    }

    /// The sound of a call has no player on the page: closing the card must not silence it for good.
    func testClosingThePlayerLeavesACallHeard() async throws {
        let tab = try await page("<audio id=a></audio>")
        _ = try await tab.web.evaluateJavaScript("""
            var a = document.getElementById('a'), stopped = false;
            Object.defineProperty(a, 'paused', { get: () => stopped });
            Object.defineProperty(a, 'duration', { value: Infinity });
            Object.defineProperty(a, 'ended', { value: false });
            a.pause = () => { stopped = true; a.dispatchEvent(new Event('pause')); };
            a.srcObject = new MediaStream();
            a.dispatchEvent(new Event('play')); true
            """)
        try await compatibilityWait { MediaState.shared.info(for: tab.id)?.playing == true }
        XCTAssertEqual(MediaState.shared.info(for: tab.id)?.live, true)
        var closed: Bool?
        MediaState.shared.dismiss(tab) { closed = $0 }
        try await compatibilityWait { closed != nil }
        XCTAssertEqual(closed, true)
        XCTAssertTrue(MediaState.shared.isDismissed(tab.id))
        let stopped = try await tab.web.evaluateJavaScript("stopped") as? Bool
        XCTAssertEqual(stopped, false)
    }

    func testMutingASleepingTabLeavesItAsleep() {
        TestEnvironment.prepare()
        let tab = Tab(isPrivate: true, profileID: UUID())
        defer { tab.tearDown() }
        tab.park(url: URL(string: "https://player.example.test/")!, Parked(title: "Players"))
        var redrawn = 0
        let watch = tab.objectWillChange.sink { _ in redrawn += 1 }
        TabAudio.toggleMute(tab)
        XCTAssertTrue(TabAudio.isMuted(tab))
        XCTAssertNil(tab.existingWeb)
        XCTAssertGreaterThan(redrawn, 0)
        watch.cancel()
    }

    // MARK: - Picture in Picture

    private final class Messages: NSObject, WKScriptMessageHandler {
        var modes: [String] = []
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            if let mode = (message.body as? [String: Any])?["mode"] as? String { modes.append(mode) }
            else if let word = message.body as? String, word != "has-video" { modes.append(word) }
        }
    }

    /// Two videos whose modes are only pretended, in the script's own world. `b` is the smaller.
    private func pictures() async throws -> (WKWebView, Messages) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let messages = Messages(), config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: PictureInPicture.script, injectionTime: .atDocumentEnd,
                                                                forMainFrameOnly: false, in: PictureInPicture.world))
        config.userContentController.add(messages, contentWorld: PictureInPicture.world, name: PictureInPicture.messageName)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 900), configuration: config)
        addTeardownBlock { @MainActor in config.userContentController.removeAllScriptMessageHandlers() }
        web.loadHTMLString("""
            <!doctype html><title>Videos</title>
            <video id=a style="display:block;width:700px;height:400px"></video>
            <video id=b style="display:block;width:500px;height:300px"></video>
            """, baseURL: nil)
        try await compatibilityWait { !web.isLoading && web.title == "Videos" }
        _ = try await run("""
            window.a = document.getElementById('a'); window.b = document.getElementById('b');
            for (const v of [a, b]) {
              v.mode = 'inline'; v.stopped = true;
              Object.defineProperty(v, 'webkitPresentationMode', { get() { return this.mode; } });
              Object.defineProperty(v, 'paused', { get() { return this.stopped; } });
              Object.defineProperty(v, 'videoWidth', { value: 640 });
              Object.defineProperty(v, 'videoHeight', { value: 360 });
              v.webkitSetPresentationMode = function (mode) {
                this.mode = mode; this.dispatchEvent(new Event('webkitpresentationmodechanged'));
              };
            }
            return true;
            """, in: web)
        return (web, messages)
    }

    private func run(_ script: String, in web: WKWebView) async throws -> Any? {
        try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: PictureInPicture.world)
    }

    func testAnotherVideoInFullScreenLeavesPictureInPictureUp() async throws {
        let (web, messages) = try await pictures()
        _ = try await run("""
            a.stopped = false;
            a.webkitSetPresentationMode('picture-in-picture');
            b.webkitSetPresentationMode('fullscreen'); b.webkitSetPresentationMode('inline');
            a.webkitSetPresentationMode('inline');
            return true;
            """, in: web)
        try await compatibilityWait { messages.modes.last == "return" }
        XCTAssertEqual(messages.modes, ["picture-in-picture", "inline", "return"])
    }

    func testTheVideoBeingWatchedIsTheOneThatComesOut() async throws {
        let (web, _) = try await pictures()
        let reply = try await run("""
            const modes = () => a.mode + ' ' + b.mode, seen = [];
            b.stopped = false;                                          // the smaller one plays
            __vanePiPAuto(true, 200, 100); seen.push(modes());
            __vanePiPAuto(false, 200, 100); seen.push(modes());
            b.stopped = true; a.stopped = false;                        // now the other
            await __vanePiP(); seen.push(modes());
            return seen.join();
            """, in: web) as? String
        XCTAssertEqual(reply, "inline picture-in-picture,inline inline,picture-in-picture inline")
    }

    func testAVideoThePageRemovedCanStillLeavePictureInPicture() async throws {
        let (web, messages) = try await pictures()
        let reply = try await run("""
            a.webkitSetPresentationMode('picture-in-picture'); a.remove();
            return [await __vanePiPControl('pause'), await __vanePiPMinimize()].join();
            """, in: web) as? String
        XCTAssertEqual(reply, "true,minimized")
        try await compatibilityWait { messages.modes == ["picture-in-picture", "inline"] }
    }
}
