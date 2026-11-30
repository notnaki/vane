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
}
