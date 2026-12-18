import XCTest
@testable import vane

/// The command bar's places keep only their best 24 over pre-folded fields. That must be
/// exactly the full stable ranking's first 24, ties and all.
final class PaletteTopPagesTests: XCTestCase {
    func testToolbarEditorTracksFieldInsteadOfSearchPreferences() {
        var sizing = PaletteSizing(window: CGSize(width: 1200, height: 800), rowCount: 0,
                                   toolbar: CGRect(x: 280, y: 4, width: 800, height: 36))
        XCTAssertEqual(sizing.width, 800)
        XCTAssertEqual(sizing.fieldLeft, 280)
        sizing.rowCount = 24
        XCTAssertEqual(sizing.top, 4)
        sizing.toolbar = CGRect(x: 990, y: 420, width: 180, height: 36)
        XCTAssertLessThanOrEqual(sizing.fieldLeft + sizing.width, 1200)
        XCTAssertLessThanOrEqual(sizing.top + sizing.height, 800)
        sizing.toolbar = nil
        XCTAssertGreaterThan(sizing.top, 4)
    }

    func testFrequentlyVisitedDependsOnItsOwnOptInAndAddressMode() {
        for mode in [PaletteMode.address, .newTab] {
            XCTAssertTrue(mode.offersFrequentlyVisited(optedIn: true, isPrivate: false, isLittle: false))
            XCTAssertFalse(mode.offersFrequentlyVisited(optedIn: false, isPrivate: false, isLittle: false))
            XCTAssertFalse(mode.offersFrequentlyVisited(optedIn: true, isPrivate: true, isLittle: false))
            XCTAssertFalse(mode.offersFrequentlyVisited(optedIn: true, isPrivate: false, isLittle: true))
        }
        for mode in [PaletteMode.all, .tabs] {
            XCTAssertFalse(mode.offersFrequentlyVisited(optedIn: true, isPrivate: false, isLittle: false))
        }
    }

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
