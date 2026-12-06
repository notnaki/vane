import XCTest
@testable import vane

final class ReadingQueueLibraryTests: XCTestCase {
    func testSearchesSavedBodyAndFiltersExplicitReadState() {
        var article = makeReadingArticle(text: "A buried nebula appears here")
        article.isRead = true
        let unrelated = makeReadingArticle(text: "A different text")
        XCTAssertEqual(ReadingQueueSearch.results(articles: [article, unrelated], query: "nebula", filter: .read).map(\.id), [article.id])
        XCTAssertTrue(ReadingQueueSearch.results(articles: [article], query: "nebula", filter: .unread).isEmpty)
        XCTAssertFalse(LibrarySection.readingQueue.available(private: true))
        XCTAssertEqual(Command(rawValue: "saveForOffline")?.title, "Save for Offline")
        XCTAssertEqual(Command(rawValue: "readingQueue")?.title, "Reading Queue")
    }
}
