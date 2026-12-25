import AppKit
import ExtensionResourceBridge
import ScreenCaptureKit
import WebKit
import XCTest
@testable import vane
@testable import VaneMedia

/// Tab sharing as a real page sees it: `getDisplayMedia` in one tab, answered with another
/// tab by the fixture's own picker. Everything sits in a click-through window beyond the
/// displays that is never key: nothing is shown and nothing takes focus.
@MainActor final class TabShareWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var window: NSWindow!
    private var host: WebHost!
    private var tabs: [Tab] = []
    private var picks = 0

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        SharedPageView.covering = ""   // not what an earlier test last had over a page
        // The user's own pointer is never drawn into a test's frames.
        TabShareService.Capture.pointerForTesting = NSPoint(x: -100_000, y: -100_000)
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
        // The same tone as files: an M4A (sample tables), its frames as ADTS, a WAV from a
        // server that ignores ranges, and a WAV another origin serves with CORS.
        let file = try await Self.mediaFile()
        server.binaryPages["/tone.m4a"] = file.m4a
        server.contentTypes["/tone.m4a"] = "audio/mp4"
        server.binaryPages["/tone.aac"] = file.adts
        server.contentTypes["/tone.aac"] = "audio/aac"
        server.binaryPages["/whole.wav"] = Self.tone()
        server.contentTypes["/whole.wav"] = "audio/wav"
        server.wholeOnly = ["/whole.wav"]
        server.binaryPages["/cors.wav"] = Self.tone()
        server.contentTypes["/cors.wav"] = "audio/wav"
        server.responseHeaders["/cors.wav"] = ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "range"]
        server.pages["/hls/live.m3u8"] = media.playlist
        server.contentTypes["/hls/live.m3u8"] = "application/vnd.apple.mpegurl"
        // The same playlist at a URL that does not say what it is.
        server.pages["/hls/stream"] = media.playlist
        server.contentTypes["/hls/stream"] = "application/vnd.apple.mpegurl"
        window = AwayWindow(contentRect: NSRect(x: -9000, y: 0, width: 1200, height: 400), styleMask: .borderless,
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 400))
        host = WebHost(nil)
        host.frame = NSRect(x: 400, y: 0, width: 800, height: 400)
        window.contentView!.addSubview(host)
        window.orderFrontRegardless()
    }

    /// A window AppKit leaves where it is put: off every display.
    private final class AwayWindow: NSWindow {
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private static var madeFile: (m4a: Data, adts: Data)?
    private static func mediaFile() async throws -> (m4a: Data, adts: Data) {
        if let madeFile { return madeFile }
        let made = try await TabShareMediaFixture.file(seconds: 30)
        madeFile = made
        return made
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
        TabShareService.Capture.pointerForTesting = nil
        TabShareService.Capture.snapshotsOnlyForTesting = false
        tabs.forEach { $0.tearDown() }
        tabs = []
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        server.stop()
    }

    /// Why ScreenCaptureKit gives this Mac no picture of the fixture's window, or nil when it
    /// does: asked of the system directly, with nothing of the share's, so a share that gets no
    /// frames where the system has them still fails. A CI machine may have none to give (no
    /// display to composite, a service that will not start); snapshots carry the share there.
    private static var askedWindowServer: String??
    private func noWindowServerPicture() async -> String? {
        if let asked = Self.askedWindowServer { return asked }
        final class First: NSObject, SCStreamOutput, @unchecked Sendable {
            private let lock = NSLock()
            private var came = false
            var picture: Bool { lock.withLock { came } }
            func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
                if sample.imageBuffer != nil { lock.withLock { came = true } }
            }
        }
        var why: String?
        do {
            let number = CGWindowID(window.windowNumber)
            guard let found = try await SCShareableContent.currentProcess.windows.first(where: { $0.windowID == number }) else { throw CocoaError(.fileNoSuchFile) }
            let config = SCStreamConfiguration(), first = First()
            config.width = 64; config.height = 64
            let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: found), configuration: config, delegate: nil)
            try stream.addStreamOutput(first, type: .screen, sampleHandlerQueue: .global())
            try await stream.startCapture()
            let deadline = ContinuousClock.now + .seconds(10)
            while !first.picture, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            if !first.picture { why = "it started, and sent no picture in ten seconds" }
            try? await stream.stopCapture()
        } catch { why = "\(error)" }
        if let why { print("TabShare: ScreenCaptureKit is unavailable here: \(why)") }
        Self.askedWindowServer = .some(why)
        return why
    }

    // MARK: - Fixture

    private func load(_ path: String, inHost: Bool, in store: TabStore? = nil, as kind: TabKind = .today, isPrivate: Bool = false) async throws -> Tab {
        let tab = store?.newBlankTab(focus: false, as: kind) ?? Tab(isPrivate: isPrivate, profileID: UUID())
        tabs.append(tab)
        if inHost { host.show(tab.web, keeping: tabs.compactMap(\.existingWeb)) }
        else {
            tab.web.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
            window.contentView!.addSubview(tab.web)
        }
        awake(tab, true)
        let url = try server.url(path)
        tab.navigate(to: url)
        try await until { tab.web.url == url && !tab.web.isLoading }
        // Nothing reaches the speakers: the page is muted as the user mutes a tab. WebKit
        // mutes its output only, so a share still hears it, as Chrome's does.
        if !TabAudio.isMuted(tab) { TabAudio.toggleMute(tab) }
        return tab
    }

    /// Beyond the displays WebKit counts the fixture's window as covered, and stops its pages'
    /// drawing. On screen they would draw.
    private func awake(_ tab: Tab, _ on: Bool) {
        VaneSetBooleanPreference(tab.web, NSSelectorFromString("_setWindowOcclusionDetectionEnabled:"), !on)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: tab.web.window)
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
        tab.userInputAt = .now    // stands in for a click
        return try await tab.web.callAsyncJavaScript("""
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
          // Made and started inside the click: WebKit left this listener suspended in 18 of 60
          // runs when only made there, and the share, sound and all, went unheard.
          window.listening = new AudioContext(); listening.resume();
          window.stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio });
          stream.getTracks().forEach(t => t.addEventListener('ended', () => window.ended++));
          window.video = stream.getVideoTracks()[0];
          const local = document.getElementById('local'); local.srcObject = stream; await local.play().catch(() => {});
          // Counted, not sampled: WebKit draws a VideoTrackGenerator track's first frame
          // into a canvas forever, though the element itself presents every frame.
          window.localFrames = 0; const lc = () => { localFrames++; local.requestVideoFrameCallback(lc); }; local.requestVideoFrameCallback(lc);
          const pc1 = window.pc1 = new RTCPeerConnection(), pc2 = new RTCPeerConnection();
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
                                  // getTracks() order is WebKit's hash order, not insertion order.
                                  kinds: [...stream.getVideoTracks(), ...stream.getAudioTracks()].map(t => t.kind) });
        };
        // A video element counting the frames a track presents.
        window.watch = (track, id) => {
          const v = document.createElement('video'); v.id = id; v.muted = true; v.srcObject = new MediaStream([track]);
          document.body.append(v); v.play().catch(() => {});
          window[id + 'Frames'] = 0; const c = () => { window[id + 'Frames']++; v.requestVideoFrameCallback(c); }; v.requestVideoFrameCallback(c);
        };
        // Pixels of the far end's picture, at full size, that are not the blue page.
        window.notBlue = () => {
          const v = document.getElementById('remote'); if (!v.videoWidth) return -1;
          const c = document.createElement('canvas'); c.width = v.videoWidth; c.height = v.videoHeight;
          const g = c.getContext('2d'); g.drawImage(v, 0, 0); const d = g.getImageData(0, 0, c.width, c.height).data;
          let n = 0; for (let i = 0; i < d.length; i += 4) if (d[i] > 100 || d[i + 1] > 100 || d[i + 2] < 150) n++;
          return n;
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
        // Without a click: the isolated world does not vouch, so native refuses.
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
        <audio id=same></audio><audio id=cross></audio><audio id=file></audio>
        <audio id=moved></audio><audio id=hls></audio><audio id=drm></audio><audio id=mse></audio>
        <audio id=tao></audio><audio id=stream></audio><audio id=short loop></audio><audio id=unlock></audio>
        <audio id=late></audio>
        <script>
        window.rejections = 0; addEventListener('unhandledrejection', () => rejections++);
        \(TabShareWebM.muxer)
        \(TabShareWebM.ogg)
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
        // An element (made if the page has none by that id), at a tenth of full volume unless asked.
        // Thirty-second files, not looped: WebKit now and then freezes a looping element at its
        // restart, in any web view, shared or not (measured in a plain one).
        window.play = async (id, src, volume) => {
          let a = document.getElementById(id);
          if (!a) { a = document.createElement('audio'); a.id = id; document.body.append(a); }
          a.volume = volume === undefined ? 0.1 : volume; a.src = src; await a.play(); return 'playing';
        };
        // Opus files the page makes itself (`makeOpus` first), played from a Blob.
        window.playOpusFile = async (id, kind) => {
          const bytes = kind === 'ogg' ? vaneOgg(window.opusHead, window.opusPackets, 255) : window.opus;
          return await play(id, URL.createObjectURL(new Blob([bytes], { type: kind === 'ogg' ? 'audio/ogg' : 'audio/webm' })));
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
          for (let k = 0; k < 1500; k++) {
            const data = new Float32Array(1920);
            for (let i = 0; i < 960; i++) data[i] = data[960 + i] = Math.sin((k * 960 + i) * 2 * Math.PI * 440 / 48000) * 0.37;
            encoder.encode(new AudioData({ format: 'f32-planar', sampleRate: 48000, numberOfFrames: 960, numberOfChannels: 2, timestamp: k * 20000, data }));
          }
          await encoder.flush(); encoder.close();
          if (!head || head[0] !== 79) head = new Uint8Array([79, 112, 117, 115, 72, 101, 97, 100, 1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0]);
          window.opus = vaneWebM(head, packets, Infinity); window.opusHead = head; window.opusPackets = packets;
          return String(packets.length);
        };
        // The page routing an element into a graph of its own, as a visualiser does.
        window.routed = id => {
          const own = window.own = new AudioContext();
          try {
            const node = own.createMediaElementSource(document.getElementById(id));
            node.connect(own.destination);
            return node instanceof MediaElementAudioSourceNode ? 'routed' : 'other';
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
    private static func tone(seconds: Double = 30) -> Data {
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
        // A call without a click is refused.
        try await until { try await requester.web.evaluateJavaScript("forged") as? String != "pending" }
        let forged = try await requester.web.evaluateJavaScript("forged") as? String
        XCTAssertEqual(forged, "cancel")
        XCTAssertEqual(picks, 0, "A call without a click must never reach the picker")

        let shared = try await js(requester, "return await share(false);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video"]}"#)
        XCTAssertEqual(picks, 1)
        XCTAssertEqual(TabShares.shared.sessions.first?.source, source)
        try await pictureChanges(requester)
        try await until { try await requester.web.evaluateJavaScript("remoteFrames") as? Int ?? 0 > 10 }
        try await until { try await requester.web.evaluateJavaScript("localFrames") as? Int ?? 0 > 10 }
    }

    /// The share hears the page's own sound, each element at its own volume, as Chrome's
    /// capture does: Web Audio, and an element playing a Blob the page made. A cross-origin
    /// file Vane may not read (no CORS) is not heard, and plays on for the user untouched;
    /// one its server lets any origin read is heard, though the element never asked for CORS.
    func testTabAudioIsThePagesOwnAtItsElementsLevel() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        let shared = try await js(requester, "return await share(true);")
        XCTAssertEqual(shared, #"{"surface":"browser","label":"web-contents-media-stream","kinds":["video","audio"]}"#)

        _ = try await js(source, "return osc();")
        try await heardAt(requester, Self.tenth)
        _ = try await js(source, "await ctx.close(); return 'closed';")
        try await quiet(requester)
        let blob = """
            const r = await fetch('/tone.wav'); const url = URL.createObjectURL(await r.blob());
            const playing = await play('same', url); URL.revokeObjectURL(url); return playing;
            """
        _ = try await js(source, blob)
        try await heardAt(requester, Self.tenth)

        _ = try await js(source, "document.getElementById('same').pause(); return 'paused';")
        try await quiet(requester)
        let cross = try server.url("/tone.wav", host: "localhost").absoluteString
        _ = try await js(source, "return await play('cross', '\(cross)');")
        try await playedOn(source, "cross")
        try await quiet(requester)
        _ = try await js(source, "document.getElementById('cross').pause(); return 'paused';")
        let open = try server.url("/cors.wav", host: "localhost").absoluteString
        _ = try await js(source, "return await play('open', '\(open)');")
        try await heardAt(requester, Self.tenth)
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
        try await heardAt(requester, Self.tenth)
    }

    /// An http page has no AudioWorklet (secure contexts only): its sound comes through a
    /// script processor, and nothing of Vane's surfaces as the page's unhandled rejection.
    func testAnInsecurePageIsHeardThroughAScriptProcessor() async throws {
        let httpsOnly = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        defer { HTTPSOnly.enabled = httpsOnly }
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        source.web.loadHTMLString("""
            <title>Insecure</title><script>window.bad = []; addEventListener('unhandledrejection', e => bad.push(String(e.reason)));
            window.osc = () => { window.ctx = new AudioContext(); const o = new OscillatorNode(ctx, { frequency: 440 }), g = new GainNode(ctx, { gain: 0.05 });
              o.connect(g); g.connect(ctx.destination); o.start(); return ctx.state; };</script>
            """, baseURL: URL(string: "http://insecure.example/"))
        try await until { !source.web.isLoading && source.web.title == "Insecure" }
        let context = try await js(source, "return String(isSecureContext) + ' ' + typeof new AudioContext().audioWorklet;")
        XCTAssertEqual(context, "false undefined")
        _ = try await js(source, "return osc();")
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        try await heardAt(requester, Self.tenth)
        let bad = try await js(source, "return JSON.stringify(bad);")
        XCTAssertEqual(bad, "[]")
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

    /// The asking page's side of a capture handle: what each of its tracks says, and what it
    /// heard, the original's word first.
    private static let handles = """
        window.heard = [];
        window.known = t => { const h = t.getCaptureHandle(); return h ? h.handle + ' of ' + h.origin : 'none'; };
        window.listen = () => {
          window.copy = video.clone();
          video.oncapturehandlechange = () => heard.push(known(video));
          copy.addEventListener('capturehandlechange', () => heard.push('copy ' + known(copy)));
          return known(video);
        };
        """

    /// What a shared page says of itself (`setCaptureHandleConfig`) reaches the origins it
    /// names and no other, as in Chrome: it is how Meet finds the deck behind a Slides tab.
    /// The asking page hears of every change, a page that goes and a tab shared instead included.
    func testACaptureHandleReachesOnlyTheOriginsThePageAllows() async throws {
        let site = try server.url("").absoluteString
        server.pages["/deck"] = """
            <title>Deck</title><body><script>
            window.say = config => { try { return String(navigator.mediaDevices.setCaptureHandleConfig(config)); } catch (e) { return e.name; } };
            say({ exposeOrigin: true, handle: 'deck', permittedOrigins: ['\(site)/any/path', 'https://meet.example'] });
            </script></body>
            """
        let profile = store()
        let blue = try await load("/blue", inHost: true, in: profile)
        let deck = try await load("/deck", inHost: true, in: profile)
        let requester = try await load("/meet", inHost: false, in: profile)
        pick(deck)
        let first = try await js(requester, Self.handles + "await share(false); return listen();")
        XCTAssertEqual(first, "deck of \(site)", "Known as soon as the tab is shared")
        func hears(_ handle: String, line: UInt = #line) async throws {
            try await until(line: line) { try await requester.web.evaluateJavaScript("heard.join('; ')") as? String == "\(handle); copy \(handle)" }
            _ = try await requester.web.evaluateJavaScript("heard.length = 0")
        }

        // The document takes its handle with it, and brings it back.
        deck.navigate(to: try server.url("/offline"))
        try await hears("none")
        deck.back()
        try await hears("deck of \(site)")

        // Chrome's refusals change nothing. In a frame it is the page's to say, not the frame's.
        let refused = try await js(deck, """
            const f = document.createElement('iframe'); f.src = '/blue';
            await new Promise(r => { f.onload = r; document.body.append(f); });
            let framed; try { framed = String(f.contentWindow.navigator.mediaDevices.setCaptureHandleConfig()); } catch (e) { framed = e.name; }
            return [framed, say({ handle: 'x'.repeat(1025) }), say({ permittedOrigins: ['*', '\(site)'] }), say({ permittedOrigins: ['nowhere'] })].join(' ');
            """)
        XCTAssertEqual(refused, "InvalidStateError TypeError NotSupportedError NotSupportedError")

        _ = try await js(deck, "return say({ handle: 'slide 2', permittedOrigins: ['*'] });")
        try await hears("slide 2 of undefined")
        _ = try await js(deck, "return say({ exposeOrigin: true, handle: 'slide 3', permittedOrigins: ['https://meet.example'] });")
        try await hears("none")
        // An origin is WebKit's to name, whatever a page posts by itself.
        _ = try await js(deck, """
            await webkit.messageHandlers.\(TabShareScripts.requestName).postMessage({ op: 'handle', expose: true, origin: 'https://docs.example', handle: 'forged', origins: ['*'] });
            return 'sent';
            """)
        try await hears("forged of \(site)")

        TabShares.shareInstead(try XCTUnwrap(TabShares.shared.sessions.first), blue)
        try await hears("none")
        _ = try await js(blue, "navigator.mediaDevices.setCaptureHandleConfig({ handle: 'blue', permittedOrigins: ['*'] }); return 'set';")
        try await hears("blue of undefined")
        let stopped = try await js(requester, "video.stop(); return known(video) + ', ' + known(copy);")
        XCTAssertEqual(stopped, "none, blue of undefined")
    }

    /// As in Chrome, private tabs tell each other nothing; one that shares itself knows itself.
    func testAPrivateTabTellsOnlyItselfItsCaptureHandle() async throws {
        let shown = try await load("/blue", inHost: true, isPrivate: true)
        let requester = try await load("/meet", inHost: true, isPrivate: true)
        for tab in [shown, requester] {
            _ = try await js(tab, "navigator.mediaDevices.setCaptureHandleConfig({ handle: 'private', permittedOrigins: ['*'] }); return 'set';")
        }
        pick(shown)
        let other = try await js(requester, Self.handles + "await share(false); return known(video);")
        XCTAssertEqual(other, "none")
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        pick(requester)
        let own = try await js(requester, "await share(false); return known(video);")
        XCTAssertEqual(own, "private of undefined")
    }

    func testASharedTabInTheBackgroundKeepsDrawing() async throws {
        let other = try await load("/blue", inHost: true)
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        // The source is above the other page in the host, as the last page shown is.
        host.show(source.web, keeping: tabs.compactMap(\.existingWeb))
        // Its window covered by another app's from before the share: WebKit has stopped it.
        awake(source, false)
        try await until { try await source.web.evaluateJavaScript("document.visibilityState") as? String == "hidden" }
        pick(source)
        _ = try await js(requester, "return await share(false);")
        try await pictureChanges(requester)

        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), false, "A shared page draws even in a covered window")
        XCTAssertFalse(ShareStage.holds(source.web), "On screen, it stays where it is")
        let size = source.web.frame.size

        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        XCTAssertTrue(ShareStage.holds(source.web), "Behind another tab, it has a stage of its own")
        XCTAssertFalse(source.web.isHidden, "A hidden page stops drawing")
        XCTAssertEqual(source.web.frame.size, size, "The picture does not change shape")
        XCTAssertTrue(source.web.isOutOfSight, "To Vane it is out of sight: no dialogs or choosers over the tab on screen")
        let stage = try XCTUnwrap(source.web.window)
        XCTAssertTrue(stage.ignoresMouseEvents)
        XCTAssertFalse(stage.canBecomeKey || stage.canBecomeMain || stage.isAccessibilityElement() || stage.canHide)
        XCTAssertTrue(stage.accessibilityChildren()?.isEmpty ?? true, "VoiceOver does not find it")
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(stage.frame) }, "Off every display")
        try await pictureChanges(requester)

        // Selected again, it is back in its card and the stage is gone.
        host.show(source.web, keeping: tabs.compactMap(\.existingWeb))
        XCTAssertTrue(source.web.superview === host)
        XCTAssertFalse(source.web.isOutOfSight)
        XCTAssertFalse(stage.isVisible)
        try await pictureChanges(requester)

        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.superview === host)
        XCTAssertTrue(source.web.isHidden, "Unshared, it is an ordinary hidden page again")
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), true)
    }

    /// A tab in no card that starts being shared — one playing on in `OffscreenPages`' hidden
    /// host — goes to a stage, and waits there, hidden, to be mounted again when that host has
    /// gone by the end of the share.
    func testASharedTabInAnOffscreenHostKeepsDrawing() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let offscreen = WebHost(source.web, offscreen: true)
        offscreen.frame = NSRect(x: 400, y: 0, width: 800, height: 400)
        window.contentView!.addSubview(offscreen, positioned: .below, relativeTo: host)
        XCTAssertTrue(offscreen.isHidden, "An unshared page in no card is hidden")
        pick(source)
        _ = try await js(requester, "return await share(false);")
        XCTAssertTrue(ShareStage.holds(source.web))
        XCTAssertTrue(WebHost.cardHolds(source.web), "Not for OffscreenPages to mount")
        XCTAssertFalse(source.web.isHidden)
        offscreen.removePage()
        offscreen.removeFromSuperview()
        try await pictureChanges(requester)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.isHidden)
        XCTAssertNotNil(source.web.window, "Still in a window: its media plays on")
        XCTAssertFalse(WebHost.cardHolds(source.web), "OffscreenPages may mount it")
        // Shared again before then, it draws again; and is as it was once that is over.
        let again = TabShares.Session(source: source, requester: requester, site: "again.example", audio: false)
        TabShares.shared.add(again)
        XCTAssertTrue(ShareStage.holds(source.web))
        XCTAssertFalse(source.web.isHidden, "Shared again while it waited, it is drawing")
        TabShares.shared.remove(again)
        XCTAssertTrue(source.web.isHidden)
        try await until { source.web.window == nil }
    }

    /// A page that is hard work to draw: 900 cells of gradient and shadow, a backdrop blur over
    /// them and a turning 3D box. A snapshot of it takes most of a tenth of a second.
    private static let heavyPage = """
        <title>Heavy</title><style>
        body { margin: 0; background: #123; color: #fff; font: 14px sans-serif; }
        #grid { display: grid; grid-template-columns: repeat(30, 1fr); gap: 4px; }
        .c { height: 24px; border-radius: 6px; background: linear-gradient(45deg, #f06, #48f); box-shadow: 0 4px 16px rgba(0,0,0,.6); }
        #glass { position: fixed; inset: 60px 200px; backdrop-filter: blur(24px); background: rgba(255,255,255,.1); }
        #box { position: fixed; left: 40%; top: 30%; width: 120px; height: 120px; background: linear-gradient(#ff0, #0af);
               transform-style: preserve-3d; animation: turn 3s linear infinite; }
        @keyframes turn { to { transform: perspective(600px) rotateY(360deg) rotateX(360deg); } }
        #tick { position: fixed; left: 0; top: 0; width: 64px; height: 64px; }
        </style><div id=grid></div><div id=glass></div><div id=box></div><canvas id=tick width=64 height=64></canvas><script>
        for (let i = 0; i < 900; i++) document.getElementById('grid').append(Object.assign(document.createElement('div'), { className: 'c' }));
        window.n = 0; const g = document.getElementById('tick').getContext('2d');
        (function frame() { n++; g.fillStyle = `rgb(${n % 256},${(n * 7) % 256},${(n * 13) % 256})`; g.fillRect(0, 0, 64, 64); requestAnimationFrame(frame); })();
        </script>
        """

    /// A page that is hard to draw goes on arriving, on screen and behind another tab. With
    /// VANE_TAB_SHARE_PERFORMANCE=1 it is measured, and held to 40 frames a second: well under
    /// what a quiet Mac does, and more than a busy CI machine can be asked for.
    func testAHeavyPageIsSharedSmoothlyOnScreenAndBehindAnotherTab() async throws {
        server.pages["/heavy"] = Self.heavyPage
        window.setContentSize(NSSize(width: 1840, height: 800))
        host.frame = NSRect(x: 400, y: 0, width: 1440, height: 800)
        let other = try await load("/blue", inHost: true)
        let source = try await load("/heavy", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        let measured = ProcessInfo.processInfo.environment["VANE_TAB_SHARE_PERFORMANCE"] == "1"
        for place in ["on screen", "behind another tab", "with the asking tab hidden too"] {
            if place != "on screen" { host.show(other.web, keeping: tabs.compactMap(\.existingWeb)) }
            if place.hasPrefix("with") { requester.web.isHidden = true }
            let before = capture.delivered
            do { try await until { capture.delivered > before + (measured ? 60 : 5) } } catch { print("TabShare \(place):", capture.picture); throw error }
            guard measured else { continue }
            let pids = [("app", getpid()), ("page", pid(source.web, "_webProcessIdentifier")), ("gpu", pid(source.web, "_gpuProcessIdentifier"))]
            let cpu = pids.map { Self.cpu($0.1) }
            func numbers() async throws -> [Double] {
                let text = try await self.js(requester, """
                    let sent = 0; (await pc1.getStats()).forEach(r => { if (r.type === 'outbound-rtp') sent = r.framesEncoded; });
                    return JSON.stringify([localFrames, sent, performance.now()]);
                    """)
                return (try JSONSerialization.jsonObject(with: Data((text ?? "[]").utf8)) as? [Double]) ?? []
            }
            let drawn = try await source.web.evaluateJavaScript("n") as? Double ?? 0
            let (a, frames, passed, start) = (try await numbers(), capture.accepted, capture.delivered, CACurrentMediaTime())
            try await Task.sleep(for: .seconds(4))
            let (b, seconds) = (try await numbers(), CACurrentMediaTime() - start)
            let passedOn = Double(capture.delivered - passed) / seconds
            let page = (try await source.web.evaluateJavaScript("n") as? Double ?? 0) - drawn
            let captured = Double(capture.accepted - frames) / seconds
            let shown = (b[0] - a[0]) / ((b[2] - a[2]) / 1000)
            let sent = (b[1] - a[1]) / ((b[2] - a[2]) / 1000)
            let used = zip(pids, cpu).map { "\($0.0) \(Int(((Self.cpu($0.1) - $1) / seconds * 100).rounded()))%" }.joined(separator: ", ")
            var load = [0.0, 0, 0]; getloadavg(&load, 3)
            print(String(format: "TabShare heavy page %@: page %.1f, captured %.1f, passed on %.1f, shown to the site %.1f, sent over WebRTC %.1f fps; CPU %@; load %.1f; %@",
                         place, page / seconds, captured, passedOn, shown, sent, used, load[0], capture.picture))
            XCTAssertGreaterThanOrEqual(captured, 40, place)
            // A hidden page's own video element presents less, and WebKit's encoder there gives
            // way to a busy Mac; what it sends still counts.
            XCTAssertGreaterThanOrEqual(place.hasPrefix("with") ? sent : shown, place.hasPrefix("with") ? 25 : 40, place)
        }
    }

    private func pid(_ web: WKWebView, _ name: String) -> pid_t {
        web.responds(to: NSSelectorFromString(name)) ? (web.value(forKey: name) as? NSNumber)?.int32Value ?? 0 : 0
    }

    /// Seconds of processor time a process has used.
    private static func cpu(_ pid: pid_t) -> Double {
        var info = rusage_info_current()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
        }
        var base = mach_timebase_info(); mach_timebase_info(&base)
        return ok == 0 ? Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9 : 0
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

    /// Media elements are heard from their files, read and decoded by Vane, never by taking
    /// the element over: at the element's volume (a quiet one quietly, a muted one not at
    /// all), whatever the file's shape, from a server with or without ranges, through seeks.
    /// What Vane cannot read — a redirect to another origin without CORS, a stream that is
    /// not a file (HLS), DRM — is not heard, and plays on for the user as before.
    func testMediaElementsAreHeardFromTheirFilesAtTheirLevel() async throws {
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

        // Same-origin WAV at a tenth, then at 0.02, then muted.
        _ = try await js(source, "return await play('file', '/tone.wav');")
        try await heardAt(requester, Self.tenth)
        _ = try await js(source, "document.getElementById('file').volume = 0.02; return 'quieter';")
        try await heardAt(requester, Self.fiftieth)
        _ = try await js(source, "document.getElementById('file').muted = true; return 'muted';")
        try await quiet(requester)
        _ = try await js(source, "const a = document.getElementById('file'); a.muted = false; a.volume = 0.1; a.currentTime = 1.2; return 'back';")
        try await heardSteadily(requester)
        try await heardAt(requester, Self.tenth)
        // The page routing it into a graph of its own from then on is heard through that graph.
        let routed = try await js(source, "return routed('file');")
        XCTAssertEqual(routed, "routed")
        try await heardSteadily(requester)
        _ = try await js(source, "document.getElementById('file').pause(); await own.close(); return 'paused';")
        try await quiet(requester)

        // Other shapes of file: an M4A (sample tables), its AAC as ADTS, a WAV from a server
        // that ignores ranges, a data: URL — each at the element's level, one at a time.
        let unlock = "data:audio/wav;base64," + Self.tone(seconds: 1.5).base64EncodedString()
        for (id, src, level) in [("m4a", "/tone.m4a", Self.aacTenth), ("aac", "/tone.aac", Self.aacTenth),
                                 ("whole", "/whole.wav", Self.tenth), ("unlock", unlock, Self.tenth)] {
            _ = try await js(source, "return await play('\(id)', '\(src)');")
            do { try await heardAt(requester, level) } catch { XCTFail("\(id) not heard at its level"); throw error }
            _ = try await js(source, "document.getElementById('\(id)').pause(); return 'paused';")
            try await quiet(requester)
        }

        // Not readable, or not a file: not heard, and playing on for the user all the same.
        let silent = ["moved": "/moved.wav", "tao": "/moved-tao.wav", "hls": "/hls/live.m3u8", "stream": "/hls/stream"]
        for (id, src) in silent.sorted(by: { $0.key < $1.key }) {
            _ = try await js(source, "return await play('\(id)', '\(src)');")
            try await playedOn(source, id)
            do { try await quiet(requester) } catch { XCTFail("\(id) was heard"); throw error }
            _ = try await js(source, "document.getElementById('\(id)').pause(); return 'paused';")
        }
        _ = try await js(source, """
            document.getElementById('drm').dispatchEvent(new Event('encrypted')); return await play('drm', '/tone.wav');
            """)
        try await playedOn(source, "drm")
        try await quiet(requester)
    }

    /// Opus files a page made itself (WebM, Ogg), played from a Blob it then let go of.
    func testOpusFilesFromABlobAreHeard() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        let packets = try await js(source, "return await makeOpus();")
        XCTAssertGreaterThan(Int(packets ?? "") ?? 0, 150)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        var played = 0
        for kind in ["webm", "ogg"] {
            let started = try await js(source, "try { return await playOpusFile('\(kind)', '\(kind)'); } catch (e) { return e.name; }")
            guard started == "playing" else { print("TabShare: this WebKit does not play \(kind) Opus files: \(started ?? "?")"); continue }
            played += 1
            // A 0.37 sine at a tenth.
            try await heardAt(requester, 0.015...0.04)
            _ = try await js(source, "document.getElementById('\(kind)').pause(); return 'paused';")
            try await quiet(requester)
        }
        XCTAssertGreaterThan(played, 0, "This WebKit plays an Opus file")
    }

    /// An element that was already playing — its click long over — when the share starts is
    /// heard from then on: no context of Vane's has to be let start, so no gesture is needed.
    func testAnElementPlayingBeforeTheShareIsHeard() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        _ = try await js(source, "return await play('file', '/tone.wav', 0.1);")
        let lapsed = try await js(source, """
            const t = performance.now();
            while (navigator.userActivation.isActive && performance.now() - t < 15000) await new Promise(r => setTimeout(r, 100));
            return String(!navigator.userActivation.isActive);
            """)
        XCTAssertEqual(lapsed, "true")
        XCTAssertNil(TabShareService.pcmForTesting[source.id], "Unshared, nothing is sent")
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        try await heardAt(requester, Self.tenth)
        try await heardSteadily(requester)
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
            try await heardAt(requester, Self.aacTenth)
            try await until { self.flag(source.web, "_isPlayingAudio") == true }
            // Paused, nothing more comes; playing again, it does.
            _ = try await js(source, "\(element).pause(); return 'paused';")
            try await quiet(requester)
            _ = try await js(source, "await \(element).play(); return 'playing';")
            try await heardAt(requester, Self.aacTenth)
            // A seek, then the loop's own jump back to the start, each picked up in step.
            _ = try await js(source, "\(element).currentTime = 2.5; return 'seeked';")
            try await heardSteadily(requester)
            // The share hears it after its volume, as Chrome's does: muted, nothing.
            _ = try await js(source, "\(element).muted = true; return 'muted';")
            try await quiet(requester)
            _ = try await js(source, "\(element).muted = false; return 'unmuted';")
            try await heardAt(requester, Self.aacTenth)
            _ = try await js(source, "\(element).volume = 0.3; return 'louder';")
            try await heardAt(requester, 0.05...0.11)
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
        try await heardAt(requester, Self.aacTenth)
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
        try await heardAt(requester, Self.aacTenth)
        try await heardSteadily(requester)
    }

    /// suppressLocalAudioPlayback: the share hears the page and the user does not — the whole
    /// tab, as in Chrome: WebKit's page mute, apart from (and never shown as) the user's own.
    /// Nothing reaches the speakers at any point: the source is never unmuted while it plays.
    func testSuppressLocalAudioPlaybackMutesTheTabNotTheShare() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        let settings = try await js(requester, """
            await share({ suppressLocalAudioPlayback: true });
            return String(stream.getAudioTracks()[0].getSettings().suppressLocalAudioPlayback);
            """)
        XCTAssertEqual(settings, "true")
        // The user's mute off, with nothing playing yet: the share keeps the tab muted.
        TabAudio.setMuted(source, false)
        XCTAssertFalse(TabAudio.isMuted(source), "The user's mute is the user's")
        guard muted(source.web) == true else {
            TabAudio.setMuted(source, true)
            return XCTFail("The suppressed tab is not muted: nothing is played")
        }
        _ = try await js(source, "return osc();")
        try await heardAt(requester, Self.tenth)
        // Closed first: both are 440 Hz at one level, and out of phase they cancel to silence.
        _ = try await js(source, "await ctx.close(); return await play('file', '/tone.wav');")
        try await heardSteadily(requester)
        XCTAssertFalse(TabAudio.isAudible(source))
        XCTAssertEqual(muted(source.web), true)
        _ = try await js(source, "document.getElementById('file').pause(); return 'stopped';")
        TabAudio.setMuted(source, true)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertEqual(muted(source.web), true, "The user's own mute stays")
        TabAudio.setMuted(source, false)
        XCTAssertEqual(muted(source.web), false, "Unshared, the tab plays to the speakers again")
        TabAudio.setMuted(source, true)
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
        requester.userInputAt = .now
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

    /// `stream.clone()` is made of the share's own track clones: the share lasts while the
    /// copy does, and ends with it.
    func testAStreamsCloneIsMadeOfTheSharesTracks() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source, audio: true)
        _ = try await js(requester, "return await share(true);")
        let copied = try await js(requester, """
            window.copy = stream.clone(); const t = copy.getVideoTracks()[0];
            return [copy !== stream, t !== video, t.label.split('://')[0], t.getSettings().displaySurface, copy.getTracks().length].join(' ');
            """)
        XCTAssertEqual(copied, "true true web-contents-media-stream browser 2")
        _ = try await js(requester, "stream.getTracks().forEach(t => t.stop()); watch(copy.getVideoTracks()[0], 'copy'); return 'stopped';")
        try await until { try await requester.web.evaluateJavaScript("copyFrames") as? Int ?? 0 > 10 }
        XCTAssertEqual(TabShares.shared.sessions.count, 1)
        _ = try await js(requester, "copy.getTracks().forEach(t => t.stop()); return 'stopped';")
        try await until { TabShares.shared.sessions.isEmpty }
    }

    /// The track follows the tab's size, as Chrome's does, and the site's constraints; it
    /// reads as Chrome's: the pointer drawn as it moves, a device id, the constraints given.
    /// An animating page arrives at no less than ten frames a second.
    func testTheTrackFollowsTheTabAndTheSitesConstraints() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let scale = Int(try XCTUnwrap(source.web.window).backingScaleFactor)
        let read = """
            const s = video.getSettings(), v = document.getElementById('local');
            return [s.width, s.height, s.frameRate, v.videoWidth, v.videoHeight, s.cursor, s.deviceId.split('://')[0], JSON.stringify(video.getConstraints())].join(' ');
            """
        let tail = "motion web-contents-media-stream {}"
        try await until { try await self.js(requester, read) == "\(800 * scale) \(400 * scale) 60 \(800 * scale) \(400 * scale) \(tail)" }
        try await until {
            let before = try await requester.web.evaluateJavaScript("localFrames") as? Int ?? 0
            try await Task.sleep(for: .seconds(3))
            let after = try await requester.web.evaluateJavaScript("localFrames") as? Int ?? 0
            return after - before >= 30
        }
        // The tab resized: the track follows once the size holds.
        host.frame.size = NSSize(width: 600, height: 300)
        try await until { try await self.js(requester, read) == "\(600 * scale) \(300 * scale) 60 \(600 * scale) \(300 * scale) \(tail)" }
        let applied = try await js(requester, "await video.applyConstraints({ width: 400, height: 400, frameRate: 10 }); return 'applied';")
        XCTAssertEqual(applied, "applied")
        try await until { try await self.js(requester, read) == #"400 200 10 400 200 motion web-contents-media-stream {"width":400,"height":400,"frameRate":10}"# }
    }

    /// Vane brings the shared tab forward, so the asking page is often hidden for the whole
    /// share: its sender still gets frames, through the worker or (a CSP refusing workers)
    /// the canvas.
    func testAHiddenAskingPageStillSendsThePicture() async throws {
        try await hiddenRequesterSends()
    }

    func testAHiddenAskingPageWithAStrictCSPStillSendsThePicture() async throws {
        server.responseHeaders["/meet"] = ["Content-Security-Policy": "script-src 'self' 'unsafe-inline'; worker-src 'none'"]
        try await hiddenRequesterSends()
    }

    private func hiddenRequesterSends() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        _ = try await js(requester, """
            window.sent = async () => { let n = -1; (await pc1.getStats()).forEach(s => { if (s.type === 'outbound-rtp') n = s.framesEncoded; }); return n; };
            return 'ok';
            """)
        func rate() async throws -> Double {
            let a = try await requester.web.callAsyncJavaScript("return await sent();", contentWorld: .page) as? Int ?? 0
            try await Task.sleep(for: .seconds(3))
            let b = try await requester.web.callAsyncJavaScript("return await sent();", contentWorld: .page) as? Int ?? 0
            return Double(b - a) / 3
        }
        var visible = 0.0, hidden = 0.0
        try await until { visible = try await rate(); return visible >= 10 }
        requester.web.isHidden = true
        try await until { try await requester.web.evaluateJavaScript("document.visibilityState") as? String == "hidden" }
        try await until { hidden = try await rate(); return hidden >= 10 }
        print("TabShare hidden requester: \(visible) frames/s visible, \(hidden) hidden")
    }

    /// The pointer over the shared tab is drawn into its picture while it moves, and gone two
    /// seconds after it stops, as Chrome's tab capture has it.
    func testThePointerIsDrawnWhileItMovesOverTheSharedTab() async throws {
        let source = try await load("/blue", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        try await until { try await requester.web.evaluateJavaScript("notBlue()") as? Int == 0 }
        let window = try XCTUnwrap(source.web.window)
        let centre = source.web.convert(NSPoint(x: source.web.bounds.midX, y: source.web.bounds.midY), to: nil)
        // The window server draws the real pointer, which no test moves: only that it is asked to.
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        if await noWindowServerPicture() == nil {
            try await until { capture.target?.cursor == false }
            TabShareService.Capture.pointerForTesting = window.convertPoint(toScreen: centre)
            try await until { capture.target?.cursor == true }
            try await until { capture.target?.cursor == false }
        }
        // Into a snapshot Vane draws it itself.
        TabShareService.Capture.snapshotsOnlyForTesting = true
        try await until { capture.target == nil }
        TabShareService.Capture.pointerForTesting = window.convertPoint(toScreen: NSPoint(x: centre.x + 5, y: centre.y))
        try await until { try await requester.web.evaluateJavaScript("notBlue()") as? Int ?? 0 > 20 }
        try await until { try await requester.web.evaluateJavaScript("notBlue()") as? Int == 0 }
    }

    /// The window server's crop is always a moment behind the page: while the page moves in
    /// its window, or something comes to lie over it, no frame shows what is beside or above.
    func testNothingBesideOrOverAMovingPageIsEverInItsPicture() async throws {
        server.pages["/shimmer"] = """
            <title>Shimmer</title><body style='margin:0;background:#0000ff'><script>let n = 0;
            (function f() { n++; document.body.style.background = `rgb(0,${n % 40},255)`; requestAnimationFrame(f); })();</script></body>
            """
        let source = try await load("/shimmer", inHost: true)
        let requester = try await load("/meet", inHost: false)
        window.setContentSize(NSSize(width: 1300, height: 400))
        let content = try XCTUnwrap(window.contentView)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.red.cgColor
        let cover = NSView(frame: NSRect(x: 600, y: 100, width: 200, height: 200))
        cover.wantsLayer = true
        cover.layer?.backgroundColor = NSColor.red.cgColor
        // One of Vane's own in the web view itself, as the swipe's arrow is.
        let inside = InPage(frame: NSRect(x: 100, y: 100, width: 200, height: 200))
        inside.wantsLayer = true
        inside.layer?.backgroundColor = NSColor.red.cgColor
        let live = await noWindowServerPicture() == nil
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        try await until { live ? capture.accepted > 0 : capture.snapshots > 0 }
        _ = try await js(requester, """
            const v = document.getElementById('remote'), c = Object.assign(document.createElement('canvas'), { width: 100, height: 50 }), g = c.getContext('2d', { willReadFrequently: true });
            window.looked = 0; window.strays = 0;
            const look = () => {
              g.drawImage(v, 0, 0, 100, 50); const d = g.getImageData(0, 0, 100, 50).data; looked++;
              for (let i = 0; i < d.length; i += 4) if (d[i] > 60) { strays++; break; }
              v.requestVideoFrameCallback(look);
            };
            v.requestVideoFrameCallback(look); return 'looking';
            """)
        try await until { try await requester.web.evaluateJavaScript("looked") as? Int ?? 0 > 2 }
        for step in 0..<60 {
            host.frame.origin.x = step % 6 < 3 ? 400 : 440
            if step % 10 == 5 { content.addSubview(cover) } else if step % 10 == 8 { cover.removeFromSuperview() }
            if step % 10 == 1 { source.web.addSubview(inside) } else if step % 10 == 4 { inside.removeFromSuperview() }
            try await Task.sleep(for: .milliseconds(60))
        }
        cover.removeFromSuperview()
        let (frames, pictures) = (capture.accepted, capture.pictures)
        host.frame.origin.x = 420
        do { try await until { live ? capture.accepted > frames : capture.pictures > pictures } } catch { XCTFail(capture.picture); throw error }
        try await Task.sleep(for: .milliseconds(500))
        let seen = try await js(requester, "return looked + ' ' + strays;")
        print("TabShare moving page: looked at and stray", seen ?? "", capture.picture)
        XCTAssertEqual(seen?.split(separator: " ").last, "0", capture.picture)
        XCTAssertGreaterThan(capture.refused + capture.snapshots, 0)
    }

    private final class InPage: NSView {}

    /// A page that is still but for one change now and then: each change gets there, and stays,
    /// whatever the capture was being changed to as it came — the pointer starting or stopping,
    /// a new size, a place in the window — on screen and on its stage. No other frame follows to
    /// make up for a lost one. (An animating page hides it.)
    func testAStillPagesLastChangeAlwaysArrives() async throws {
        server.pages["/slides"] = """
            <title>Slides</title><body style='margin:0;background:rgb(255,0,0)'>
            <script>window.show = c => { document.body.style.background = c; return 'shown'; };</script></body>
            """
        let other = try await load("/blue", inHost: true)
        let source = try await load("/slides", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        let red = "rgb(255,0,0)", blue = "rgb(0,0,255)"
        func arrives(_ colour: String, _ what: String) async throws {
            func there() async throws -> Bool {
                let rgb = (try await self.js(requester, "return sample('remote');") ?? "").split(separator: ",").compactMap { Int($0) }
                guard rgb.count == 3 else { return false }
                return colour == red ? rgb[0] > 180 && rgb[2] < 80 : rgb[2] > 180 && rgb[0] < 80
            }
            do { try await until { try await there() } } catch {
                // Which hop still has the last picture: the page, the capture, or the call.
                let far = try? await self.js(requester, """
                    const l = document.getElementById('local'), r = document.getElementById('remote');
                    return `sent ${l.videoWidth}x${l.videoHeight}, ${localFrames} frames; far end ${r.videoWidth}x${r.videoHeight}, ${remoteFrames} frames, ${sample('remote')}`;
                    """)
                let page = try? await source.web.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
                XCTFail("\(what), to \(colour): the page is \(page ?? "?"); \(far ?? "?"); \(capture.picture)")
                throw error
            }
            // Nor is an older picture sent again after it.
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(150))
                let stays = try await there()
                XCTAssertTrue(stays, "\(what), then lost: \(capture.picture)")
            }
        }
        try await arrives(red, "The first slide")
        let window = try XCTUnwrap(source.web.window)
        var next = blue
        for step in 0..<12 {
            let centre = source.web.convert(NSPoint(x: source.web.bounds.midX + CGFloat(step), y: source.web.bounds.midY), to: nil)
            let what = ["The pointer", "A new size", "A new place"][step % 3] + ", step \(step)"
            switch step % 3 {
            case 0: TabShareService.Capture.pointerForTesting = window.convertPoint(toScreen: centre)
            case 1: host.frame.size.width = step % 2 == 0 ? 800 : 760
            default: host.frame.origin.x = step % 2 == 0 ? 400 : 420
            }
            // From before the capture has taken it up to after: the change comes in between.
            try await Task.sleep(for: .milliseconds(step * 6))
            _ = try await source.web.evaluateJavaScript("show('\(next)')")
            try await arrives(next, what)
            next = next == red ? blue : red
        }
        // Behind another tab, still long enough for the pump to have slowed down.
        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        for step in 0..<3 {
            try await Task.sleep(for: .seconds(step == 0 ? 2.5 : 1.5))
            _ = try await source.web.evaluateJavaScript("show('\(next)')")
            try await arrives(next, "On its stage, step \(step)")
            next = next == red ? blue : red
        }
        // Taking a still page for a dead capture would stall it at every rest this long. CI's
        // window server goes quiet for seconds by itself now and then, so one clean rest will do.
        // Five seconds: the pump slows down after one, and a stall is two of silence after that.
        var rested = capture.stalls == 0
        for _ in 0..<3 where !rested {
            let taken = capture.accepted
            _ = try await source.web.evaluateJavaScript("show('\(next)')")
            next = next == red ? blue : red
            try await until { capture.accepted > taken }
            let stalls = capture.stalls
            try await Task.sleep(for: .seconds(5))
            rested = capture.stalls == stalls
        }
        XCTAssertTrue(rested, "A still page is not taken for a dead capture: \(capture.picture)")
    }

    /// When the window server refuses or stops a capture, or goes silent, snapshots carry the picture
    /// at once and the capture comes back by itself. "Stop Sharing" in macOS's own sharing menu ends
    /// the share, as Chrome's does.
    func testAStoppedCaptureFallsBackToSnapshotsAndComesBack() async throws {
        let source = try await load("/source", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        try await until { capture.pictures > 0 }
        TabShareService.Capture.snapshotsOnlyForTesting = true
        let drawn = capture.snapshots
        try await until { capture.snapshots > drawn + 5 }
        try await pictureChanges(requester)
        let state = try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String
        XCTAssertEqual(state, "live,0")
        TabShareService.Capture.snapshotsOnlyForTesting = false
        if let why = await noWindowServerPicture() { throw XCTSkip("Snapshots carried the share; no ScreenCaptureKit here to come back: \(why)") }
        let captured = capture.accepted
        try await until { capture.accepted > captured + 5 }
        try await pictureChanges(requester)
        capture.failCaptureForTesting(byUser: false)
        let again = capture.accepted
        try await until { capture.accepted > again + 5 }
        // Silent, with no error to say so: a display unplugged, a sleep.
        let stalls = capture.stalls
        capture.silenceCaptureForTesting()
        try await until { capture.stalls > stalls }
        let after = capture.accepted
        try await until { capture.accepted > after + 5 }
        capture.failCaptureForTesting(byUser: true)
        try await until { try await requester.web.evaluateJavaScript("video.readyState + ',' + ended") as? String == "ended,1" }
        XCTAssertTrue(TabShares.shared.sessions.isEmpty)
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
        XCTAssertTrue(ShareStage.holds(source.web))
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), false)

        // A tab of another profile, and the asking tab itself, are not offered.
        let stranger = try await load("/blue", inHost: true)
        TabShares.shareInstead(session, stranger)
        TabShares.shareInstead(session, requester)
        XCTAssertTrue(session.source === source)

        TabShares.shareInstead(session, blue)
        XCTAssertTrue(session.source === blue)
        XCTAssertTrue(source.web.isHidden, "The old tab is an ordinary hidden page again")
        XCTAssertTrue(source.web.superview === host)
        XCTAssertEqual(flag(source.web, "_windowOcclusionDetectionEnabled"), true)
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

    /// Vane's own window contents, a profile's, showing `path` in its one tab. The asking page
    /// is in a window of its own.
    private func browserWindow(_ path: String) async throws -> (TabStore, ShownStore, BrowserWindowHost, Tab, Tab) {
        let home = store()
        home.window = window
        window.setContentSize(NSSize(width: 1200, height: 800))
        let shown = ShownStore(home), browser = BrowserWindowHost(shown: shown)
        window.contentView = browser
        let source = home.newBlankTab(focus: true, as: .today)
        tabs.append(source)
        let url = try server.url(path)
        source.navigate(to: url)
        try await until {
            browser.layoutSubtreeIfNeeded()
            return source.web.url == url && !source.web.isLoading && source.web.window === self.window
        }
        if !TabAudio.isMuted(source) { TabAudio.toggleMute(source) }
        home.palette = nil
        let away = AwayWindow(contentRect: NSRect(x: -9000, y: 900, width: 400, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        away.isReleasedWhenClosed = false
        away.ignoresMouseEvents = true
        away.orderFrontRegardless()
        addTeardownBlock { @MainActor in home.window = nil; away.close() }
        let requester = Tab(profileID: home.profileID)
        tabs.append(requester)
        requester.web.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        away.contentView!.addSubview(requester.web)
        requester.navigate(to: try server.url("/meet"))
        try await until { requester.web.title == "Meet" && !requester.web.isLoading }
        return (home, shown, browser, source, requester)
    }

    /// Pictures of the window with a tab being shared, as the window server draws it, for a
    /// look at the bar and the yellow line. Beyond the displays, like everything here. Runs
    /// only when VANE_TAB_SHARE_SNAPSHOT_DIR names a folder.
    func testSharedTabSnapshots() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VANE_TAB_SHARE_SNAPSHOT_DIR"] else {
            throw XCTSkip("Set VANE_TAB_SHARE_SNAPSHOT_DIR to render the snapshots")
        }
        server.pages["/roadmap"] = """
            <title>Quarterly roadmap</title><style>:root { color-scheme: light dark } body { margin: 0; font: 16px -apple-system; background: Canvas }
            header { background: #3b6fe0; color: #fff; padding: 40px 56px; font-size: 30px; font-weight: 700 } section { padding: 32px 56px; display: grid; grid-template-columns: repeat(3, 1fr); gap: 20px }
            div { border-radius: 12px; padding: 22px; height: 110px; background: color-mix(in srgb, #3b6fe0 12%, Canvas) }</style>
            <header>Quarterly roadmap</header><section><div>Tab sharing</div><div>Sync</div><div>Reader</div><div>Passkeys</div><div>Profiles</div><div>Extensions</div></section>
            """
        let (home, _, browser, source, requester) = try await browserWindow("/roadmap")
        pick(source)
        _ = try await js(requester, "return await share(false);")
        let session = try XCTUnwrap(TabShares.shared.sessions.first)
        func snap(_ name: String) async throws {
            for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                for _ in 0..<20 { browser.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
                var shot: CVPixelBuffer?
                let whole = TabShareCapture(onFrame: { shot = $0.buffer }, onEnd: { _ in })
                whole.show(.init(window: CGWindowID(window.windowNumber), rect: CGRect(origin: .zero, size: window.frame.size),
                                 width: Int(window.frame.width) * 2, height: Int(window.frame.height) * 2, fps: 30, cursor: false))
                try await until { browser.needsDisplay = true; return shot != nil }
                whole.stop()
                let picture = CIImage(cvPixelBuffer: try XCTUnwrap(shot))
                let image = try XCTUnwrap(CIContext().createCGImage(picture, from: picture.extent))
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(mode).png"))
            }
        }
        try await snap("window-shared-tab")
        let sent = try await js(requester, """
            const v = document.getElementById('remote'), c = document.createElement('canvas'); c.width = v.videoWidth; c.height = v.videoHeight;
            c.getContext('2d').drawImage(v, 0, 0); return c.toDataURL('image/png').split(',')[1];
            """)
        try XCTUnwrap(Data(base64Encoded: sent ?? "")).write(to: URL(fileURLWithPath: "\(folder)/what-the-site-gets.png"))
        TabShares.shared.hide(session, on: source.id)
        try await snap("window-shared-tab-bar-hidden")
        let other = home.newBlankTab(focus: true, as: .today)
        tabs.append(other)
        other.navigate(to: try server.url("/blue"))
        home.palette = nil
        try await until { browser.layoutSubtreeIfNeeded(); return other.web.title == "Blue" && other.web.window === self.window }
        try await snap("window-other-tab")
    }

    /// The window's own parking: switching the window to another profile puts the shared page
    /// of the one left on a stage, where it keeps drawing, and leaves the rest of the profile
    /// hidden; back on that profile, the page is its card's again. The same for a window
    /// that is minimised or goes with ⌘H, as far as a test can say so. The real window's
    /// chrome lies over none of the page, so its frames are the window server's.
    func testAWindowThatStopsShowingTheTabPutsItOnAStage() async throws {
        let other = store()
        other.window = window
        defer { other.window = nil }
        let (home, shown, browser, source, requester) = try await browserWindow("/source")
        let url = try server.url("/source")
        pick(source)
        _ = try await js(requester, "return await share(false);")
        try await pictureChanges(requester)
        let capture = try XCTUnwrap(TabShareService.captures.values.first)
        let live = await noWindowServerPicture() == nil
        do { try await until { browser.layoutSubtreeIfNeeded(); return live ? capture.accepted > 30 : capture.snapshots > 2 } } catch { XCTFail(capture.picture); throw error }

        // The yellow line, the bar and the card's round corners are all beside the picture: of
        // a blue page, the far end sees blue and nothing else, to the last pixel.
        XCTAssertFalse((source.web.superview as? WebHost)?.corners.isEmpty ?? true)
        source.navigate(to: try server.url("/blue"))
        try await until { source.web.title == "Blue" }
        func onlyBlue(_ what: String) async throws {
            do { try await until { browser.layoutSubtreeIfNeeded(); return try await self.js(requester, "return String(notBlue());") == "0" } }
            catch { XCTFail("\(what): \(try await js(requester, "return String(notBlue());") ?? "?") pixels are not the page's; \(capture.picture)"); throw error }
            for _ in 0..<20 {
                // Beyond the displays AppKit does not lay the window out by itself.
                browser.layoutSubtreeIfNeeded()
                let stray = try await js(requester, "return String(notBlue());")
                XCTAssertEqual(stray, "0", "\(what): \(capture.picture)")
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await onlyBlue("On screen")
        // The command bar lies over the page: it is never in the picture, coming, there or going.
        let (snapshots, frames, pictures) = (capture.snapshots, capture.accepted, capture.pictures)
        home.palette = .newTab
        try await onlyBlue("Command bar open")
        // Snapshots carry the share meanwhile, at the pace a busy Mac takes them.
        do { try await until { browser.layoutSubtreeIfNeeded(); return capture.snapshots > snapshots } } catch { XCTFail(capture.picture); throw error }
        home.palette = nil
        try await onlyBlue("Command bar closed")
        source.navigate(to: url)
        try await until { browser.layoutSubtreeIfNeeded(); return source.web.url == url && !source.web.isLoading && (live ? capture.accepted > frames + 10 : capture.pictures > pictures + 2) }

        shown.store = other
        XCTAssertTrue(ShareStage.holds(source.web), "On its stage")
        XCTAssertTrue(source.web.isOutOfSight)
        try await pictureChanges(requester)
        shown.store = home
        XCTAssertTrue(source.web.window === window, "Its profile on show again, its card has it")
        XCTAssertFalse(source.web.isOutOfSight)
        try await pictureChanges(requester)

        NotificationCenter.default.post(name: NSApplication.willHideNotification, object: NSApp)
        XCTAssertTrue(ShareStage.holds(source.web), "Vane hidden, the share goes on")
        browser.layoutSubtreeIfNeeded()
        XCTAssertTrue(ShareStage.holds(source.web), "…and the hidden window does not take it back")
        try await pictureChanges(requester)
        NotificationCenter.default.post(name: NSApplication.willUnhideNotification, object: NSApp)
        XCTAssertTrue(source.web.window === window)
        try await pictureChanges(requester)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
    }

    /// The same tab shown by another window's card while its own profile is parked: that card
    /// takes the page off its stage, and it never goes back to the hidden one.
    func testACardOnScreenTakesTheSharedPageOffItsStage() async throws {
        let source = try await load("/source", inHost: false)
        let requester = try await load("/meet", inHost: false)
        let parked = NSView(frame: NSRect(x: 400, y: 0, width: 800, height: 400)), card = WebHost(nil), shown = WebHost(nil)
        card.frame = parked.bounds; shown.frame = parked.frame
        parked.addSubview(card)
        window.contentView!.addSubview(parked)
        card.show(source.web)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        parked.isHidden = true
        // Nothing said so: the share notices for itself.
        try await until { ShareStage.holds(source.web) }
        XCTAssertNil(card.web)
        card.show(source.web)
        XCTAssertTrue(ShareStage.holds(source.web), "A hidden card does not take it back")
        window.contentView!.addSubview(shown)
        shown.show(source.web)
        XCTAssertTrue(source.web.superview === shown)
        ShareStage.reconcile()
        XCTAssertTrue(source.web.superview === shown)
        try await pictureChanges(requester)
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.superview === shown)
        XCTAssertFalse(source.web.isHidden)
    }

    /// A shared Meet page behind another tab, popped out into the call window, is shown
    /// there, and goes back to a stage. The panel is never ordered in.
    func testACallWindowShowsAStagedSharedPage() async throws {
        let source = try await load("/source", inHost: true)
        let other = try await load("/blue", inHost: true)
        let requester = try await load("/meet", inHost: false)
        pick(source)
        _ = try await js(requester, "return await share(false);")
        host.show(other.web, keeping: tabs.compactMap(\.existingWeb))
        XCTAssertTrue(ShareStage.origin(of: source.web) === host)
        let panel = CallPopoutWindow(frame: NSRect(x: 0, y: 0, width: 420, height: 320), back: {}, dismiss: {})
        defer { panel.close() }
        panel.mount(source.web)
        XCTAssertTrue(source.web.window === panel)
        XCTAssertFalse(source.web.isOutOfSight)
        host.restoreCallPage(source.web)
        XCTAssertTrue(ShareStage.holds(source.web), "Behind the tab on screen again, and still drawing")
        TabShares.stop(try XCTUnwrap(TabShares.shared.sessions.first))
        XCTAssertTrue(source.web.superview === host)
        XCTAssertTrue(source.web.isHidden)
    }

    // MARK: - Helpers

    /// A WebKit SPI flag, as WebKit reports it.
    private func flag(_ web: WKWebView, _ name: String) -> Bool? {
        web.value(forKey: name) as? Bool
    }

    /// WebKit's page mute for audio (`_mediaMutedState`'s first bit).
    private func muted(_ web: WKWebView) -> Bool? {
        guard web.responds(to: NSSelectorFromString("_mediaMutedState")) else { return nil }
        return (web.value(forKey: "_mediaMutedState") as? UInt).map { $0 & 1 == 1 }
    }

    /// The level the far end hears, as the RMS of its analyser, for the fixtures' tones: the
    /// WAV's 0.49 sine is 0.035 at a tenth of full volume (as is the oscillator's 0.05) and 0.007 at 0.02; the AAC's 0.37
    /// is 0.026 at a tenth. Wide enough for a resampler and a busy Mac; narrow enough that a
    /// sound heard twice, or not after its volume, is out.
    static let tenth = 0.022...0.05, fiftieth = 0.0035...0.012, aacTenth = 0.015...0.04

    /// Heard, and at a level in `range` (its loudest reading over a second and a half, so a
    /// dropout or a late start does not count against it).
    private func heardAt(_ requester: Tab, _ range: ClosedRange<Double>, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await heard(requester, file: file, line: line)
        var last = 0.0
        do {
            try await until(file: file, line: line) {
                last = Double(try await self.js(requester, "return String(await loudest(1500));") ?? "") ?? 0
                return range.contains(last)
            }
        } catch {
            print("TabShare level \(last), wanted \(range)")
            throw error
        }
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

    /// Heard in at least four of five windows of 350 ms in a row: each longer than the most
    /// the receiving mixer ever holds back (a quarter second), so the sound kept coming. A
    /// niced test process on a loaded Mac (load 14 measured) can miss one window; a stall
    /// misses them all, and a busy Mac's worse dropout costs a retry.
    private func heardSteadily(_ requester: Tab, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await until(file: file, line: line) { Int(try await self.js(requester, "return String(await loudWindows(5, 350));") ?? "") ?? 0 >= 4 }
        } catch {
            for tab in tabs where tab !== requester {
                let state = try? await tab.web.evaluateJavaScript("JSON.stringify(Array.from(document.querySelectorAll('audio')).filter(a => a.currentSrc).map(a => [a.id, a.currentTime.toFixed(2), a.paused, a.muted, a.volume, a.readyState, a.seeking, a.loop]))")
                print("TabShare steady diagnostics:", state ?? "none", "pcm:", TabShareService.pcmForTesting[tab.id] ?? -1,
                      "refused:", TabShareService.refusedForTesting[tab.id] ?? [:], "playing:", flag(tab.web, "_isPlayingAudio") as Any)
            }
            print("TabShare steady windows:", (try? await js(requester, "return String(await loudWindows(5, 350)) + ' ' + listening.state + ' ' + JSON.stringify(stream.getAudioTracks().map(t => [t.readyState, t.muted]));")) ?? "none",
                  TabShareService.captures.values.map(\.diagnostics))
            throw error
        }
    }

    /// Quiet over 600 ms: whatever was buffered has drained, and nothing new comes.
    private func quiet(_ requester: Tab, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await until(file: file, line: line) { try await self.js(requester, "return String(await loudest(600));").flatMap(Double.init) ?? 1 < 0.001 }
    }
}
