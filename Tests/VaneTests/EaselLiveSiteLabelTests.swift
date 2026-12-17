import AppKit
@preconcurrency import ScreenCaptureKit
import SwiftUI
import WebKit
import XCTest
@testable import vane
@testable import VaneEasel

/// A live card follows redirects (sign-in bounces), so it names the site it ended up on.
/// Set `VANE_EASEL_SNAPSHOTS=<dir>` to write the captured card for visual sign-off.
@MainActor final class EaselLiveSiteLabelTests: XCTestCase {
    func testElsewhereNamesOnlyAnotherSite() {
        let source = URL(string: "https://www.example.com/board")!
        XCTAssertNil(EaselLiveView.Delegate.elsewhere(source: source, now: URL(string: "https://example.com/next")!))
        XCTAssertNil(EaselLiveView.Delegate.elsewhere(source: source, now: nil))
        XCTAssertNil(EaselLiveView.Delegate.elsewhere(source: URL(string: "https://WWW.Example.com./")!, now: URL(string: "https://example.com/")!))
        XCTAssertEqual(EaselLiveView.Delegate.elsewhere(source: source, now: URL(string: "https://login.other.test/x")!),
                       "login.other.test")
        XCTAssertEqual(EaselLiveView.Delegate.elsewhere(source: source, now: URL(string: "https://exämple.com/")!),
                       "xn--exmple-cua.com", "look-alike names show in ASCII")
        XCTAssertEqual(EaselLiveView.Delegate.elsewhere(source: URL(string: "https://victim.github.io/")!,
                                                        now: URL(string: "https://attacker.github.io/")!), "attacker.github.io")
    }

    func testRedirectedLiveCardShowsTheSiteItIsOn() async throws {
        TestEnvironment.prepare()
        let server = try CompatibilityServer()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.pages["/signin"] = "<title>Sign in</title><body style='font:15px -apple-system;padding:16px'><h3>Sign in to continue</h3><input placeholder='Password'></body>"
        server.redirects["/board"] = try server.url("/signin", host: "localhost")
        var item = EaselItem(kind: .image)
        item.text = "Dashboard"; item.source = try server.url("/board").absoluteString
        item.x = 0; item.y = 0; item.width = 360; item.height = 260
        let card = EaselCard(item: item, selected: false, profileID: UUID(), live: true, zoom: 1, editRequest: nil,
                             toggleLive: {}, select: {}, edit: {}, annotate: {}, change: { _ in true },
                             textEditingChanged: { _ in })
        let host = NSHostingView(rootView: card.frame(width: 360, height: 260).padding(20).background(Color(white: 0.93)))
        let window = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 400, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.orderFrontRegardless()
        let deadline = ContinuousClock.now + .seconds(10)
        while !Self.showsLabel(host), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(Self.showsLabel(host), "page: \(String(describing: Self.web(in: host)?.url))")

        guard let folder = ProcessInfo.processInfo.environment["VANE_EASEL_SNAPSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(600))
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let target = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * window.backingScaleFactor)
        configuration.height = Int(window.frame.height * window.backingScaleFactor)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("easel-live-site-label.png"))
    }

    private static func web(in view: NSView) -> WKWebView? {
        (view as? WKWebView) ?? view.subviews.lazy.compactMap { web(in: $0) }.first
    }
    /// The amber label is the only warm-coloured thing on the card (the page lives in a web view
    /// that cacheDisplay leaves out).
    private static func showsLabel(_ view: NSView) -> Bool {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return stride(from: 0, to: bitmap.pixelsHigh, by: 2).contains { y in
            stride(from: 0, to: bitmap.pixelsWide, by: 2).contains { x in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.redComponent - c.blueComponent > 0.35 && c.redComponent > 0.4
            }
        }
    }
}
