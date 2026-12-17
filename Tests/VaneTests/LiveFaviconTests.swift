import AppKit
import XCTest
@testable import vane

@MainActor final class LiveFaviconTests: XCTestCase {
    private func png(_ color: NSColor) throws -> String {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        return "data:image/png;base64," + data.base64EncodedString()
    }

    func testOnlyImageDataAndWebIconsAreRead() async throws {
        let page = URL(string: "https://chat.example/")!
        let session = URLSession(configuration: .ephemeral)
        let text = await LiveFavicon.data(for: URL(string: "data:text/html,<b>x</b>")!, page: page, session: session)
        XCTAssertNil(text)
        let file = await LiveFavicon.data(for: URL(string: "file:///etc/hosts")!, page: page, session: session)
        XCTAssertNil(file)
        let local = await LiveFavicon.data(for: URL(string: "http://127.0.0.1/icon.png")!, page: page, session: session)
        XCTAssertNil(local)
        let image = await LiveFavicon.data(for: URL(string: try png(.red))!, page: page, session: session)
        XCTAssertNotNil(image)
    }
}
