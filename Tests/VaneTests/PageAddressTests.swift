import XCTest
import VaneCore
@testable import vane

/// `URL(page:)` against what WebKit itself makes of the same address (read off
/// `WKFrameInfo.request.url` for each of these).
@MainActor final class PageAddressTests: XCTestCase {
    func testOnlyTheOddCharactersAreEscaped() {
        for (typed, expected) in [
            ("https://e.com/p?f[s]=in%20progress", "https://e.com/p?f%5Bs%5D=in%20progress"),
            ("https://e.com/p#/a|b%20c", "https://e.com/p#/a%7Cb%20c"),
            ("https://e.com/ü%20[x]?q=%zz", "https://e.com/%C3%BC%20%5Bx%5D?q=%25zz"),
            ("https://e.com/a#b#c%20[d]", "https://e.com/a#b%23c%20%5Bd%5D"),
            ("https://münchen.de/a%20[b]", "https://xn--mnchen-3ya.de/a%20%5Bb%5D"),
            ("http://[::1]:80/a b", "http://[::1]:80/a%20b"),
            ("https://e.com/p?a=1%2B1", "https://e.com/p?a=1%2B1"),
        ] {
            XCTAssertEqual(URL(page: typed)?.absoluteString, expected)
            XCTAssertEqual(Search.url(for: typed)?.absoluteString, expected)
        }
    }

    func testAnEmailInASentenceIsASearch() {
        for text in ["who owns ada@example.com?", "contact: ada@example.com", "ada@example.com", "node.js / express"] {
            XCTAssertFalse(AddressText.looksLikeHost(text), text)
        }
        XCTAssertTrue(AddressText.looksLikeHost("ada:secret@example.com/a b"))
    }

    func testAnAddressWithoutASchemeCanWrapOverTwoLines() {
        XCTAssertEqual(Search.url(for: "example.com/long-\r\npath")?.absoluteString, "https://example.com/long-path")
        XCTAssertEqual(Search.address("example.com/long-\npath")?.absoluteString, "https://example.com/long-path")
    }

    func testASchemeNameBeforeASpaceIsAWord() {
        for text in ["about: me", "file: not found", "data: what is it", "tel: how it works"] {
            XCTAssertFalse(Search.isExplicitNavigation(text), text)
        }
        XCTAssertEqual(Search.url(for: "tel:+90 555")?.scheme, "tel")
        for text in ["mailto: ada@example.com", "tel: +90 555 123 4567", "sms: 5551234"] {
            XCTAssertTrue(Search.isExplicitNavigation(text), text)
        }
        XCTAssertEqual(Search.url(for: "about:blank")?.absoluteString, "about:blank")
    }

    func testATypedAddressForAnotherAppIsNotLoadedInATab() throws {
        for (text, taken) in [("https://example.com", false), ("about:blank", false), ("vane-test-nothing-opens-this://x", true)] {
            let url = try XCTUnwrap(Search.url(for: text))
            XCTAssertEqual(ExternalApps.openTyped(url, profileID: UUID(), isPrivate: false), taken, text)
        }
    }

    func testAnEncodedInternationalNameIsAnAddress() {
        XCTAssertTrue(AddressText.looksLikeHost("xn--e1afmkfd.xn--p1ai"))
        XCTAssertFalse(AddressText.looksLikeHost("release 6.x2"))
        XCTAssertFalse(AddressText.looksLikeHost("release-6.x2"))
    }

    func testAFileNameIsASearch() {
        for text in ["node.js", "three.js", "notes.TXT", "main.swift", "asp.net core.pdf"] {
            XCTAssertFalse(AddressText.looksLikeHost(text), text)
        }
        for text in ["node.js:8080", "wiki.html/start", "vane.app", "get.zip", "readme.md", "wiki.corp", "printer.local"] {
            XCTAssertTrue(AddressText.looksLikeHost(text), text)
        }
    }
}
