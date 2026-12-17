import AppKit
import WebKit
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

    private func redness(_ image: NSImage?) -> CGFloat? {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let color = NSBitmapImageRep(cgImage: cg).colorAt(x: cg.width / 2, y: cg.height / 2)?
                .usingColorSpace(.deviceRGB) else { return nil }
        return color.redComponent - color.blueComponent
    }

    /// A page that swaps its icon after load, as a chat site does for an unread badge,
    /// shows the new icon, and the old one again when it swaps back.
    func testTabFollowsPageChangingItsIcon() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let red = try png(.red), blue = try png(.blue)
        let tab = Tab(isPrivate: true, profileID: UUID())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.orderFront(nil)
        defer { tab.tearDown(); window.close() }

        tab.web.loadHTMLString("<html><head><title>Chat</title><link rel=icon href='\(red)'></head><body></body></html>",
                               baseURL: URL(string: "https://chat.example/")!)
        func wait(_ what: String, until done: () -> Bool) async throws {
            let deadline = Date.now.addingTimeInterval(10)
            while !done() {
                guard Date.now < deadline else { return XCTFail("timed out waiting for \(what)") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait("the page to load") { tab.web.title == "Chat" && !tab.web.isLoading && tab.currentURL != nil }

        let setIcon = "document.querySelector('link[rel=icon]').href = icon"
        _ = try await tab.web.callAsyncJavaScript(setIcon, arguments: ["icon": blue], contentWorld: .page)
        try await wait("the badge icon") { (redness(tab.favicon) ?? 0) < -0.5 }
        _ = try await tab.web.callAsyncJavaScript(setIcon, arguments: ["icon": red], contentWorld: .page)
        try await wait("the normal icon again") { (redness(tab.favicon) ?? 0) > 0.5 }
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
