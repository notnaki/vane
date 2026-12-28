import AppKit
import XCTest
@testable import vane

final class CleanLinkTests: XCTestCase {
    func testRemovesTrackingWhilePreservingPageParametersAndFragment() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/article?id=42&utm_source=newsletter&fbclid=click&q=swift#section"))
        XCTAssertEqual(CleanLink.string(for: url), "https://example.com/article?id=42&q=swift#section")
    }

    func testShareUsesTheSameCleanURLAsCopy() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a%2Fb?utm_medium=email&q=a%20b&q=c#section"))
        let shared = CleanLink.shareURL(for: url)
        XCTAssertEqual(shared.absoluteString, "https://example.com/a%2Fb?q=a%20b&q=c#section")
        XCTAssertEqual(shared.absoluteString, CleanLink.string(for: url))
    }

    func testTrackingNamesAreCaseInsensitiveAndPercentDecoded() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/?UTM_campaign=sale&%66bclid=click&gclid=one&gclid=two&msclkid=three&mc_cid=four&mc_eid=five"))
        XCTAssertEqual(CleanLink.string(for: url), "https://example.com/")
    }

    func testLeavesOutWhoANewsletterWasSentTo() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/post?mkt_tok=a&_hsenc=b&hsCtaTracking=c&vero_id=d&oly_enc_id=e&page=2"))
        XCTAssertEqual(CleanLink.string(for: url), "https://example.com/post?page=2")
    }

    func testPreservesRawEncodingOrderRepeatedAndEmptyValues() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a%2Fb?q=a+b&q=a%20b&flag&empty=&redirect=https%3A%2F%2Fother.test%2F%3Futm_source%3Dkeep&utm_medium=email#utm_source=keep"))
        XCTAssertEqual(CleanLink.string(for: url), "https://example.com/a%2Fb?q=a+b&q=a%20b&flag&empty=&redirect=https%3A%2F%2Fother.test%2F%3Futm_source%3Dkeep#utm_source=keep")
    }

    func testDoesNotGuessAtFunctionalParameters() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/?ref=book&source=search&feature=share&si=token&id=42&campaign=event"))
        XCTAssertEqual(CleanLink.string(for: url), url.absoluteString)
    }

    func testLeavesCleanAndNonWebURLsUnchanged() throws {
        for value in ["https://example.com/path#section", "https://example.com/?", "file:///tmp/page?utm_source=keep", "custom://host?fbclid=keep"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(CleanLink.string(for: url), value)
        }
    }
}
