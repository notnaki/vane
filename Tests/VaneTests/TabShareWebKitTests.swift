import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneMedia

/// Tab sharing as a real page sees it: `getDisplayMedia` in one tab, answered with another
/// tab by the fixture's own picker. Everything sits in a transparent, click-through window
/// that is never key: nothing is shown and nothing takes focus.
@MainActor final class TabShareWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var window: NSWindow!
    private var host: WebHost!
    private var tabs: [Tab] = []
    private var picks = 0

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        server.pages["/meet"] = requesterPage
        server.pages["/source"] = sourcePage
        server.pages["/blue"] = "<title>Blue</title><body style='margin:0;background:#0000ff'></body>"
        server.binaryPages["/tone.wav"] = Self.tone()
        server.contentTypes["/tone.wav"] = "audio/wav"
        server.pages["/offline"] = "<title>Offline</title>"
        server.redirects["/moved.wav"] = try server.url("/tone.wav", host: "localhost")
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 400), styleMask: .borderless,
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 400))
        host = WebHost(nil)
        host.frame = NSRect(x: 400, y: 0, width: 800, height: 400)
        window.contentView!.addSubview(host)
        window.orderFrontRegardless()
    }

    override func tearDown() async throws {
        for session in TabShares.shared.sessions { TabShares.stop(session) }
        TabShareService.chooserForTesting = nil
        tabs.forEach { $0.tearDown() }
        tabs = []
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        server.stop()
    }

    // MARK: - Fixture

    private func load(_ path: String, inHost: Bool) async throws -> Tab {
        let tab = Tab(profileID: UUID())
        tabs.append(tab)
        if inHost { host.show(tab.web, keeping: tabs.compactMap(\.existingWeb)) }
        else {
            tab.web.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            window.contentView!.addSubview(tab.web)
        }
        let url = try server.url(path)
        tab.navigate(to: url)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        return tab
    }

    /// Runs as the body of an async function in the page, as a user gesture.
    @discardableResult
    private func js(_ tab: Tab, _ body: String) async throws -> String? {
        try await tab.web.callAsyncJavaScript("""
            return await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('tab share fixture timed out')), 20000))]);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private func pick(_ tab: Tab, audio: Bool = false) {
        TabShareService.chooserForTesting = { [unowned self] _ in picks += 1; return .tab(tab, audio: audio) }
    }

    /// Two samples of the shared picture as the far end of a call sees it; the source
    /// animates every frame.
    private func pictureChanges(_ requester: Tab) async throws {
        var first: String?
        try await compatibilityWait {
            guard let now = try await self.js(requester, "return sample('remote');"), now != "none" else { return false }
            if first == nil { first = now; return false }
            return now != first
        }
    }

    private let requesterPage = """
        <title>Meet</title>
        <video id=local muted playsinline></video><video id=remote muted playsinline></video>
        <script>
        window.remoteFrames = 0; window.ended = 0;
        window.share = async (audio) => {
          // Made inside the click: the fixture's own listener must not start suspended.
          window.listening = new AudioContext();
          window.stream = await navigator.mediaDevices.getDisplayMedia({ video: { frameRate: 30 }, audio });
          window.video = stream.getVideoTracks()[0];
          video.addEventListener('ended', () => ended++);
          const local = document.getElementById('local'); local.srcObject = stream; await local.play().catch(() => {});
          // Counted, not sampled: WebKit draws a VideoTrackGenerator track's first frame
          // into a canvas forever, though the element itself presents every frame.
          window.localFrames = 0; const lc = () => { localFrames++; local.requestVideoFrameCallback(lc); }; local.requestVideoFrameCallback(lc);
          const pc1 = new RTCPeerConnection(), pc2 = new RTCPeerConnection();
          pc1.onicecandidate = e => e.candidate && pc2.addIceCandidate(e.candidate);
          pc2.onicecandidate = e => e.candidate && pc1.addIceCandidate(e.candidate);
          pc2.ontrack = e => {
            if (e.track.kind !== 'video') return;
            const remote = document.getElementById('remote'); remote.srcObject = new MediaStream([e.track]); remote.play().catch(() => {});
            const count = () => { remoteFrames++; remote.requestVideoFrameCallback(count); };
            remote.requestVideoFrameCallback(count);
          };
          pc1.addTrack(video, stream);
          await pc1.setLocalDescription(); await pc2.setRemoteDescription(pc1.localDescription);
          await pc2.setLocalDescription(); await pc1.setRemoteDescription(pc2.localDescription);
          const audioTrack = stream.getAudioTracks()[0];
          if (audioTrack) {
            window.analyser = new AnalyserNode(listening, { fftSize: 2048 });
            listening.createMediaStreamSource(new MediaStream([audioTrack])).connect(analyser);
          }
          const s = video.getSettings();
          return JSON.stringify({ surface: s.displaySurface, label: video.label.split('://')[0],
                                  kinds: stream.getTracks().map(t => t.kind) });
        };
        window.sample = (id) => {
          const local = document.getElementById(id || 'local');
          if (!local.videoWidth) return 'none';
          const c = document.createElement('canvas'); c.width = 8; c.height = 8;
          const g = c.getContext('2d'); g.drawImage(local, 0, 0, 8, 8);
          return Array.from(g.getImageData(4, 4, 1, 1).data.slice(0, 3)).join(',');
        };
        window.rms = () => {
          const b = new Float32Array(2048); analyser.getFloatTimeDomainData(b);
          let s = 0; for (const x of b) s += x * x; return Math.sqrt(s / b.length);
        };
        // Without a click: the isolated world does not vouch, so native answers 'webkit'.
        window.forged = 'pending';
        // Even a page that found its gesture event's name gets no vouching without a click.
        dispatchEvent(new Event(Object.getOwnPropertyNames(window).find(n => /^_[0-9a-f]{16}$/.test(n)) || 'none'));
        webkit.messageHandlers.\(TabShareScripts.requestName).postMessage({ op: 'request', request: 1, options: {} })
          .then(reply => forged = reply.choice, e => forged = 'error');
        \(TabShareWebKitTests.activation)
        </script>
        """

    private let sourcePage = """
        <title>Source</title>
        <body style="margin:0"><div id=n style="font:80px sans-serif">0</div>
        <audio id=same loop></audio><audio id=cross loop></audio><audio id=file loop></audio>
        <audio id=moved loop></audio><audio id=hls loop></audio><audio id=drm loop></audio>
        <script>
        let n = 0;
        (function frame() {
          n++; document.body.style.background = `rgb(${n % 256},${(n * 7) % 256},${(n * 13) % 256})`;
          document.getElementById('n').textContent = n; requestAnimationFrame(frame);
        })();
        window.osc = () => {
          window.ctx = new AudioContext();
          const o = new OscillatorNode(ctx, { frequency: 440 }), g = new GainNode(ctx, { gain: 0.05 });
          o.connect(g); g.connect(ctx.destination); o.start(); return ctx.state;
        };
        window.play = async (id, src) => {
          const a = document.getElementById(id); a.volume = 0.1; a.src = src; await a.play(); return 'playing';
        };
        // The page routing an element itself: an element Vane routed comes back as a working
        // node fed from Vane's source; any other is the page's own from then on.
        window.routed = id => {
          const own = new AudioContext();
          try {
            const node = own.createMediaElementSource(document.getElementById(id));
            node.connect(own.destination);
            return node instanceof MediaStreamAudioSourceNode ? 'routed' : 'untouched';
          } catch (e) { return 'threw ' + e.name; }
        };
        \(TabShareWebKitTests.activation)
        </script></body>
        """

    /// Whether a page ever holds a user activation it did not get from a click. The fixture's
    /// own calls are gestures, so it first waits for that one to lapse.
    private static let activation = """
        window.activation = async () => {
          const wait = ms => new Promise(r => setTimeout(r, ms));
          const begun = performance.now();
          while (navigator.userActivation.isActive) { if (performance.now() - begun > 15000) return 'never lapsed'; await wait(100); }
          let active = 0;
          const start = performance.now();
          while (performance.now() - start < 2000) { if (navigator.userActivation.isActive) active++; await wait(20); }
          return 'active ' + active;
        };
        """

    /// One second of a 440 Hz tone, as 16-bit mono WAV.
    private static func tone() -> Data {
        let rate = 48_000, count = rate
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(count * 2))
        for i in 0..<count { put(Int16(sin(Double(i) * 2 * .pi * 440 / Double(rate)) * 16_000)) }
        return data
    }

    // MARK: - Tests

    func testATabArrivesAsALiveBrowserTrackThatWebRTCSends() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        // A page that skips the script, or calls without a click, gets WebKit's own answer.
        try await compatibilityWait { try await requester.web.evaluateJavaScript("forged") as? String != "pending" }
        let forged = try await requester.web.evaluateJavaScript("forged") as? String
        XCTAssertEqual(forged, "webkit")
        XCTAssertEqual(picks, 0, "A call without a click must never reach the picker")

        let shared = try await js(requester, "return await share(false);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video"]}"#)
        XCTAssertEqual(picks, 1)
        XCTAssertEqual(TabShares.shared.sessions.first?.source, source)
        try await pictureChanges(requester)
        try await compatibilityWait { try await requester.web.evaluateJavaScript("remoteFrames") as? Int ?? 0 > 10 }
        try await compatibilityWait { try await requester.web.evaluateJavaScript("localFrames") as? Int ?? 0 > 10 }
    }

    func testTabAudioIsThePagesOwnAndUncheckedMediaIsLeftAlone() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        let shared = try await js(requester, "return await share(true);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video","audio"]}"#)

        // Web Audio, then a page-made (blob) element: both reach the track.
        _ = try await js(source, "return osc();")
        try await heard(requester)
        _ = try await js(source, "await ctx.close(); return 'closed';")
        try await compatibilityWait { try await requester.web.evaluateJavaScript("rms()") as? Double ?? 1 < 0.001 }
        let blob = """
            const r = await fetch('/tone.wav'); const url = URL.createObjectURL(await r.blob());
            return await play('same', url);
            """
        _ = try await js(source, blob)
        try await heard(requester)
        let same = try await js(source, "return routed('same');")
        XCTAssertEqual(same, "routed")

        // A cross-origin file with no CORS would come out of a graph as silence, for the user
        // too, so it is not routed: it keeps playing as it was, and is not in the tab's audio.
        _ = try await js(source, "document.getElementById('same').pause(); return 'paused';")
        let cross = try server.url("/tone.wav", host: "localhost").absoluteString
        _ = try await js(source, "return await play('cross', '\(cross)');")
        try await compatibilityWait {
            try await source.web.evaluateJavaScript("document.getElementById('cross').currentTime") as? Double ?? 0 > 0.3
        }
        let level = try await requester.web.evaluateJavaScript("rms()") as? Double ?? 1
        XCTAssertLessThan(level, 0.001)
        let untouched = try await js(source, "return routed('cross');")
        XCTAssertEqual(untouched, "untouched")
    }

    /// A strict CSP refuses the blob worker and worklets: the picture then comes through a
    /// canvas stream and the sound through script processors, on both sides.
    func testPagesWithAStrictCSPStillShareAndAreHeard() async throws {
        let policy = ["Content-Security-Policy": "script-src 'self' 'unsafe-inline'; worker-src 'none'"]
        server.responseHeaders["/meet"] = policy
        server.responseHeaders["/source"] = policy
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        let shared = try await js(requester, "return await share(true);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video","audio"]}"#)
        try await pictureChanges(requester)
        _ = try await js(source, "return osc();")
        try await heard(requester)
    }

    func testStopAndClosingTheSharedTabEndTheTrack() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        // A tab that closes while the picker is up is not shared: the page is refused.
        let doomed = try await load("/blue", inHost: true)
        TabShareService.chooserForTesting = { _ in doomed.tearDown(); return .tab(doomed, audio: false) }
        let refused = try await js(requester, "try { await share(false); return 'shared'; } catch (e) { return e.name; }")
        XCTAssertEqual(refused, "NotAllowedError")
        XCTAssertTrue(TabShares.shared.sessions.isEmpty)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        _ = try await js(requester, "video.stop(); return video.readyState;")
        try await compatibilityWait { TabShares.shared.sessions.isEmpty }

        _ = try await js(requester, "return await share(false);")
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        source.tearDown()
        try await compatibilityWait {
            try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String == "ended,1"
        }
        XCTAssertTrue(TabShares.shared.sessions.isEmpty)
    }

    func testShareThisTabInsteadKeepsTheSameTrack() async throws {
        let source = try await load("/source", inHost: true)
        let blue = try await load("/blue", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        try await pictureChanges(requester)
        let session = try XCTUnwrap(TabShares.shared.sessions.first)
        TabShares.shareInstead(session, blue)
        XCTAssertEqual(session.source, blue)
        try await compatibilityWait {
            guard let rgb = try await self.js(requester, "return sample('remote');")?.split(separator: ",").compactMap({ Int($0) }),
                  rgb.count == 3 else { return false }
            return rgb[2] > 200 && rgb[0] < 60 && rgb[1] < 60
        }
        let state = try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String
        XCTAssertEqual(state, "live,0")
    }

    func testASharedTabInTheBackgroundKeepsDrawing() async throws {
        let source = try await load("/source", inHost: true)
        let other = try await load("/blue", inHost: true)
        let requester = try await load("/meet", inHost: false)
        host.show(source.web, keeping: tabs.compactMap(\.existingWeb))
        pick(source)
        _ = try await js(requester, "return await share(false);")

        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), false, "A shared page draws even in a covered window")
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false, "On screen, it takes the pointer as ever")

        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        XCTAssertFalse(source.web.isHidden, "A hidden page stops drawing")
        XCTAssertEqual(source.web.alphaValue, 0)
        XCTAssertTrue(source.web.isOutOfSight, "…but to Vane it is out of sight: no dialogs or choosers over the tab on screen")
        XCTAssertNil(source.web.hitTest(NSPoint(x: 10, y: 10)))
        XCTAssertFalse(host.accessibilityChildren()?.contains { ($0 as AnyObject) === source.web } ?? false,
                       "VoiceOver does not find the concealed page")
        // Its tracking areas would still hand it hover and the cursor: WebKit ignores them.
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), true)
        try await pictureChanges(requester)

        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.isHidden, "Unshared, it is an ordinary hidden page again")
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), true)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
    }

    /// A shared tab in no card is mounted by `OffscreenPages` in a host of its own, which
    /// must stay unhidden and keep it drawing.
    func testASharedTabInAnOffscreenHostKeepsDrawing() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let offscreen = WebHost(source.web, offscreen: true)
        offscreen.frame = NSRect(x: 400, y: 0, width: 800, height: 400)
        window.contentView!.addSubview(offscreen, positioned: .below, relativeTo: host)
        defer { offscreen.removeFromSuperview() }
        XCTAssertTrue(offscreen.isHidden, "An unshared page in no card is hidden")
        pick(source)
        _ = try await js(requester, "return await share(false);")
        XCTAssertFalse(offscreen.isHidden)
        XCTAssertFalse(source.web.isHidden)
        XCTAssertTrue(source.web.isOutOfSight)
        try await pictureChanges(requester)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(offscreen.isHidden)
    }

    /// Waits for the asking page to hear the share; on a timeout, says which end was quiet.
    private func heard(_ requester: Tab, file: StaticString = #filePath, line: UInt = #line) async throws {
        // The fixture's own listener (Meet's analyser, not Vane's) can stay suspended when a
        // loaded Mac starts it late; a click would resume it on a real page.
        _ = try await js(requester, """
            await Promise.race([listening.resume(), new Promise(r => setTimeout(r, 2000))]);
            return listening.state;
            """)
        do {
            try await compatibilityWait(file: file, line: line) {
                try await requester.web.evaluateJavaScript("rms()") as? Double ?? 0 > 0.003
            }
        } catch {
            let state = try? await requester.web.evaluateJavaScript("""
                JSON.stringify({ listening: listening.state, rms: rms(),
                  track: stream.getAudioTracks().map(t => [t.readyState, t.muted, t.enabled]) })
                """)
            print("TabShare audio diagnostics:", state ?? "none", "captures:", TabShareService.captures.count)
            throw error
        }
    }

    // MARK: - What a page can and cannot do with a share

    /// Native never evaluates script to feed a share, so neither page is handed a user
    /// activation (enough to open popups) while frames and sound flow.
    func testDeliveringAShareNeverHandsAPageAUserActivation() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        _ = try await js(source, "return osc();")
        try await heard(requester)
        // One page at a time, and untouched while it watches: the fixture's own reads are gestures.
        let asking = try await js(requester, "return await activation();")
        XCTAssertEqual(asking, "active 0")
        let shown = try await js(source, "return await activation();")
        XCTAssertEqual(shown, "active 0")
        try await pictureChanges(requester)
    }

    /// What the shared page posts is data: a token or a sample that is script is refused,
    /// and nothing it sends is ever run in the asking page.
    func testPagesCannotTurnTheirMessagesIntoScript() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let replies = try await js(source, """
            const h = webkit.messageHandlers.\(TabShareScripts.tapName), evil = "');window.pwned=1;top.pwned=1;('";
            const a = await h.postMessage({ op: 'hello', token: evil });
            const b = await h.postMessage({ op: 'hello', token: 'abcdef' });
            const c = await h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data: evil });
            const d = await h.postMessage({ op: 'pcm', token: evil, ctx: 0, sr: 48000, data: 'AAAA' });
            const e = await h.postMessage({ op: 'wait', token: evil });
            // Then real samples under the frame's own token, until the far end hears them.
            const loud = new Int16Array(1920);
            for (let i = 0; i < loud.length; i++) loud[i] = (i & 32) ? 12000 : -12000;
            const data = new Uint8Array(loud.buffer).toBase64();
            setInterval(() => h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data }), 20);
            return JSON.stringify([a, b, c, d, e]);
            """)
        XCTAssertEqual(replies, "[null,true,null,null,null]")
        try await heard(requester)
        let asking = try await requester.web.evaluateJavaScript("typeof pwned") as? String
        let shared = try await source.web.evaluateJavaScript("typeof pwned") as? String
        XCTAssertEqual(asking, "undefined")
        XCTAssertEqual(shared, "undefined")
    }

    /// Which of a page's sounds are routed into the share, and which are left alone because
    /// routing them would silence them for the user too.
    func testTabAudioRoutingRules() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")

        // An OfflineAudioContext renders to a buffer: never tapped, never even announced.
        let offline = try await js(source, """
            const o = new OfflineAudioContext(2, 4800, 48000), s = new OscillatorNode(o);
            s.connect(o.destination); s.start(); await o.startRendering(); return 'rendered';
            """)
        XCTAssertEqual(offline, "rendered")
        XCTAssertTrue(TabShareService.audioFrames[source.id]?.isEmpty ?? true)

        // A same-origin file is captured…
        _ = try await js(source, "return await play('file', '/tone.wav');")
        try await heard(requester)
        // …and the page routing it into its own graph afterwards gets a working node, not an
        // error, and is still heard.
        let handed = try await js(source, "return routed('file');")
        XCTAssertEqual(handed, "routed")
        // What was buffered before drains within a quarter second; then it has to keep coming.
        try await Task.sleep(for: .seconds(1))
        try await heard(requester)
        _ = try await js(source, "document.getElementById('file').pause(); return 'paused';")

        // A same-origin URL that redirects elsewhere would be silenced: left alone.
        _ = try await js(source, "return await play('moved', '/moved.wav');")
        try await compatibilityWait {
            try await source.web.evaluateJavaScript("document.getElementById('moved').currentTime") as? Double ?? 0 > 0.3
        }
        let moved = try await js(source, "return routed('moved');")
        XCTAssertEqual(moved, "untouched")

        // Native HLS, and anything that has shown signs of DRM, are left alone too.
        _ = try await js(source, "play('hls', '/live.m3u8').catch(() => {}); return 'asked';")
        let hls = try await js(source, "return routed('hls');")
        XCTAssertEqual(hls, "untouched")
        _ = try await js(source, """
            document.getElementById('drm').dispatchEvent(new Event('encrypted')); return await play('drm', '/tone.wav');
            """)
        try await compatibilityWait {
            try await source.web.evaluateJavaScript("document.getElementById('drm').currentTime") as? Double ?? 0 > 0.3
        }
        let drm = try await js(source, "return routed('drm');")
        XCTAssertEqual(drm, "untouched")
    }

    // MARK: - Helpers

    /// A WebKit SPI flag, as WebKit reports it.
    private func flag(_ web: WKWebView, _ name: String) -> Bool? {
        web.value(forKey: name) as? Bool
    }
}
