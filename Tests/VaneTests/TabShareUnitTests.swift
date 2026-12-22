import Foundation
import JavaScriptCore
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
    private static let prelude = """
        const window = {}, apply = Reflect.apply, later = () => 0, replace = () => {}, keep = (l, v) => l.push(v);
        const Media = function () {}, WR = WeakRef, drm = new WeakSet(), pageOwned = new WeakSet(), feedOwners = new WeakSet();
        const Blob = function () {}, clock = () => 0, performance = {}, corsOf = () => null, location = { origin: 'https://example.com' };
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
