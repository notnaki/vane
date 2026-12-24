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

    func testAFileNameIsASearch() {
        for text in ["node.js", "three.js", "notes.TXT", "main.swift", "asp.net core.pdf"] {
            XCTAssertFalse(AddressText.looksLikeHost(text), text)
        }
        for text in ["node.js:8080", "wiki.html/start", "vane.app", "get.zip", "readme.md", "wiki.corp", "printer.local"] {
            XCTAssertTrue(AddressText.looksLikeHost(text), text)
        }
    }
}
