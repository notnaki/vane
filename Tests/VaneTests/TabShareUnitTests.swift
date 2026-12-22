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
        context.evaluateScript("""
            const window = {}, apply = Reflect.apply, later = () => 0, replace = () => {}, keep = (l, v) => l.push(v);
            const Media = function () {}, WR = WeakRef, drm = new WeakSet(), pageOwned = new WeakSet(), feedOwners = new WeakSet();
            let armed = false, drmFrame = false;
            \(TabShareScripts.mediaSource)
            \(TabShareWebM.muxer)
            """)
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
