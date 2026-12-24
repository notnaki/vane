import AppKit
import JavaScriptCore
import WebKit
import XCTest
@testable import vane
@testable import VaneMedia

/// The parts of tab sharing that need no page: what native accepts from a page, the
/// Permissions Policy reading, and the receiving mixer's bounds.
@MainActor final class TabShareUnitTests: XCTestCase {
    func testSamplesAndTokensAreCheckedStrictly() {
        XCTAssertEqual(TabShareService.validBase64("AAAA", limit: 64), "AAAA")
        XCTAssertEqual(TabShareService.validBase64("AA==", limit: 64), "AA==")
        XCTAssertEqual(TabShareService.validBase64("AAA=", limit: 64), "AAA=")
        XCTAssertEqual(TabShareService.validBase64("", limit: 64), "")
        for bad in ["AAA", "AA=A", "A===", "=AAA", "AAAA ", "AA\u{0}A", "AA-_", "');x;('", "AA==AAAA"] {
            XCTAssertNil(TabShareService.validBase64(bad, limit: 64), bad)
        }
        XCTAssertEqual(TabShareService.validBase64("AAAAAA==", limit: 64), "AAAAAA==")
        XCTAssertNil(TabShareService.validBase64(String(repeating: "A", count: 68), limit: 64), "Over the limit")
        XCTAssertNil(TabShareService.validBase64(42, limit: 64))

        XCTAssertEqual(TabShareService.validToken("0123456789abcdef"), "0123456789abcdef")
        for bad in ["", "0123456789abcdef0", "ABCDEF", "abc-", "');x;('"] {
            XCTAssertNil(TabShareService.validToken(bad), bad)
        }
    }

    /// A capture handle is for the origins it names, `*` only by itself, and what the page's
    /// script would never send tells nothing.
    func testACaptureHandleIsForTheOriginsItNames() {
        func shown(_ body: [String: Any], to asker: String = "https://meet.example") -> [String: String]? {
            TabShareService.CaptureHandle(body, origin: "https://docs.example")?.shown(to: asker)
        }
        let named: [String: Any] = ["handle": "deck", "expose": true, "origins": ["https://meet.example"]]
        XCTAssertEqual(shown(named), ["handle": "deck", "origin": "https://docs.example"])
        for asker in ["https://meet.example:8443", "http://meet.example", "https://meet.example.evil", "*", ""] {
            XCTAssertNil(shown(named, to: asker), asker)
        }
        XCTAssertEqual(shown(["handle": "deck", "origins": ["*"]]), ["handle": "deck"])
        XCTAssertEqual(shown(["handle": "", "expose": true, "origins": ["*"]]), ["handle": "", "origin": "https://docs.example"])
        let nothing: [[String: Any]] = [
            [:], ["handle": "deck"], ["handle": "deck", "origins": [String]()], ["handle": "", "origins": ["*"]],
            ["handle": 5, "origins": ["*"]], ["handle": "deck", "origins": "*"], ["handle": "deck", "origins": ["*", 5] as [Any]],
            ["handle": "deck", "origins": ["*", "https://other.example"]],
            ["handle": String(repeating: "x", count: 1025), "origins": ["*"]],
            ["handle": "deck", "origins": [String(repeating: "x", count: 70_000), "https://meet.example"]],
        ]
        for body in nothing { XCTAssertNil(shown(body), "\(body.keys)") }
    }

    func testPermissionsPolicyIsReadAsChromeReadsIt() throws {
        let page = try XCTUnwrap(URL(string: "https://meet.example.com/call"))
        func allows(_ permissions: String? = nil, feature: String? = nil) -> Bool {
            var headers: [String: String] = [:]
            if let permissions { headers["Permissions-Policy"] = permissions }
            if let feature { headers["Feature-Policy"] = feature }
            let response = HTTPURLResponse(url: page, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            return TabShareService.displayCaptureAllowed(response, origin: page)
        }
        XCTAssertTrue(allows())
        XCTAssertTrue(allows("camera=()"))
        XCTAssertTrue(allows("display-capture=*"))
        XCTAssertTrue(allows("display-capture=self"), "A bare token")
        XCTAssertTrue(allows("display-capture=(self)"))
        XCTAssertTrue(allows("display-capture=(self);report-to=main"), "Parameters are not part of the list")
        XCTAssertTrue(allows("geolocation=(), display-capture=(self \"https://other.example\")"))
        XCTAssertTrue(allows("display-capture=(\"https://meet.example.com\")"), "The page's own origin, named")
        XCTAssertTrue(allows("display-capture=\"https://meet.example.com:443\""))
        XCTAssertFalse(allows("display-capture=()"))
        XCTAssertFalse(allows("display-capture=();report-to=main"))
        XCTAssertFalse(allows("display-capture=(\"https://other.example\")"))
        XCTAssertFalse(allows("display-capture=(\"http://meet.example.com\")"), "Another scheme is another origin")
        XCTAssertFalse(allows("display-capture=none"))
        XCTAssertTrue(allows(feature: "display-capture 'self'"))
        XCTAssertTrue(allows(feature: "camera 'none'; display-capture https://meet.example.com"))
        XCTAssertFalse(allows(feature: "display-capture 'none'"))
        XCTAssertTrue(TabShareService.displayCaptureAllowed(nil, origin: nil))
        // A structured-field dictionary: the last of a repeated key wins.
        XCTAssertTrue(allows("display-capture=(), display-capture=*"))
        XCTAssertFalse(allows("display-capture=*, display-capture=()"))
        // The response URL never has the fragment the committed URL may.
        XCTAssertEqual(TabShareService.withoutFragment(try XCTUnwrap(URL(string: "https://a.example/p?q=1#x"))),
                       URL(string: "https://a.example/p?q=1"))
    }

    /// The origins WebKit treats as potentially trustworthy, where its own picker would run.
    func testSecureOriginsMatchWebKits() {
        for (scheme, host) in [("https", "meet.example.com"), ("file", ""), ("http", "localhost"), ("http", "app.localhost"),
                               ("http", "127.0.0.1"), ("http", "127.12.0.9"), ("http", "::1"), ("http", "[::1]"), ("wss", "x.example")] {
            XCTAssertTrue(TabShareService.trustworthy(scheme: scheme, host: host), "\(scheme)://\(host)")
        }
        for (scheme, host) in [("http", "example.com"), ("http", "128.0.0.1"), ("http", "127.0.0"), ("http", "localhost.example"),
                               ("http", "127.0.0.256"), ("ftp", "localhost")] {
            XCTAssertFalse(TabShareService.trustworthy(scheme: scheme, host: host), "\(scheme)://\(host)")
        }
    }

    /// The MediaSource demuxers, on their own: a real fragmented MP4 (AAC) the way an MSE
    /// player appends it, in pieces that cut boxes in half, and a WebM (Opus) with laced and
    /// unlaced blocks under an unknown-size Segment and Cluster.
    func testMediaSourceDemuxersFindEveryAudioFrame() async throws {
        let media = try await TabShareMediaFixture.make()
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "?")") }
        context.evaluateScript(Self.prelude)
        let mp4 = context.evaluateScript("""
            (() => {
              const bytes = Uint8Array.fromBase64('\(media.stream.base64EncodedString())'), parser = new Mp4(), frames = [];
              // Appended in pieces of 777 bytes: boxes arrive cut in half.
              for (let i = 0; i < bytes.length; i += 777) parser.push(bytes.slice(i, i + 777), f => frames.push(f));
              const last = frames[frames.length - 1];
              return JSON.stringify({ codec: parser.track && parser.track.codec, rate: parser.track && parser.track.sampleRate,
                n: frames.length, first: frames[0].t, step: +(frames[1].t - frames[0].t).toFixed(6), end: +(last.t + last.d).toFixed(2),
                sizes: frames.every(f => f.data.length > 0 && f.data.length < 2000) });
            })()
            """)?.toString()
        // 187 × 1024 samples at 48 kHz, plus the encoder's 2112 priming samples: 190 frames
        // of 1024, to 4.053 s (the edit list hides the priming from the element, not the track).
        XCTAssertEqual(mp4, #"{"codec":"mp4a.40.2","rate":48000,"n":190,"first":0,"step":0.021333,"end":4.05,"sizes":true}"#)
        let webm = context.evaluateScript("""
            (() => {
              // 20 ms Opus packets (TOC 0xFC: CELT fullband 20 ms, one frame), stereo.
              const packets = []; for (let i = 0; i < 100; i++) packets.push({ t: i * 20000, data: new Uint8Array([0xFC, i & 255, 1, 2, 3]) });
              const head = new Uint8Array([79, 112, 117, 115, 72, 101, 97, 100, 1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0]);
              const bytes = vaneWebM(head, packets, 10), parser = new Webm(), frames = [];
              for (let i = 0; i < bytes.length; i += 333) parser.push(bytes.slice(i, i + 333), f => frames.push(f));
              return JSON.stringify({ codec: parser.track && parser.track.codec, n: frames.length, t50: +frames[50].t.toFixed(3),
                d: frames[3].d, second: frames[1].data[1], laced: frames[11].data[1] });
            })()
            """)?.toString()
        XCTAssertEqual(webm, #"{"codec":"opus","n":100,"t50":1,"d":0.02,"second":1,"laced":11}"#)
    }

    /// The tap's MediaSource and file halves, in a bare JavaScript context: no fetch, no
    /// Blob, no WebCodecs — only the parsers.
    private static let prelude = prelude(fakes: "const window = {}, Blob = function () {};")
    /// `fakes`: `window` and `Blob`, and whatever else of a page a test wants there.
    private static func prelude(fakes: String) -> String { """
        \(fakes)
        let time = 0;
        const apply = Reflect.apply, timers = [], later = f => { timers.push(f); }, replace = () => {}, keep = (l, v) => l.push(v);
        const Media = function () {}, WR = WeakRef, drm = new WeakSet(), pageOwned = new WeakSet(), feedOwners = new WeakSet();
        const clock = () => time, performance = {}, corsOf = () => null, location = { origin: 'https://example.com' };
        let armed = false, drmFrame = false;
        \(TabShareScripts.mediaSource)
        \(TabShareScripts.mediaFile)
        \(TabShareWebM.muxer)
        \(TabShareWebM.ogg)
        // A whole file through its demuxer, from `t` (by default its start), read the way the
        // feed reads it: range by range.
        const reader = bytes => ({ size: bytes.length, read: async (a, b) => bytes.slice(a, Math.min(b, bytes.length)) });
        async function frames(bytes, t, limit) {
          const d = await demuxer(reader(bytes)), out = [];
          if (!d) return null;
          let pos = d.locate(t || 0);
          d.reset(pos, t || 0);
          for (let k = 0; k < 10000 && out.length < (limit || Infinity); k++) {
            const [a, b] = d.range(pos);
            if (!(b > a)) break;
            const got = bytes.slice(a, Math.min(b, bytes.length));
            if (!got.length) break;
            d.push(got, a, f => out.push(f));
            pos = a + got.length;
          }
          return { d, out };
        }
        function summary(r) {
          if (!r) return null;
          const f = r.out, last = f[f.length - 1];
          let gaps = 0;
          for (let i = 1; i < f.length; i++) if (Math.abs(f[i].t - (f[i - 1].t + f[i - 1].d)) > 0.002) gaps++;
          return { codec: r.d.track.codec || 'pcm', rate: r.d.track.sampleRate, n: f.length, first: +f[0].t.toFixed(3),
                   end: +(last.t + last.d).toFixed(2), gaps };
        }
        """
    }

    /// A page with a network: `serve(range, init)` answers each fetch, with a `reply` or by
    /// throwing, as an unreachable server does. A WAV of `seconds`, and `play`, the feed's own
    /// reading of it as the element would play on.
    private static let network = """
        class Headers { constructor(o) { this.o = o; } get(n) { return n in this.o ? this.o[n] : null; } }
        class ReadableStreamDefaultReader { constructor(s) { this.s = s; } async read() { const value = this.s.next(); if (value) read += value.length; return { done: !value, value }; } async cancel() { cancelled++; } }
        class ReadableStream { constructor(next) { this.next = next; } getReader() { return new ReadableStreamDefaultReader(this); } }
        class Response { constructor(s, h, b) { this.s = s; this.h = new Headers(h); this.b = b; } get status() { return this.s; } get headers() { return this.h; }
          get body() { let at = 0; return new ReadableStream(() => { const c = this.b(at, at + 65536); at += c.length; return c.length ? c : null; }); }
          async arrayBuffer() { const c = this.b(0, Infinity); read += c.length; return c.buffer; } }
        class AbortController { constructor() { this.g = { aborted: false }; } get signal() { return this.g; } abort() { this.g.aborted = true; } }
        class URL { constructor(s) { this.protocol = /^[a-z]+:/.exec(s)[0]; this.origin = /^[a-z]+:\\/\\/[^/]+/.exec(s); this.origin = this.origin && this.origin[0]; } }
        class Blob { constructor(size, type) { this.n = size; this.t = type; } get size() { return this.n; } get type() { return this.t; } slice() {} arrayBuffer() {} }
        var read = 0, cancelled = 0, asked = [], serve = null;
        const window = { Headers, ReadableStream, ReadableStreamDefaultReader, Response, AbortController,
          fetch: async (url, init) => { const m = /bytes=(\\d+)-(\\d+)/.exec(init.headers ? init.headers.Range : ''); asked.push(m ? +m[1] : 'whole'); return serve(m && [+m[1], +m[2] + 1], init); } };
        function wav(seconds) {
          const n = seconds * 48000 * 4, b = new Uint8Array(44), v = new DataView(b.buffer);
          'RIFF'.split('').forEach((c, i) => b[i] = c.charCodeAt(0)); 'WAVEfmt '.split('').forEach((c, i) => b[8 + i] = c.charCodeAt(0));
          v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 2, true); v.setUint32(24, 48000, true); v.setUint32(28, 192000, true);
          v.setUint16(32, 4, true); v.setUint16(34, 16, true); 'data'.split('').forEach((c, i) => b[36 + i] = c.charCodeAt(0)); v.setUint32(40, n, true);
          // Made as it is read: a long file costs the test nothing.
          return { size: 44 + n, bytes: (a, b2) => { const out = new Uint8Array(Math.max(0, Math.min(44 + n, b2) - a)); for (let i = a; i < 44 && i - a < out.length; i++) out[i - a] = b[i]; return out; } };
        }
        const ranged = (f, r) => new Response(206, { 'content-range': `bytes ${r[0]}-${r[1] - 1}/${f.size}` }, (a, b) => f.bytes(r[0] + a, Math.min(r[1], r[0] + b)));
        const whole = (f, headers) => new Response(200, headers || {}, (a, b) => f.bytes(a, b));
        const settle = async () => { for (let i = 0; i < 400; i++) await null; };
        """
    private static let playing = """
        const element = (src, more) => Object.assign({ currentSrc: src, src, currentTime: 0, networkState: 1, getAttribute: () => null }, more);
        async function play(el, seconds) {
          for (let s = 0; s < seconds; s += 0.5) { const F = fileFor(el); if (F) fill(F, el.currentTime); await settle(); time += 500; el.currentTime += 0.5; }
          const F = fileFor(el); return !!F && covered(F.frames, el.currentTime - 0.5) >= 0;
        }
        """

    /// Runs `body` of an async function in that page, and gives back what it returns.
    private func inPage(_ body: String) async throws -> String {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "?")") }
        context.evaluateScript(Self.prelude(fakes: Self.network))
        context.evaluateScript(Self.playing)
        context.evaluateScript("armed = true; var answer = null; (async () => { \(body) })().then(a => answer = JSON.stringify(a), e => answer = 'threw ' + e);")
        try await compatibilityWait { context.evaluateScript("answer !== null")?.toBool() == true }
        return context.evaluateScript("answer")?.toString() ?? "nil"
    }

    /// The network failing for a while does not silence a file that has been read; a file that
    /// never could be is asked for once.
    func testAFileIsHeardAgainAfterTheNetworkFails() async throws {
        let back = try await inPage("""
            const f = wav(600); let down = false;
            serve = r => { if (down) throw new TypeError('Load failed'); return ranged(f, r); };
            const el = element('https://example.com/a.wav'), before = await play(el, 10);
            // Longer than what is read ahead, several tries over.
            down = true; const at = asked.length, during = await play(el, 20), tries = asked.length - at;
            down = false; const after = await play(el, 31);
            return [before, during, tries > 2 && tries < 12, after, asked.includes('whole')];
            """)
        XCTAssertEqual(back, "[true,false,true,true,false]")
        let refused = try await inPage("""
            serve = () => { throw new TypeError('Load failed'); };
            const heard = await play(element('https://other.example/a.wav'), 20);
            const again = await play(element('https://other.example/a.wav'), 20);
            return [heard, again, asked];
            """)
        XCTAssertEqual(refused, #"[false,false,[0,"whole"]]"#, "Once with a range, once without")
    }

    /// A big file is read by ranges whatever happens once; without ranges it is not read at all
    /// past 32 MB, and a smaller one is read once.
    func testABigFileIsNeverReadThroughAgainAndAgain() async throws {
        let hiccup = try await inPage("""
            const f = wav(600); let n = 0;
            serve = r => { n++; if (n === 4) throw new TypeError('Load failed'); if (n === 6 || !r) return whole(f); return ranged(f, r); };
            const heard = await play(element('https://example.com/big.wav'), 40);
            return [f.size > 100e6, heard, asked.includes('whole'), read < 12e6];
            """)
        XCTAssertEqual(hiccup, "[true,true,false,true]")
        let sized = try await inPage("""
            const f = wav(600); serve = () => whole(f, { 'content-length': String(f.size) });
            const heard = await play(element('https://example.com/big.wav'), 20);
            return [heard, read, asked.length, cancelled];
            """)
        XCTAssertEqual(sized, "[false,0,1,1]")
        let unsized = try await inPage("""
            const f = wav(20); serve = () => whole(f);
            const heard = await play(element('https://example.com/small.wav'), 10);
            return [heard, read === f.size, asked.length];
            """)
        XCTAssertEqual(unsized, "[true,true,1]")
    }

    /// What is muted, silent or endless is not read and holds no slot; heard again, it is. The
    /// end of the share stops what is being read, for good.
    func testOnlyAnElementThatIsHeardIsRead() async throws {
        let result = try await inPage("""
            const f = wav(600), signals = []; serve = (r, init) => { signals.push(init.signal); return ranged(f, r); };
            const el = Object.assign(new Media(), element('https://example.com/a.wav'),
              { paused: false, ended: false, readyState: 4, playbackRate: 1, volume: 1, muted: true, duration: 600 });
            const feed = async more => { Object.assign(el, more); const f0 = { el, ms: new WR(fileFor(el)), n: 3, live: true, pcm: [], to: null, media: 0, wall: 0, restart: true };
              const at = asked.length; const on = step(f0); if (!on) rest(f0); await settle(); return [on, asked.length > at, f0.n]; };
            const muted = await feed({}), silent = await feed({ muted: false, volume: 0 }), radio = await feed({ volume: 1, duration: Infinity });
            const heard = await feed({ duration: 600 });
            const F = files.get(el), live = signals.some(s => s.aborted);
            unfeed({ el, ms: new WR(F), pcm: [], decoder: null });
            return [muted, silent, radio, heard, live, signals.every(s => s.aborted), files.has(el), F.frames.length];
            """)
        XCTAssertEqual(result, "[[false,false,-1],[false,false,-1],[false,false,-1],[true,true,3],false,true,false,0]")
    }

    /// A Blob is held for ten seconds by its media type, then only by the element it is the
    /// source of, and by nothing of Vane's once that has moved on.
    func testBlobsAreLetGoOf() async throws {
        let result = try await inPage("""
            const held = () => Array.from(blobs.values()).map(b => !!b.strong);
            noteBlob('blob:a', new Blob(9, 'audio/webm')); noteBlob('blob:b', new Blob(9, 'application/octet-stream')); noteBlob('blob:c', new Blob(9, ''));
            time = 6000; noteBlob('blob:d', new Blob(9, 'video/mp4'));
            const first = held(), el = element('blob:a'); hold(el);
            time = 10000; const due = timers.shift()(); const then = held();
            time = 16000; timers.shift()(); const last = held(), playing = heldBlob.has(el);
            // Its source taken away: nothing is loaded, and `currentSrc` still says what was.
            el.src = ''; el.networkState = 0; hold(el);
            return [first, then, last, playing, heldBlob.has(el), timers.length];
            """)
        XCTAssertEqual(result, "[[true,false,false,true],[false,false,false,true],[false,false,false,false],true,false,0]")
    }

    /// The window's picture is not taken as the page's while Vane draws in the web view itself.
    /// The window is never ordered in.
    func testWhatVaneDrawsInAPageIsNotTakenAsThePage() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = WKWebView(frame: NSRect(x: 50, y: 0, width: 350, height: 300))
        window.contentView?.wantsLayer = true
        window.contentView?.addSubview(page)
        let whole = CGRect(x: 50, y: 0, width: 350, height: 300)
        XCTAssertEqual(SharedPageView.rect(of: page), whole)
        let arrow = try XCTUnwrap(SwipeArrow.on(page) ?? SwipeArrow.attach(to: page))
        XCTAssertEqual(SharedPageView.rect(of: page), whole, "The arrow at rest draws nothing")
        arrow.disc.frame.origin = .zero
        arrow.disc.isHidden = false
        // AppKit puts the layers of a window that is never shown together only when asked.
        window.displayIfNeeded()
        XCTAssertNotNil(page.layer?.superlayer)
        XCTAssertNotNil(arrow.disc.layer?.superlayer)
        XCTAssertNil(SharedPageView.rect(of: page), "The swipe's arrow")
        arrow.disc.isHidden = true
        XCTAssertEqual(SharedPageView.rect(of: page), whole)
        XCTAssertFalse(window.isVisible)
    }

    /// Every picture is out of the asking page's decoder before the next one is sent: a still page
    /// has no next one to push it out. (WebKit held 14 at this size, one a second.) In a web view
    /// with no window.
    func testADecoderHoldsNoPictureBack() async throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        web.loadHTMLString("<title>Decoder</title>", baseURL: URL(string: "https://decoder.invalid/"))
        try await compatibilityWait { !web.isLoading }
        _ = try await web.callAsyncJavaScript("""
            const bytes = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
            let out = null, trouble = '';
            const decoder = new VideoDecoder({ output: f => out(f), error: e => { trouble = String(e); } });
            window.show = async c => {
              const came = new Promise(r => { out = r; });
              if (c.x) decoder.configure({ codec: c.c, description: bytes(c.x), optimizeForLatency: true, codedWidth: c.w, codedHeight: c.h });
              decoder.decode(new EncodedVideoChunk({ type: c.k ? 'key' : 'delta', timestamp: c.t, data: bytes(c.d) }));
              const f = await Promise.race([came, new Promise(r => setTimeout(r, 5000))]);
              if (!f) return 'held ' + trouble;
              const g = Object.assign(document.createElement('canvas'), { width: 8, height: 8 }).getContext('2d');
              g.drawImage(f, 0, 0, 8, 8);
              const [r,, b] = g.getImageData(4, 4, 1, 1).data, shown = r > 180 && b < 80 ? 'red' : b > 180 && r < 80 ? 'blue' : r + ' ' + b;
              const all = [shown, f.timestamp, f.displayWidth, f.displayHeight].join(' '); f.close(); return all;
            };
            return 1;
            """, contentWorld: .page)
        func picture(_ width: Int, _ height: Int, red: Bool) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return try XCTUnwrap(context.makeImage())
        }
        var time: Int64 = 0
        // From one size to the next, as when the shared tab is resized.
        for (width, height) in [(800, 400), (760, 400), (1920, 1080)] {
            let encoder = TabShareService.Encoder(width: width, height: height, fps: 60)
            defer { encoder.invalidate() }
            for step in 0..<4 {
                time += 1_000_000
                let image = try picture(width, height, red: step % 2 == 0)
                let result = await withCheckedContinuation { done in
                    encoder.encode(.drawn(image, nil), timestamp: time, keyFrame: step == 0) { done.resume(returning: $0) }
                }
                guard case .chunk(let chunk) = result else { return XCTFail("\(result)") }
                let shown = try await web.callAsyncJavaScript("return await show(c);", arguments: ["c": chunk], contentWorld: .page) as? String
                XCTAssertEqual(shown, "\(step % 2 == 0 ? "red" : "blue") \(time) \(width) \(height)", "\(width)x\(height), picture \(step)")
            }
        }
    }

    /// The decoder's record is changed only where it says how far frames come out of order; one
    /// that cannot be read is passed on as it came.
    func testTheDecodersRecordIsRewrittenOnlyWhenItReads() throws {
        func bytes(_ hex: String) -> Data {
            let digits = Array(hex)
            return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
        }
        // VideoToolbox's hardware encoder with and without colours, its software one, and Baseline.
        for hex in ["0164001fffe1000f2764001fac5680c833a6a02020204001000428ee3cb0fdf8f800",
                    "0164001fffe1000a2764001fac5680c8339001000428ee3cb0fdf8f800",
                    "0164001fffe100142764001fac5230320cec05a8080809856bdef80801000428fe09cb",
                    "0142c01fffe100092742c01fab406419c801000428ce3c80"] {
            let record = bytes(hex), made = TabShareService.Encoder.prompt(record)
            XCTAssertNotEqual(made, record, hex)
            XCTAssertEqual(TabShareService.Encoder.prompt(made), made, "Said once, it stays")
            XCTAssertEqual(made.prefix(6), record.prefix(6))
            let pps = 8 + Int(record[7])
            XCTAssertEqual(made.suffix(record.count - pps), record.suffix(record.count - pps), "What follows the SPS")
            for length in 0..<record.count {
                let cut = record.prefix(length)
                if length < pps { XCTAssertEqual(TabShareService.Encoder.prompt(cut), cut) }
                // Any bytes at all: no answer is wrong but a crash.
                var noise = record
                noise[length] = ~noise[length]
                _ = TabShareService.Encoder.prompt(noise)
                noise.replaceSubrange(min(length, 8)..., with: Data(count: record.count - min(length, 8)))
                _ = TabShareService.Encoder.prompt(noise)
            }
        }
    }

    /// The find bar and its kind start below the sharing bar's strip, wherever that is.
    func testFloatingControlsClearTheSharingBar() {
        let profile = UUID()
        let source = Tab(profileID: profile), requester = Tab(profileID: profile), stranger = Tab(profileID: UUID())
        XCTAssertEqual(BelowTabShareBar.clearance(over: [source]), 0)
        let session = TabShares.Session(source: source, requester: requester, site: "meet.google.com", audio: false)
        TabShares.shared.add(session)
        defer { TabShares.shared.remove(session) }
        XCTAssertEqual(BelowTabShareBar.clearance(over: [requester]), Look.rowHeight)
        XCTAssertEqual(BelowTabShareBar.clearance(over: [stranger]), 0)
        XCTAssertEqual(BelowTabShareBar.clearance(over: [requester, source]), Look.rowHeight + TabShareOutline.width)
        requester.developer = true
        XCTAssertEqual(BelowTabShareBar.clearance(over: [requester]), 2 * Look.rowHeight)
        TabShares.shared.hide(session, on: source.id)
        XCTAssertEqual(BelowTabShareBar.clearance(over: [source]), 0)
    }

    /// Media files, read the way the share reads an element's file: M4A (sample tables, an
    /// edit list), fragmented MP4, ADTS AAC, MP3 (with an ID3 tag and a Xing frame), WAV,
    /// WebM and Ogg Opus (packets across pages) — every frame, timed, and found again from
    /// the middle.
    func testMediaFileDemuxersFindEveryFrameAndSeek() async throws {
        let media = try await TabShareMediaFixture.make()
        let file = try await TabShareMediaFixture.file()
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "?")") }
        context.evaluateScript(Self.prelude)
        context.evaluateScript("""
            var results = {};
            const m4aBytes = Uint8Array.fromBase64('\(file.m4a.base64EncodedString())');
            const adtsBytes = Uint8Array.fromBase64('\(file.adts.base64EncodedString())');
            const fmp4Bytes = Uint8Array.fromBase64('\(media.stream.base64EncodedString())');
            // MP3: an ID3 tag, a Xing frame, then 200 silent MPEG-1 Layer III frames at 128 kbps,
            // 44.1 kHz (417 bytes, one in three padded to 418, as an encoder pads).
            const mp3Bytes = (() => {
              const out = [73, 68, 51, 4, 0, 0, 0, 0, 0, 90]; for (let i = 0; i < 90; i++) out.push(0);
              const frame = pad => { const f = new Array(417 + pad).fill(0); f[0] = 0xFF; f[1] = 0xFB; f[2] = 0x90 | (pad << 1); f[3] = 0x00; return f; };
              const xing = frame(0); 'Xing'.split('').forEach((c, i) => xing[36 + i] = c.charCodeAt(0)); xing[43] = 1; xing[47] = 200;
              out.push(...xing);
              for (let i = 0; i < 200; i++) out.push(...frame(i % 3 === 2 ? 1 : 0));
              return new Uint8Array(out);
            })();
            // WAV: two seconds of 16-bit stereo at 48 kHz.
            const wavBytes = (() => {
              const n = 96000, b = new Uint8Array(44 + n * 4), v = new DataView(b.buffer);
              'RIFF'.split('').forEach((c, i) => b[i] = c.charCodeAt(0)); v.setUint32(4, 36 + n * 4, true);
              'WAVEfmt '.split('').forEach((c, i) => b[8 + i] = c.charCodeAt(0)); v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 2, true);
              v.setUint32(24, 48000, true); v.setUint32(28, 192000, true); v.setUint16(32, 4, true); v.setUint16(34, 16, true);
              'data'.split('').forEach((c, i) => b[36 + i] = c.charCodeAt(0)); v.setUint32(40, n * 4, true);
              for (let i = 0; i < n; i++) { v.setInt16(44 + 4 * i, 1000, true); v.setInt16(46 + 4 * i, -1000, true); }
              return b;
            })();
            const head = new Uint8Array([79, 112, 117, 115, 72, 101, 97, 100, 1, 2, 56, 1, 128, 187, 0, 0, 0, 0, 0]);
            const packets = []; for (let i = 0; i < 100; i++) { const p = new Uint8Array(i % 10 === 4 ? 600 : 40); p[0] = 0xFC; p[1] = i; packets.push({ t: i * 20000, data: p }); }
            const webmBytes = vaneWebM(head, packets, 10), oggBytes = vaneOgg(head, packets, 7);
            (async () => {
              for (const [name, bytes] of [['m4a', m4aBytes], ['fmp4', fmp4Bytes], ['adts', adtsBytes], ['mp3', mp3Bytes], ['wav', wavBytes], ['webm', webmBytes], ['ogg', oggBytes]]) {
                try {
                  const all = await frames(bytes);
                  const s = summary(all);
                  // From the middle: the first frame read covers 1.5 s, or starts just before it.
                  const mid = await frames(bytes, 1.5, 3);
                  s.seek = mid && mid.out.length ? +mid.out[0].t.toFixed(2) : null;
                  if (name === 'ogg' || name === 'webm') s.data = [all.out[4].data.length, all.out[4].data[1], all.out[50].data[1]];
                  if (name === 'wav') s.pcm = Array.from(pcmOf(all.out[0]).l.slice(0, 1)).concat(Array.from(pcmOf(all.out[0]).r.slice(0, 1))).map(x => +x.toFixed(4));
                  results[name] = s;
                } catch (e) { results[name] = 'threw ' + e; }
              }
            })();
            """)
        try await compatibilityWait { context.evaluateScript("Object.keys(results).length")?.toInt32() == 7 }
        func result(_ name: String) -> String { context.evaluateScript("JSON.stringify(results.\(name))")?.toString() ?? "nil" }
        print("TabShare demux results:", ["m4a", "fmp4", "adts", "mp3", "wav", "webm", "ogg"].map { "\($0) \(result($0))" })
        // 190 frames of 1024 at 48 kHz (the encoder's priming included), no gaps; from the
        // middle, the sample tables find the frame at 1.5 s. A fragmented file read afresh
        // knows no fragment yet, so it reads from its first.
        XCTAssertEqual(result("m4a"), #"{"codec":"mp4a.40.2","rate":48000,"n":190,"first":0,"end":4.05,"gaps":0,"seek":1.49}"#)
        XCTAssertEqual(result("fmp4"), #"{"codec":"mp4a.40.2","rate":48000,"n":190,"first":0,"end":4.05,"gaps":0,"seek":0}"#)
        let adts = result("adts")
        XCTAssertTrue(adts.hasPrefix(#"{"codec":"mp4a.40.2","rate":48000,"n":190,"first":0,"end":4.05,"gaps":0,"#), adts)
        // MP3: the Xing frame is not sound; a seek lands on the bitrate's estimate.
        XCTAssertEqual(result("mp3"), #"{"codec":"mp3","rate":44100,"n":200,"first":0,"end":5.22,"gaps":0,"seek":1.51}"#)
        XCTAssertEqual(result("wav"), #"{"codec":"pcm","rate":48000,"n":24,"first":0,"end":2,"gaps":0,"seek":1.5,"pcm":[0.0305,-0.0305]}"#)
        XCTAssertEqual(result("webm"), #"{"codec":"opus","rate":48000,"n":100,"first":0,"end":2,"gaps":0,"seek":0,"data":[600,4,50]}"#)
        // Ogg: every page of this small file was seen in its first read, so a seek is exact.
        XCTAssertEqual(result("ogg"), #"{"codec":"opus","rate":48000,"n":100,"first":0,"end":2,"gaps":0,"seek":1.5,"data":[600,4,50]}"#)
    }

    /// What a page sends can never make the asking page's mixer allocate without bound:
    /// sixteen rings at most, each half a second of its sender's rate.
    func testTheMixerKeepsItsRingsBounded() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(TabShareScripts.mixer)
        let result = context.evaluateScript("""
            const mix = new VaneMix(48000);
            for (let src = 0; src < 100; src++) mix.push({ src, sr: 48000, data: new Int16Array(1920) });
            mix.push({ src: 1000, sr: 192000, data: new Int16Array(1920) });
            let largest = 0;
            for (const s of mix.rings.values()) largest = Math.max(largest, s.l.length);
            mix.push({ src: 0, sr: 192000, data: new Int16Array(1920) });
            JSON.stringify([mix.rings.size, largest, mix.rings.get(0).l.length]);
            """)
        XCTAssertEqual(result?.toString(), "[16,32768,131072]")
    }

    /// Past its budget, a frame's samples are refused before they are looked at, for the
    /// rest of that second.
    func testAFrameFloodingTheBridgeIsCutOff() {
        let frame = TabShareService.AudioFrame(key: "frame", token: "abc", document: nil, main: true, source: 1)
        var admitted = 0
        for _ in 0..<2000 where frame.admit(100) { admitted += 1 }
        XCTAssertEqual(admitted, TabShareService.graphsPerFrame * 60)
        let big = TabShareService.AudioFrame(key: "big", token: "abc", document: nil, main: true, source: 2)
        XCTAssertTrue(big.admit(3 << 20))
        XCTAssertFalse(big.admit(2 << 20), "Over four megabytes in a second")
    }
}
