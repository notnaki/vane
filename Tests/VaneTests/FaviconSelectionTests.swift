import AppKit
import XCTest
@testable import vane

@MainActor final class FaviconSelectionTests: XCTestCase {
    func testTouchRoleAndDimensionsChooseSharpArtworkWithoutSpecialFilename() {
        let urls = Favicons.declared([
            ["href": "https://icons.example/small.png", "rel": "icon", "sizes": "16x16"],
            ["href": "https://icons.example/brand.png", "rel": "apple-touch-icon", "sizes": "180x180"],
            ["href": "https://icons.example/touch.png", "rel": "apple-touch-icon", "sizes": "57x57"]
        ])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["brand.png", "touch.png", "small.png"])
    }

    func testGitHubStyleSVGTabIconWinsOverTouchTile() {
        let urls = Favicons.declared([
            ["href": "https://icons.example/favicon.png", "rel": "alternate icon", "type": "image/png"],
            ["href": "https://icons.example/favicon-dark.svg", "rel": "icon", "type": "image/svg+xml"],
            ["href": "https://icons.example/apple-touch-icon-180x180.png", "rel": "apple-touch-icon", "sizes": "180x180"]
        ])
        XCTAssertEqual(urls.first?.lastPathComponent, "favicon-dark.svg")
    }

    /// GitHub's light (#24292E) and dark (white) octocats both draw in the sidebar's ink,
    /// so a page swapping one for the other never changes the row's icon.
    func testGitHubStyleLightAndDarkMarksAreBothTemplates() throws {
        for fill in ["#24292E", "white"] {
            let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='32' height='32'><circle cx='16' cy='16' r='12' fill='\(fill)'/></svg>"
            let image = try XCTUnwrap(Favicons.image(from: Data(svg.utf8)), fill)
            XCTAssertTrue(image.isTemplate, fill)
        }
    }

    func testManageBacStylePreloadedTouchIconWinsOverLegacyICO() {
        let urls = Favicons.declared([
            ["href": "https://icons.example/old.ico", "rel": "icon"],
            ["href": "https://icons.example/apple-touch-icon-hash.png", "rel": "preload"]
        ])
        XCTAssertEqual(urls.first?.lastPathComponent, "apple-touch-icon-hash.png")
    }

    func testCialfoStyleJPEGMatteDoesNotReplaceTransparentFavicon() {
        let urls = Favicons.declared([
            ["href": "https://icons.example/crest.jpg", "rel": "apple-touch-icon"],
            ["href": "https://icons.example/transparent.ico", "rel": "icon"]
        ])
        XCTAssertEqual(urls.first?.lastPathComponent, "transparent.ico")
    }

    func testLargestRetinaIconWinsAndTiesKeepPageOrder() {
        let urls = Favicons.declared([
            ["href": "https://icons.example/favicon-16x16.png", "rel": "icon"],
            ["href": "https://icons.example/favicon-196x196.png", "rel": "icon"],
            ["href": "https://icons.example/a.png", "rel": "icon", "sizes": "32x32 96x96"],
            ["href": "https://icons.example/b.png", "rel": "icon", "sizes": "96x96"]
        ])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["favicon-196x196.png", "a.png", "b.png", "favicon-16x16.png"])
    }

    func testInvalidSchemesAndDuplicateDeclarationsAreIgnored() {
        let urls = Favicons.declared([
            ["href": "file:///tmp/private.png", "rel": "icon"],
            ["href": "https://icons.example/brand.png", "rel": "icon", "sizes": "invalid"],
            ["href": "https://icons.example/brand.png", "rel": "apple-touch-icon", "sizes": "180x180"]
        ])
        XCTAssertEqual(urls.map(\.absoluteString), ["https://icons.example/brand.png"])
    }

    func testIconsWrittenIntoThePageShareOneLimit() {
        let icon = "data:image/png;base64," + String(repeating: "A", count: LiveFavicon.maxHrefLength / 2)
        let urls = Favicons.declared((0..<32).map { ["href": icon + "\($0)", "rel": "icon"] })
        XCTAssertEqual(urls.count, 1)
    }

    /// `<link rel=icon href="data:image/svg+xml,<svg …>🎯</svg>">`, how many small sites give
    /// themselves an icon.
    func testAnIconWrittenIntoThePageIsDrawnWhole() async throws {
        let svg = "<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22>"
            + "<text y=%22.9em%22 font-size=%2290%22>%F0%9F%8E%AF</text></svg>"
        let urls = Favicons.declared([["href": "data:image/svg+xml," + svg, "rel": "icon"], ["href": "data:,", "rel": "icon"]])
        XCTAssertEqual(urls.count, 1)
        let data = await Favicons.fetch(try XCTUnwrap(urls.first), session: .shared)
        let image = try XCTUnwrap(Favicons.image(from: try XCTUnwrap(data)))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let middle = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 3, y: bitmap.pixelsHigh / 2))
        XCTAssertGreaterThan(middle.alphaComponent, 0.5, "Drawn above the top edge")
    }
}
