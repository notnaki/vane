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
