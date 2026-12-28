import Foundation
import XCTest
@testable import vane

final class FileTitleTests: XCTestCase {
    func testPDFResponseFilenameWinsOverTheURLFilename() {
        XCTAssertEqual(Files.title(page: "", url: URL(string: "https://example.com/download.pdf"),
                                   suggestedFilename: "Research paper.pdf"), "Research paper.pdf")
    }

    func testMeaningfulTitleWinsOverThePDFResponseFilename() {
        XCTAssertEqual(Files.title(page: "Document title", url: URL(string: "https://example.com/download"),
                                   suggestedFilename: "Research paper.pdf"), "Document title")
    }

    func testCommittedPDFResponseResolvesAnEarlierRestoredTitle() {
        let url = URL(string: "https://example.com/download")!
        let update = Files.restoredTitle(cached: "earlier.pdf", placeholderURL: url,
                                         page: "", url: url, suggestedFilename: "replacement.pdf")
        XCTAssertEqual(update.title, "replacement.pdf")
        XCTAssertNil(update.placeholderURL)
    }

    func testUntitledRemoteDocumentUsesItsURLFilename() {
        XCTAssertEqual(Files.title(page: nil, url: URL(string: "https://example.com/report.pdf?token=private")), "report.pdf")
    }

    func testUntitledRemotePageUsesOnlyItsHost() {
        XCTAssertEqual(Files.title(page: "", url: URL(string: "https://example.com/download?token=private")), "example.com")
    }

    func testWhitespaceOnlyTitleUsesDocumentFallback() {
        XCTAssertEqual(Files.title(page: " \n ", url: URL(string: "https://example.com/report.pdf")), "report.pdf")
    }

    func testLocalFileAndBlankTabKeepTheirFallbacks() {
        XCTAssertEqual(Files.title(page: "", url: URL(fileURLWithPath: "/tmp/report.pdf")), "report.pdf")
        XCTAssertEqual(Files.title(page: nil, url: nil), "New Tab")
        XCTAssertEqual(Files.title(page: "", url: URL(string: "about:blank")), "New Tab")
    }

    func testSavePageAsOffersANameTheDiskTakes() {
        XCTAssertEqual(PageSaving.name(title: "News", host: "example.com", pdf: nil), "News.webarchive")
        XCTAssertEqual(PageSaving.name(title: "", host: "example.com", pdf: nil), "example.com.webarchive")
        XCTAssertEqual(PageSaving.name(title: "", host: nil, pdf: nil), "Page.webarchive")
        // A PDF is saved as itself, under the site's name for it.
        XCTAssertEqual(PageSaving.name(title: "Statement", host: "bank.example", pdf: "2026-11.pdf"), "2026-11.pdf")
        let long = PageSaving.name(title: String(repeating: "ş", count: 400), host: nil, pdf: nil)
        XCTAssertTrue(long.hasSuffix("ş.webarchive"))
        XCTAssertLessThanOrEqual(long.decomposedStringWithCanonicalMapping.utf16.count, 255)
    }
}
