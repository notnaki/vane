import XCTest
@testable import vane

/// The command bar's places keep only their best 24 over pre-folded fields. That must be
/// exactly the full stable ranking's first 24, ties and all.
final class PaletteTopPagesTests: XCTestCase {
    func testTopPagesIsTheFullRankingsPrefix() {
        let words = ["Swift", "swift forums", "Café", "cafe racer", "GitHub", "git", "Docs", "my docs — docs",
                     "Ärger", "arg", "", "News", "s", "sw"]
        let items = (0..<300).map { i in
            (title: words[i % words.count] + (i % 3 == 0 ? "" : " \(i % 7)"),
             url: ["https://www.example.com/", "http://swift.org/\(i % 5)", "https://café.test/s", ""][i % 4])
        }
        for query in ["s", "sw", "swi", "cafe", "café", "doc", "g", "ar", "https://", "www.ex", "zzz", "7"] {
            for limit in [0, 1, 24, 500] {
                let full = Array(Palette.rankPages(query, Array(items.indices),
                                                   title: { items[$0].title }, url: { items[$0].url }).prefix(limit))
                let top = Palette.topPages(query, Array(items.indices), limit: limit,
                                           foldedTitle: { SearchMatch.fold(items[$0].title) },
                                           foldedURL: { SearchMatch.fold(items[$0].url) })
                XCTAssertEqual(top, full, "query \(query), limit \(limit)")
            }
        }
    }
}
