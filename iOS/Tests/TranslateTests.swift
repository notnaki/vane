import WebKit
import XCTest
@testable import Vane

/// The batching and language rules shared with the Mac's Translate Page.
final class TranslateTests: XCTestCase {
    func testBatchesAndLanguages() {
        XCTAssertEqual(PageTranslator.batches(0), [])
        XCTAssertEqual(PageTranslator.batches(120), [0..<50, 50..<100, 100..<120])
        XCTAssertEqual(PageTranslator.batches(3, size: 3), [0..<3])
        XCTAssertEqual(PageTranslator.languageSample(["ab", "cd"], limit: 4), "ab\nc")
        XCTAssertEqual(PageTranslator.sourceLanguage(lang: "en", sample: ["Le chat dort sur le tapis toute la journée."])?.languageCode, "fr")
        XCTAssertTrue(PageTranslator.sameLanguage(Locale.Language(identifier: "en-GB"), Locale.Language(identifier: "en-US")))
    }

    @MainActor func testReaderSaysEachTextOnce() async throws {
        let web = WKWebView()
        web.loadHTMLString("""
            <article><p>The longest paragraph of them all.</p><blockquote><p>Quote</p><p>More</p></blockquote>
            <ul><li><p>Item</p></li><li>Parent<ul><li><p>Child</p></li></ul></li>
            <li>Area codes<ul><li>A</li></ul></li><li>Folded<ul style="display:none"><li>F</li></ul></li></ul></article>
            """, baseURL: nil)
        for _ in 0..<400 where web.isLoading { try await Task.sleep(for: .milliseconds(25)) }
        let article = try await web.callAsyncJavaScript(Article.script, contentWorld: .world(name: "vane-reader")) as? [String: Any]
        let blocks = article?["blocks"] as? [[String: Any]] ?? []
        XCTAssertEqual(blocks.compactMap { $0["text"] as? String },
                       ["The longest paragraph of them all.", "Quote\n\nMore", "Item", "Parent", "Child", "Area codes", "A", "Folded", "F"])
    }

    /// BBC, The Verge and Wikipedia box each paragraph or section: Reader showed the longest box only.
    @MainActor func testReaderReadsAnArticleInPieces() async throws {
        let web = WKWebView()
        web.loadHTMLString("""
            <main><div><h2>One</h2><section><p>First part of it.</p></section><div>Advert</div>
            <section><p>Second part, the longest.</p></section><section><p>Third part of it.</p></section>
            <section style="display:none"><p>For another edition, and nobody sees it here.</p></section></div>
            <aside><p>Something else to read, which is longer than all of it put together, as they often are.</p></aside></main>
            """, baseURL: URL(string: "https://example.com/story"))
        for _ in 0..<400 where web.isLoading { try await Task.sleep(for: .milliseconds(25)) }
        let article = try await web.callAsyncJavaScript(Article.script, contentWorld: .world(name: "vane-reader")) as? [String: Any]
        let blocks = article?["blocks"] as? [[String: Any]] ?? []
        XCTAssertEqual(blocks.compactMap { $0["text"] as? String },
                       ["One", "First part of it.", "Second part, the longest.", "Third part of it."])
    }
}
