import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class OriginSurfaceSecurityTests: XCTestCase {
    override func setUp() async throws { TestEnvironment.prepare() }

    func testPeekIdentityShowsCurrentOriginPortAndSecurityAcrossNavigation() throws {
        let first = Peek.identity(url: URL(string: "https://source.invalid/path"), secureContent: true, trusted: true, failed: false)
        XCTAssertEqual(first.origin, "https://source.invalid")
        XCTAssertEqual(first.glyph, "lock")
        let redirected = Peek.identity(url: URL(string: "http://attacker.invalid:8080/login?next=source.invalid"), secureContent: true, trusted: true, failed: false)
        XCTAssertEqual(redirected.origin, "http://attacker.invalid:8080")
        XCTAssertEqual(redirected.glyph, "lock.slash")
        XCTAssertTrue(redirected.connection.contains("not encrypted"))
        XCTAssertEqual(redirected.fullURL, "http://attacker.invalid:8080/login?next=source.invalid")
        let accepted = Peek.identity(url: URL(string: "https://source.invalid/"), secureContent: true, trusted: false, failed: false)
        XCTAssertEqual(accepted.glyph, "exclamationmark.triangle")
        XCTAssertTrue(accepted.connection.contains("certificate problem"))
        let mixed = Peek.identity(url: URL(string: "https://source.invalid/"), secureContent: false, trusted: true, failed: false)
        XCTAssertTrue(mixed.connection.contains("part of this page"))
        let failed = Peek.identity(url: URL(string: "https://source.invalid/"), secureContent: true, trusted: true, failed: true)
        XCTAssertEqual(failed.glyph, "globe")
        XCTAssertEqual(failed.connection, "This page did not load")
    }

    func testPeekOriginCannotBeDisguisedByURLCredentialsOrPath() {
        let identity = Peek.identity(url: URL(string: "https://trusted.invalid@attacker.invalid/trusted.invalid"), secureContent: true, trusted: true, failed: false)
        XCTAssertEqual(identity.origin, "https://attacker.invalid")
    }

    func testPeekBlankCardWearsTheSourcePagesColourUnlessItWouldFlash() async throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        // Mounted, never shown: an unmounted WKWebView stalls its replies on CI.
        let window = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        defer { window.contentView = nil; window.close() }
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua)), light = try XCTUnwrap(NSAppearance(named: .aqua))
        web.underPageBackgroundColor = .red
        web.loadHTMLString("<body style='background:#0d1117'>x", baseURL: nil)
        let deadline = Date().addingTimeInterval(15)
        while WebHost.pageColour(of: web, in: dark).map({ abs($0.blueComponent - 23 / 255) < 0.01 }) != true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let colour = try XCTUnwrap(WebHost.pageColour(of: web, in: dark))
        XCTAssertEqual(colour.redComponent, 13 / 255, accuracy: 0.01)
        XCTAssertEqual(colour.blueComponent, 23 / 255, accuracy: 0.01)
        XCTAssertEqual(web.underPageBackgroundColor.usingColorSpace(.sRGB)?.redComponent, NSColor.red.usingColorSpace(.sRGB)?.redComponent)

        let host = WebHost(nil)
        host.wantsLayer = true
        host.blank = colour
        host.updateLayer()
        XCTAssertEqual(host.layer?.backgroundColor, colour.cgColor)

        XCTAssertNil(WebHost.pageColour(of: web, in: light), "a dark page in a light window keeps the usual ground")
    }
}
