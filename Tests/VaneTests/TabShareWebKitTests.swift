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
        server.binaryPages["/short.wav"] = Self.tone(seconds: 0.5)
        server.contentTypes["/short.wav"] = "audio/wav"
        server.pages["/offline"] = "<title>Offline</title>"
        server.redirects["/moved.wav"] = try server.url("/tone.wav", host: "localhost")
        // Timing-Allow-Origin lets a cross-origin hop's timings through: still not routed.
        server.binaryPages["/tao.wav"] = Self.tone()
        server.contentTypes["/tao.wav"] = "audio/wav"
        server.responseHeaders["/tao.wav"] = ["Timing-Allow-Origin": "*"]
        server.redirects["/moved-tao.wav"] = try server.url("/tao.wav", host: "localhost")
        // A real fragmented MP4 stream: appended by an MSE player, and listed by an HLS playlist.
        let media = try await Self.media()
        server.binaryPages["/tone.mp4"] = media.stream
        server.contentTypes["/tone.mp4"] = "audio/mp4"
        server.binaryPages["/hls/init.mp4"] = media.initSegment
        server.contentTypes["/hls/init.mp4"] = "audio/mp4"
        for (index, segment) in media.segments.enumerated() {
            server.binaryPages["/hls/seg\(index).m4s"] = segment.data
            server.contentTypes["/hls/seg\(index).m4s"] = "audio/mp4"
        }
        server.pages["/hls/live.m3u8"] = media.playlist
        server.contentTypes["/hls/live.m3u8"] = "application/vnd.apple.mpegurl"
        // The same playlist at a URL that does not say what it is.
        server.pages["/hls/stream"] = media.playlist
        server.contentTypes["/hls/stream"] = "application/vnd.apple.mpegurl"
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

    private static var madeMedia: TabShareMediaFixture?
    private static func media() async throws -> TabShareMediaFixture {
        if let madeMedia { return madeMedia }
        let made = try await TabShareMediaFixture.make()
        madeMedia = made
        return made
    }

    /// Waits for `condition`, ordering the fixture window back in on every poll as the other
    /// WebKit fixtures do (`reassertForeground`): a loaded or locked Mac can take it out of
    /// the on-screen list, and WebKit stops drawing a page it thinks nobody can see.
    private func until(file: StaticString = #filePath, line: UInt = #line,
                       _ condition: @escaping @MainActor () async throws -> Bool) async throws {
        try await compatibilityWait(file: file, line: line) {
            reassertForeground(self.window, key: false)
            return try await condition()
        }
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

    private func load(_ path: String, inHost: Bool, in store: TabStore? = nil, as kind: TabKind = .today) async throws -> Tab {
        let tab = store?.newBlankTab(focus: false, as: kind) ?? Tab(profileID: UUID())
        tabs.append(tab)
        if inHost { host.show(tab.web, keeping: tabs.compactMap(\.existingWeb)) }
        else {
            tab.web.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            window.contentView!.addSubview(tab.web)
        }
        let url = try server.url(path)
        tab.navigate(to: url)
        try await until { tab.web.url == url && !tab.web.isLoading }
        // Nothing reaches the speakers: the page is muted as the user mutes a tab. WebKit
        // mutes its output only, so a share still hears it, as Chrome's does.
        if !TabAudio.isMuted(tab) { TabAudio.toggleMute(tab) }
        return tab
    }

    /// A profile's store, for what only tabs in a store can do (Share this tab instead,
    /// locked folders).
    private func store() -> TabStore {
        let profile = UUID()
        let space = Space(name: "Tab share fixture", profileID: profile)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile))
        let store = TabStore(profileID: profile, space: space, session: [])
        store.folderAuthentication = FolderAuthentication { _, reply in reply(true); return nil }
        addTeardownBlock { @MainActor in
            let tabs = store.everyTab
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs)
            TabStore.forgetShape(space: space.id, profileID: profile)
            Store.forget(profile)
            try? FileManager.default.removeItem(at: ProfileManager.spacesURL(for: profile, in: Store.directory))
        }
        return store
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
    private func pictureChanges(_ requester: Tab, element: String = "remote") async throws {
        var first: String?
        try await until {
            guard let now = try await self.js(requester, "return sample('\(element)');"), now != "none" else { return false }
            if first == nil { first = now; return false }
            return now != first
        }
    }

    private let requesterPage = """
        <title>Meet</title>
        <video id=local muted playsinline></video><video id=remote muted playsinline></video>
        <script>
        window.remoteFrames = 0; window.ended = 0;
        window.rejections = 0; addEventListener('unhandledrejection', () => rejections++);
        window.share = async (audio) => {
          // Made inside the click: the fixture's own listener must not start suspended.
          window.listening = new AudioContext();
          window.stream = await navigator.mediaDevices.getDisplayMedia({ video: { frameRate: 30 }, audio });
          stream.getTracks().forEach(t => t.addEventListener('ended', () => window.ended++));
          window.video = stream.getVideoTracks()[0];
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
        // A video element counting the frames a track presents.
        window.watch = (track, id) => {
          const v = document.createElement('video'); v.id = id; v.muted = true; v.srcObject = new MediaStream([track]);
          document.body.append(v); v.play().catch(() => {});
          window[id + 'Frames'] = 0; const c = () => { window[id + 'Frames']++; v.requestVideoFrameCallback(c); }; v.requestVideoFrameCallback(c);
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
        // The level over a stretch: its loudest reading, and the share of readings that were loud.
        window.loudest = async ms => {
          let v = 0; const t = performance.now();
          while (performance.now() - t < ms) { v = Math.max(v, rms()); await new Promise(r => setTimeout(r, 40)); }
          return v;
        };
        // Of `n` windows of `ms` each, how many heard sound. Each is longer than the most the
        // receiving mixer holds back (a quarter second), so sound in every one means sound
        // kept arriving.
        window.loudWindows = async (n, ms) => {
          let heard = 0;
          for (let k = 0; k < n; k++) {
            let v = 0; const t = performance.now();
            while (performance.now() - t < ms) { v = Math.max(v, rms()); await new Promise(r => setTimeout(r, 30)); }
            if (v > 0.003) heard++;
          }
          return heard;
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
        <audio id=moved loop></audio><audio id=hls loop></audio><audio id=drm loop></audio><audio id=mse></audio>
        <audio id=tao loop></audio><audio id=stream loop></audio><audio id=short loop></audio><audio id=unlock loop></audio>
        <audio id=late loop></audio>
        <script>
        window.rejections = 0; addEventListener('unhandledrejection', () => rejections++);
        \(TabShareWebM.muxer)
        let n = 0;
        (function frame() {
          n++; document.body.style.background = `rgb(${n % 256},${(n * 7) % 256},${(n * 13) % 256})`;
          document.getElementById('n').textContent = n; requestAnimationFrame(frame);
        })();
        window.osc = () => {
          window.ctx = new AudioContext();
          const o = new OscillatorNode(ctx, { frequency: 440 }), g = window.g = new GainNode(ctx, { gain: 0.05 });
          o.connect(g); g.connect(ctx.destination); o.start(); return ctx.state;
        };
        window.play = async (id, src) => {
          const a = document.getElementById(id); a.volume = 0.1; a.src = src; await a.play(); return 'playing';
        };
        // An MSE player, as YouTube is one, looping: the fixture's fragmented MP4 (AAC), or the
        // WebM (Opus) `makeOpus` made, through a MediaSource (or WebKit's ManagedMediaSource)
        // on a blob URL.
        window.mse = async (kind, codec) => {
          const MS = window[kind]; if (!MS) return 'missing';
          const ms = new MS(), a = document.getElementById('mse'); a.disableRemotePlayback = true; a.volume = 0.1; a.loop = true;
          const bytes = codec === 'opus' ? window.opus : await (await fetch('/tone.mp4')).arrayBuffer();
          a.src = URL.createObjectURL(ms);
          await new Promise(r => ms.addEventListener('sourceopen', r, { once: true }));
          const sb = ms.addSourceBuffer(codec === 'opus' ? 'audio/webm; codecs="opus"' : 'audio/mp4; codecs="mp4a.40.2"');
          sb.appendBuffer(bytes);
          await new Promise(r => sb.addEventListener('updateend', r, { once: true }));
          ms.endOfStream();
          await a.play(); return 'playing';
        };
        // Four seconds of a 440 Hz tone, encoded to Opus with WebCodecs and muxed into WebM.
        window.makeOpus = async () => {
          const packets = []; let head = null;
          const encoder = new AudioEncoder({
            output: (chunk, meta) => {
              const data = new Uint8Array(chunk.byteLength); chunk.copyTo(data); packets.push({ t: chunk.timestamp, data });
              const d = meta && meta.decoderConfig && meta.decoderConfig.description;
              if (d && !head) head = new Uint8Array(d.buffer ? d.buffer.slice(d.byteOffset, d.byteOffset + d.byteLength) : d);
            },
            error: () => {},
          });
          encoder.configure({ codec: 'opus', sampleRate: 48000, numberOfChannels: 2, bitrate: 64000 });
          for (let k = 0; k < 200; k++) {
            const data = new Float32Array(1920);
            for (let i = 0; i < 960; i++) data[i] = data[960 + i] = Math.sin((k * 960 + i) * 2 * Math.PI * 440 / 48000) * 0.37;
            encoder.encode(new AudioData({ format: 'f32-planar', sampleRate: 48000, numberOfFrames: 960, numberOfChannels: 2, timestamp: k * 20000, data }));
          }
          await encoder.flush(); encoder.close();
          if (!head || head[0] !== 79) head = new Uint8Array([79, 112, 117, 115, 72, 101, 97, 100, 1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0]);
          window.opus = vaneWebM(head, packets, Infinity);
          return String(packets.length);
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

    /// A 440 Hz tone, two seconds unless asked, as 16-bit mono WAV.
    private static func tone(seconds: Double = 2) -> Data {
        let rate = 48_000, count = Int(Double(rate) * seconds)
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
        try await until { try await requester.web.evaluateJavaScript("forged") as? String != "pending" }
        let forged = try await requester.web.evaluateJavaScript("forged") as? String
        XCTAssertEqual(forged, "webkit")
        XCTAssertEqual(picks, 0, "A call without a click must never reach the picker")

        let shared = try await js(requester, "return await share(false);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video"]}"#)
        XCTAssertEqual(picks, 1)
        XCTAssertEqual(TabShares.shared.sessions.first?.source, source)
        try await pictureChanges(requester)
        try await until { try await requester.web.evaluateJavaScript("remoteFrames") as? Int ?? 0 > 10 }
        try await until { try await requester.web.evaluateJavaScript("localFrames") as? Int ?? 0 > 10 }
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
        try await quiet(requester)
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
        try await until {
            try await source.web.evaluateJavaScript("document.getElementById('cross').currentTime") as? Double ?? 0 > 0.6
        }
        try await quiet(requester)
        let untouched = try await js(source, "return routed('cross');")
        XCTAssertEqual(untouched, "untouched")
        // Nothing of Vane's ever surfaces as an unhandled rejection in either page.
        let rejections = try await requester.web.evaluateJavaScript("rejections") as? Int
        let shownRejections = try await source.web.evaluateJavaScript("rejections") as? Int
        XCTAssertEqual(rejections, 0)
        XCTAssertEqual(shownRejections, 0)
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
        try await until { TabShares.shared.sessions.isEmpty }

        _ = try await js(requester, "return await share(false);")
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        source.tearDown()
        try await until {
            try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String == "ended,1"
        }
        XCTAssertTrue(TabShares.shared.sessions.isEmpty)
    }

    func testShareThisTabInsteadKeepsTheSameTrack() async throws {
        let profile = store()
        let source = try await load("/source", inHost: true, in: profile)
        let blue = try await load("/blue", inHost: true, in: profile)
        let requester = try await load("/meet", inHost: false, in: profile)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        try await pictureChanges(requester)
        let session = try XCTUnwrap(TabShares.shared.sessions.first)
        TabShares.shareInstead(session, blue)
        XCTAssertEqual(session.source, blue)
        try await until {
            guard let rgb = try await self.js(requester, "return sample('remote');")?.split(separator: ",").compactMap({ Int($0) }),
                  rgb.count == 3 else { return false }
            return rgb[2] > 200 && rgb[0] < 60 && rgb[1] < 60
        }
        let state = try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String
        XCTAssertEqual(state, "live,0")
    }

    func testASharedTabInTheBackgroundKeepsDrawing() async throws {
        let other = try await load("/blue", inHost: true)
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        // The source is above the other page in the host, as the last page shown is.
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
        // Behind the page on screen, with no tooltips or drop target of its own.
        let order = host.subviews
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: source.web)), try XCTUnwrap(order.firstIndex(of: other.web)))
        XCTAssertTrue(source.web.registeredDraggedTypes.isEmpty)
        XCTAssertFalse(other.web.registeredDraggedTypes.isEmpty)
        // Its tracking areas would still hand it hover and the cursor: WebKit ignores them.
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), true)
        try await pictureChanges(requester)

        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.isHidden, "Unshared, it is an ordinary hidden page again")
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), true)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
        XCTAssertFalse(source.web.registeredDraggedTypes.isEmpty, "Its drop target is back")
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
            // Then well-formed samples under the frame's own token, for a graph it says it
            // uses — from a page that is playing nothing, so nothing the user heard.
            const f = await h.postMessage({ op: 'graph', token: 'abcdef', ctx: 0 });
            const loud = new Int16Array(1920);
            for (let i = 0; i < loud.length; i++) loud[i] = (i & 32) ? 12000 : -12000;
            const data = new Uint8Array(loud.buffer).toBase64();
            setInterval(() => h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data }), 20);
            return JSON.stringify([a, b, c, d, e, f]);
            """)
        XCTAssertEqual(replies, "[null,true,null,null,null,null]")
        try await quiet(requester)
        XCTAssertNil(TabShareService.pcmForTesting[source.id], "Samples of a silent page are not forwarded")
        // Sound the page plays is heard.
        _ = try await js(source, "return osc();")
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
        // error, and is still heard: steadily, for longer than any backlog could last.
        let handed = try await js(source, "return routed('file');")
        XCTAssertEqual(handed, "routed")
        try await heardSteadily(requester)
        _ = try await js(source, "document.getElementById('file').pause(); return 'paused';")

        // A same-origin URL that redirects elsewhere would be silenced: left alone. It has
        // been playing from its data, through many chances to be routed, when this is asked.
        _ = try await js(source, "return await play('moved', '/moved.wav');")
        try await playedOn(source, "moved")
        let moved = try await js(source, "return routed('moved');")
        XCTAssertEqual(moved, "untouched")

        // So is one that redirects elsewhere with Timing-Allow-Origin, which lets the other
        // origin's timings through.
        _ = try await js(source, "return await play('tao', '/moved-tao.wav');")
        try await playedOn(source, "tao")
        let tao = try await js(source, "return routed('tao');")
        XCTAssertEqual(tao, "untouched")

        // Native HLS — a real stream, playing — is left alone, whether its URL says so or not.
        _ = try await js(source, "return await play('hls', '/hls/live.m3u8');")
        try await playedOn(source, "hls")
        let hls = try await js(source, "return routed('hls');")
        XCTAssertEqual(hls, "untouched")
        _ = try await js(source, "return await play('stream', '/hls/stream');")
        try await playedOn(source, "stream")
        let stream = try await js(source, "return routed('stream');")
        XCTAssertEqual(stream, "untouched")

        // An autoplay unlock — a data: URL, or any clip under a second — is left alone, and so
        // is the element once it moves on to its real source: routing is for good.
        let unlock = "data:audio/wav;base64," + Self.tone(seconds: 0.4).base64EncodedString()
        _ = try await js(source, "return await play('unlock', '\(unlock)');")
        _ = try await js(source, "return await play('short', '/short.wav');")
        try await playedFor(source, ["unlock", "short"])
        _ = try await js(source, "return await play('unlock', '/tone.wav');")
        try await playedOn(source, "unlock")
        for id in ["short", "unlock"] {
            let left = try await js(source, "return routed('\(id)');")
            XCTAssertEqual(left, "untouched", id)
        }

        // CORS asked for only after the load began does not make it a CORS load.
        let late = try server.url("/tone.wav", host: "localhost").absoluteString
        _ = try await js(source, """
            const a = document.getElementById('late'); a.volume = 0.1;
            a.addEventListener('loadstart', () => { a.crossOrigin = 'anonymous'; }, { once: true });
            a.src = '\(late)'; await a.play(); return 'playing';
            """)
        try await playedOn(source, "late")
        let lateCORS = try await js(source, "return routed('late');")
        XCTAssertEqual(lateCORS, "untouched")

        // So is anything that has shown signs of DRM.
        _ = try await js(source, """
            document.getElementById('drm').dispatchEvent(new Event('encrypted')); return await play('drm', '/tone.wav');
            """)
        try await playedOn(source, "drm")
        let drm = try await js(source, "return routed('drm');")
        XCTAssertEqual(drm, "untouched")
    }

    /// WebKit hands a Web Audio graph silence for a MediaSource element (measured), so an
    /// MSE player — YouTube — is never routed: its sound is decoded from what it appends,
    /// and follows the element — its pauses, seeks, loop and volume — while the user goes on
    /// hearing it as before. Both kinds of MediaSource; AAC in fragmented MP4.
    func testMediaSourcePlayersAreHeardFromWhatTheyAppend() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let element = "document.getElementById('mse')"
        var tried = 0
        for kind in ["ManagedMediaSource", "MediaSource"] {
            let started = try await js(source, "return await mse('\(kind)', 'aac');")
            guard started == "playing" else { continue }
            tried += 1
            try await heard(requester)
            try await until { self.flag(source.web, "_isPlayingAudio") == true }
            // Paused, nothing more comes; playing again, it does.
            _ = try await js(source, "\(element).pause(); return 'paused';")
            try await quiet(requester)
            _ = try await js(source, "await \(element).play(); return 'playing';")
            try await heard(requester)
            // A seek, then the loop's own jump back to the start, each picked up in step.
            _ = try await js(source, "\(element).currentTime = 2.5; return 'seeked';")
            try await heardSteadily(requester)
            // The share hears it after its volume, as Chrome's does: muted, nothing.
            _ = try await js(source, "\(element).muted = true; return 'muted';")
            try await quiet(requester)
            _ = try await js(source, "\(element).muted = false; return 'unmuted';")
            try await heard(requester)
            let routed = try await js(source, "return routed('mse');")
            XCTAssertEqual(routed, "untouched", kind)
            _ = try await js(source, "const a = \(element); a.pause(); a.replaceWith(Object.assign(document.createElement('audio'), { id: 'mse' })); return 'reset';")
            try await quiet(requester)
        }
        XCTAssertGreaterThan(tried, 0, "This WebKit has a MediaSource")
    }

    /// Opus in WebM, YouTube's audio, encoded on the spot with WebCodecs.
    func testAWebMOpusMediaSourcePlayerIsHeard() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let packets = try await js(source, "return await makeOpus();")
        XCTAssertGreaterThan(Int(packets ?? "") ?? 0, 150)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let started = try await js(source, "return await mse('MediaSource', 'opus');")
        XCTAssertEqual(started, "playing")
        try await heardSteadily(requester)
        let advancing = try await js(source, """
            const a = document.getElementById('mse'), t = a.currentTime;
            await new Promise(r => setTimeout(r, 500)); return String(a.currentTime !== t && !a.paused);
            """)
        XCTAssertEqual(advancing, "true", "The user's own playback carries on")
    }

    /// An MSE player already playing when the share starts is heard from then on: what it
    /// appended before is kept. Unshared, nothing of its sound is ever sent.
    func testAMediaSourcePlayerPlayingBeforeTheShareIsHeard() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let started = try await js(source, "return await mse('MediaSource', 'aac');")
        XCTAssertEqual(started, "playing")
        try await playedOn(source, "mse")
        _ = try await js(source, "await new Promise(r => setTimeout(r, 600)); return 'later';")
        XCTAssertNil(TabShareService.pcmForTesting[source.id], "Unshared, nothing is sent")
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        try await heardSteadily(requester)
    }

    /// suppressLocalAudioPlayback: the share hears the page and the user does not. WebKit
    /// reports a page as playing audio only while its output is audible (`_isPlayingAudio`).
    func testSuppressLocalAudioPlaybackSilencesOnlyTheSpeakers() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        _ = try await js(source, "return osc();")
        try await until { self.flag(source.web, "_isPlayingAudio") == true }
        pick(source, audio: true)
        let settings = try await js(requester, """
            await share({ suppressLocalAudioPlayback: true });
            return String(stream.getAudioTracks()[0].getSettings().suppressLocalAudioPlayback);
            """)
        XCTAssertEqual(settings, "true")
        try await heard(requester)
        try await until { self.flag(source.web, "_isPlayingAudio") == false }
        // The page's own calls still behave: it may disconnect from the speakers it believes
        // it is connected to, and connect again, and is still heard.
        let rewired = try await js(source, "try { g.disconnect(ctx.destination); g.connect(ctx.destination); return 'ok'; } catch (e) { return e.name; }")
        XCTAssertEqual(rewired, "ok")
        try await heardSteadily(requester)
        XCTAssertEqual(flag(source.web, "_isPlayingAudio"), false)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        try await until { self.flag(source.web, "_isPlayingAudio") == true }
    }

    /// The tap holds a page's audio nodes weakly: a fire-and-forget source the page lets go
    /// of is collected as it would be without Vane, armed or not.
    func testTheTapDoesNotKeepAPagesFinishedNodes() async throws {
        let source = try await load("/source", inHost: true)
        let pool = source.web.configuration.processPool
        let collect = NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting")
        guard pool.responds(to: collect) else { throw XCTSkip("No JavaScript collection hook in this WebKit") }
        let made = try await js(source, """
            window.gone = [];
            const ctx = new AudioContext(), buffer = new AudioBuffer({ length: 480, sampleRate: 48000 });
            for (let i = 0; i < 200; i++) {
              const node = new AudioBufferSourceNode(ctx, { buffer }); node.connect(ctx.destination); node.start();
              gone.push(new WeakRef(node));
            }
            const last = new AudioBufferSourceNode(ctx, { buffer }); last.connect(ctx.destination); last.start();
            await new Promise(r => { last.onended = r; });
            last.onended = null;
            return String(gone.length);
            """)
        XCTAssertEqual(made, "200")
        try await until {
            pool.perform(collect)
            let alive = try await self.js(source, "await new Promise(r => setTimeout(r, 50)); return String(gone.filter(r => r.deref()).length);")
            return alive == "0"
        }
    }

    /// Samples a page sends are refused before they cost anything: oversized ones, ones for
    /// a ninth graph, and a flood past the frame's budget. The share keeps working through it.
    func testOversizedAndFloodedSamplesAreRefused() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let replies = try await js(source, """
            const h = webkit.messageHandlers.\(TabShareScripts.tapName);
            // A frame saying hello again and again is no way around its budget: four a second.
            const hellos = [];
            for (let i = 0; i < 7; i++) hellos.push(await h.postMessage({ op: 'hello', token: 'abcdef' }));
            await h.postMessage({ op: 'graph', token: 'abcdef', ctx: 0 });
            const huge = 'A'.repeat(1 << 20);
            const a = await h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data: huge });
            const b = await h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 8, sr: 48000, data: 'AAAA' });
            const c = await h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data: 'AA=A' });
            const flood = [];
            for (let i = 0; i < 3000; i++) flood.push(h.postMessage({ op: 'pcm', token: 'abcdef', ctx: 0, sr: 48000, data: 'AAAAAAAA' }));
            await Promise.all(flood);
            return JSON.stringify([hellos, a, b, c]);
            """)
        XCTAssertEqual(replies, "[[true,true,true,true,true,null,null],null,null,null]")
        _ = try await js(source, "return osc();")
        try await heard(requester)
    }

    /// The picker belongs to the document that asked. Navigating away while it is up
    /// answers nobody: no share starts for the page that left, nor for the one in its place.
    func testNavigatingWithThePickerUpStartsNothing() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let elsewhere = try server.url("/offline")
        TabShareService.chooserForTesting = { [unowned self] _ in
            self.picks += 1
            requester.navigate(to: elsewhere)
            try? await self.until { requester.web.url == elsewhere && !requester.web.isLoading }
            return .tab(source, audio: false)
        }
        // Not awaited: the page that asks is gone before its promise could settle.
        _ = try await requester.web.evaluateJavaScript("share(false).catch(() => {}); 1")
        try await until { self.picks == 1 && requester.web.url == elsewhere && !requester.web.isLoading }
        // The picker's answer is weighed after the navigation; give it the turn it needs.
        try await until { TabShareService.pendingAsksForTesting == 0 }
        XCTAssertTrue(TabShares.shared.sessions.isEmpty)
        XCTAssertTrue(TabShareService.captures.isEmpty)
    }

    /// The share's track ends when every track and clone has, as in Chrome: a clone outlives
    /// the original, and the sound outlives the picture.
    func testTracksAndClonesStopOneByOne() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        _ = try await js(requester, "window.copy = video.clone(); watch(copy, 'copy'); video.stop(); return 'stopped';")
        try await until { try await requester.web.evaluateJavaScript("copyFrames") as? Int ?? 0 > 10 }
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        _ = try await js(requester, "copy.stop(); return 'stopped';")
        // The picture is done; the sound goes on.
        _ = try await js(source, "return osc();")
        try await heard(requester)
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        _ = try await js(requester, "stream.getAudioTracks()[0].stop(); return 'stopped';")
        try await until { TabShares.shared.sessions.isEmpty }
    }

    /// A video track the page hands to a worker reads `ended` in the page, but its frames
    /// still flow there: stopping the sound does not end the share. (The worker stopping it
    /// is not seen: the share then lasts until the page leaves or the user stops it.)
    func testAVideoTrackInAWorkerKeepsTheShare() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let moved = try await js(requester, """
            const code = "onmessage = e => { if (e.data && e.data.track) self.t = e.data.track; else if (e.data === 'stop') self.t.stop(); };";
            window.mover = new Worker(URL.createObjectURL(new Blob([code], { type: 'text/javascript' })));
            try { mover.postMessage({ track: video }, [video]); } catch (e) { return 'refused ' + e.name; }
            return 'moved';
            """)
        guard moved == "moved" else { throw XCTSkip("This WebKit cannot transfer a track: \(moved ?? "?")") }
        _ = try await js(requester, "stream.getAudioTracks()[0].stop(); return 'stopped';")
        _ = try await js(requester, "await new Promise(r => setTimeout(r, 1500)); return 'waited';")
        XCTAssertEqual(TabShares.shared.sessions.count, 1, "The worker's track still holds the share")
        try await pictureChanges(requester, element: "remote")
    }

    /// A page held up (an alert, a breakpoint) stops pulling but is still sharing: the
    /// watchdog asks WebKit whether its document is still there rather than timing it out.
    func testABlockedPageKeepsItsShare() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        let frame = capture.frame
        let alive = await TabShareService.stillThere(frame, in: requester.web)
        XCTAssertNotEqual(alive, false)
        let busy = Task { @MainActor in
            _ = try? await requester.web.evaluateJavaScript("{ const t = Date.now(); while (Date.now() - t < 6000) {} } 1")
        }
        // Blocked: no pull held for longer than native ever holds one (a second), not merely
        // between two pulls.
        var idleSince: ContinuousClock.Instant?
        try await until {
            guard !capture.pulling else { idleSince = nil; return false }
            let since = idleSince ?? .now
            idleSince = since
            return ContinuousClock.now - since > .seconds(1.2)
        }
        let checks = capture.checks
        capture.pretendLastPull(.seconds(30))
        try await until { capture.checks > checks }
        XCTAssertTrue(capture.isStarted)
        await busy.value
        try await pictureChanges(requester)
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        // A document that has gone is "not there": a reload replaces it.
        requester.web.reload()
        try await until { TabShareService.captures.isEmpty && !requester.web.isLoading }
        if alive != nil {
            let after = await TabShareService.stillThere(frame, in: requester.web)
            XCTAssertEqual(after, false)
        }
    }

    /// `Permissions-Policy: display-capture` applies to the document whose response it came
    /// on, once that document commits: a 204 carrying a refusal changes nothing on the page
    /// on screen, and a page that commits with one is refused.
    func testPermissionsPolicyAppliesAtCommit() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let refusal = ["Permissions-Policy": "display-capture=()"]
        server.statuses["/empty"] = "204 No Content"
        server.responseHeaders["/empty"] = refusal
        requester.navigate(to: try server.url("/empty"))
        try await until { self.server.requests.contains { $0.hasPrefix("GET /empty ") } && !requester.web.isLoading }
        XCTAssertFalse(TabShareService.policyRefusesForTesting(requester))
        pick(source)
        let allowed = try await js(requester, "try { await share(false); return 'shared'; } catch (e) { return e.name; }")
        XCTAssertEqual(allowed, "shared")
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))

        server.pages["/policy"] = requesterPage
        server.responseHeaders["/policy"] = ["Permissions-Policy": "display-capture=();report-to=x"]
        // With a fragment, which the response's URL never carries.
        let policy = try XCTUnwrap(URL(string: try server.url("/policy").absoluteString + "#call"))
        requester.navigate(to: policy)
        try await until { requester.web.url == policy && !requester.web.isLoading }
        XCTAssertTrue(TabShareService.policyRefusesForTesting(requester))
        let refused = try await js(requester, "try { await share(false); return 'shared'; } catch (e) { return e.name; }")
        XCTAssertEqual(refused, "NotAllowedError")
    }

    /// "Share this tab instead" moves the share and puts the old tab back as it was; a tab
    /// the picker would not list is never shared that way.
    func testShareInsteadRestoresTheOldTabAndKeepsToShareableTabs() async throws {
        let profile = store()
        let source = try await load("/source", inHost: true, in: profile)
        let blue = try await load("/blue", inHost: true, in: profile)
        let requester = try await load("/meet", inHost: false, in: profile)
        host.show(blue.web, keeping: tabs.compactMap(\.existingWeb))
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let session = try XCTUnwrap(TabShares.shared.sessions.first)
        XCTAssertEqual(source.web.alphaValue, 0)
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), false)

        // A tab of another profile, and the asking tab itself, are not offered.
        let stranger = try await load("/blue", inHost: true)
        TabShares.shareInstead(session, stranger)
        TabShares.shareInstead(session, requester)
        XCTAssertTrue(session.source === source)

        TabShares.shareInstead(session, blue)
        XCTAssertTrue(session.source === blue)
        XCTAssertTrue(source.web.isHidden, "The old tab is an ordinary hidden page again")
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), true)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
        XCTAssertTrue(source.web.isOutOfSight, "…and still out of sight")
        let state = try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String
        XCTAssertEqual(state, "live,0")
    }

    /// Locking the folder a shared tab is in ends the share: the page leaves the window, and
    /// the far end gets `ended` rather than a frozen picture.
    func testLockingTheSharedTabsFolderEndsTheShare() async throws {
        let profile = store()
        let source = try await load("/source", inHost: true, in: profile, as: .pinned)
        let requester = try await load("/meet", inHost: false, in: profile)
        let folder = Folder(name: "Private")
        profile.pins = Pins(entries: [.init(row: .folder(folder)), .init(row: .tab(source.id.uuidString), parent: folder.id)])
        pick(source)
        _ = try await js(requester, "return await share(false);")
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        profile.lockFolder(folder.id)
        XCTAssertTrue(profile.isTabLocked(source.id))
        try await until { TabShares.shared.sessions.isEmpty }
        try await until { try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String == "ended,1" }
    }

    /// A parked profile stays hidden — its rows, tooltips and key loop with it — and only its
    /// shared page is lent to the window's park, where it keeps drawing, concealed, and is
    /// given back to its own host afterwards.
    func testAParkedProfilesSharedPageAloneKeepsDrawing() async throws {
        let source = try await load("/source", inHost: false)
        let requester = try await load("/meet", inHost: false)
        let parked = NSView(frame: NSRect(x: 400, y: 0, width: 800, height: 400))
        let card = WebHost(nil)
        card.frame = parked.bounds
        parked.addSubview(card)
        window.contentView!.addSubview(parked)
        defer { parked.removeFromSuperview() }
        card.show(source.web)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        parked.isHidden = true

        let park = SharePark()
        park.frame = window.contentView!.bounds
        window.contentView!.addSubview(park, positioned: .below, relativeTo: nil)
        defer { park.removeFromSuperview() }
        park.park(source.web)
        XCTAssertTrue(source.web.superview === park)
        XCTAssertTrue(parked.isHidden, "The profile itself stays hidden")
        XCTAssertNil(card.web)
        XCTAssertFalse(source.web.isHidden)
        XCTAssertEqual(source.web.alphaValue, 0)
        XCTAssertTrue(source.web.isOutOfSight)
        XCTAssertNil(park.hitTest(NSPoint(x: 10, y: 10)))
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), true)
        // The card does not take back a page it lent.
        card.show(source.web)
        XCTAssertTrue(source.web.superview === park)
        try await pictureChanges(requester)

        // A card on screen — the same tab shown in another window — takes it, and the loan ends.
        let shown = WebHost(nil)
        shown.frame = NSRect(x: 400, y: 0, width: 800, height: 400)
        window.contentView!.addSubview(shown)
        defer { shown.removeFromSuperview() }
        shown.show(source.web)
        XCTAssertTrue(source.web.superview === shown)
        XCTAssertTrue(park.pages.isEmpty)
        XCTAssertEqual(source.web.alphaValue, 1)
        try await pictureChanges(requester)
        // Parked again, then its window closing: the park lets go, and holds nothing any more.
        park.park(source.web)
        XCTAssertTrue(SharePark.holds(source.web))
        park.releaseAll()
        XCTAssertNil(source.web.superview)
        XCTAssertFalse(WebHost.cardHolds(source.web), "OffscreenPages may mount it again")

        card.show(source.web)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.superview === card)
        XCTAssertTrue(card.web === source.web)
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
    }

    /// A shared Meet page concealed behind another tab, popped out into the call window, is
    /// shown there (not left at zero alpha ignoring every event), and goes back concealed.
    /// The panel is never ordered in.
    func testACallWindowShowsAConcealedSharedPage() async throws {
        let source = try await load("/source", inHost: true)
        let other = try await load("/blue", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        XCTAssertEqual(source.web.alphaValue, 0)
        let panel = CallPopoutWindow(frame: NSRect(x: 0, y: 0, width: 420, height: 320), back: {}, dismiss: {})
        defer { panel.close() }
        host.remove(source.web)
        panel.mount(source.web)
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertFalse(source.web.isOutOfSight)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
        host.restoreCallPage(source.web)
        XCTAssertTrue(source.web.superview === host)
        XCTAssertEqual(source.web.alphaValue, 0, "Back behind the tab on screen, concealed and still drawing")
        XCTAssertFalse(source.web.isHidden)
        XCTAssertTrue(source.web.isOutOfSight)
        // Put back in the window's root view, as a dismissed call window does when its tab has
        // no card: concealed while shared, hidden once the share ends — not left drawing.
        host.remove(source.web)
        window.contentView!.addSubview(source.web, positioned: .below, relativeTo: nil)
        WebHost.conceal(source.web)
        XCTAssertEqual(source.web.alphaValue, 0)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.isHidden)
        XCTAssertEqual(source.web.alphaValue, 1)
        XCTAssertEqual(flag(source.web, "_ignoresAllEvents"), false)
    }

    // MARK: - Helpers

    /// A WebKit SPI flag, as WebKit reports it.
    private func flag(_ web: WKWebView, _ name: String) -> Bool? {
        web.value(forKey: name) as? Bool
    }

    /// The element has played on from its own data past several of the moments Vane decides
    /// whether to route it.
    private func playedOn(_ tab: Tab, _ id: String) async throws {
        try await until {
            try await tab.web.evaluateJavaScript("document.getElementById('\(id)').currentTime") as? Double ?? 0 > 0.8
        }
    }

    /// Elements too short for `playedOn` have been playing (looping) for a second and a half.
    private func playedFor(_ tab: Tab, _ ids: [String]) async throws {
        let all = ids.map { "document.getElementById('\($0)')" }.joined(separator: ", ")
        let playing = try await js(tab, "await new Promise(r => setTimeout(r, 1500)); return String([\(all)].every(a => !a.paused && a.readyState > 1));")
        XCTAssertEqual(playing, "true")
    }

    /// Heard in each of five windows of 350 ms in a row: each longer than the most the
    /// receiving mixer ever holds back (a quarter second), so the sound kept coming. A busy
    /// Mac's dropout costs a retry, not a duty cycle it cannot meet.
    private func heardSteadily(_ requester: Tab) async throws {
        try await until { try await self.js(requester, "return String(await loudWindows(5, 350));") == "5" }
    }

    /// Quiet over 600 ms: whatever was buffered has drained, and nothing new comes.
    private func quiet(_ requester: Tab) async throws {
        try await until { try await self.js(requester, "return String(await loudest(600));").flatMap(Double.init) ?? 1 < 0.001 }
    }
}
