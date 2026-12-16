import AppKit
import WebKit
import XCTest
@testable import vane

/// #1047: a two-finger swipe shows Arc's edge arrow and leaves the page where it is.
@MainActor final class SwipeArrowTests: XCTestCase {
    /// Records WebKit's private gesture calls under the selectors `Tab` implements.
    private final class GestureProbe: NSObject, WKNavigationDelegate {
        var began = 0
        var ended: [WKBackForwardListItem?] = []
        @objc(_webViewDidBeginNavigationGesture:)
        func didBegin(_ webView: WKWebView) { began += 1 }
        @objc(_webViewDidEndNavigationGesture:withNavigationToBackForwardListItem:)
        func didEnd(_ webView: WKWebView, item: WKBackForwardListItem?) { ended.append(item) }
    }

    private func layer(named prefix: String, in root: CALayer) -> CALayer? {
        if root.name?.hasPrefix(prefix) == true { return root }
        return (root.sublayers ?? []).lazy.compactMap { self.layer(named: prefix, in: $0) }.first
    }

    /// WebKit's swipe runs, navigates back, and never slides or hides the live page; its
    /// sliding snapshot lands in the arrow's hidden shield, where it is never seen.
    func testBackSwipeNavigatesWithoutMovingThePage() async throws {
        TestEnvironment.prepare(); _ = NSApplication.shared
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.pages["/a"] = "<body style='background:red'>A</body>"
        server.pages["/b"] = "<body style='background:blue'>B</body>"
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let web = WKWebView(frame: window.contentView!.bounds, configuration: WKWebViewConfiguration())
        web.allowsBackForwardNavigationGestures = true
        window.contentView!.addSubview(web)
        let probe = GestureProbe()
        web.navigationDelegate = probe
        let arrow = try XCTUnwrap(SwipeArrow.attach(to: web))
        XCTAssertNil(SwipeArrow.attach(to: web), "one arrow per web view")
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.close() }
        web.load(URLRequest(url: try server.url("/a")))
        try await compatibilityWait { !web.isLoading && web.url?.path == "/a" }
        web.load(URLRequest(url: try server.url("/b")))
        try await compatibilityWait { !web.isLoading && web.url?.path == "/b" && web.backForwardList.backItem != nil }

        web.perform(NSSelectorFromString("_beginBackSwipeForTesting"))
        try await compatibilityWait { self.layer(named: "Gesture Swipe Root Layer", in: web.layer!) != nil }
        let swipe = try XCTUnwrap(layer(named: "Gesture Swipe Root Layer", in: web.layer!), "WebKit began its swipe")
        XCTAssertTrue(swipe.superlayer === arrow.proxy.layer?.superlayer, "the snapshot goes beside the proxy")
        XCTAssertTrue(arrow.proxy.superview?.isHidden == true, "inside the hidden shield")
        let page = try XCTUnwrap(layer(named: "drawing area root", in: web.layer!))
        XCTAssertFalse(page.isHidden)
        XCTAssertEqual(page.transform.m41, 0)

        web.perform(NSSelectorFromString("_completeBackSwipeForTesting"))
        try await compatibilityWait { web.url?.path == "/a" }
        XCTAssertFalse(page.isHidden)
        XCTAssertEqual(page.transform.m41, 0, "the page never slid")
        XCTAssertEqual(probe.began, 1, "WebKit says the swipe began, which resets the arrow")
        try await compatibilityWait { !probe.ended.isEmpty }
        XCTAssertEqual(probe.ended.first??.url.path, "/a", "and where it ended, which retires it")
    }

    /// The circle grows out of the edge the swipe goes towards: back from the left, as the
    /// page would have moved, forward from the right, as the snapshot would have come in.
    func testArrowGrowsFromTheEdgeItGoesTo() throws {
        TestEnvironment.prepare()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let arrow = try XCTUnwrap(SwipeArrow.attach(to: web))
        XCTAssertTrue(arrow.disc.isHidden, "nothing until a swipe")

        arrow.proxy.layer?.transform = CATransform3DMakeTranslation(600 * SwipeArrow.fullAt, 0, 0)
        arrow.follow(.zero)
        XCTAssertFalse(arrow.disc.isHidden)
        XCTAssertEqual(arrow.disc.frame.midX, 0, accuracy: 0.5, "back: centred on the left edge")
        XCTAssertEqual(arrow.disc.frame.width, SwipeArrow.radius * 2, accuracy: 0.5, "full once the swipe would go")

        arrow.proxy.layer?.transform = CATransform3DIdentity
        arrow.follow(.zero)
        XCTAssertTrue(arrow.disc.isHidden, "let go: gone again")
        arrow.end()

        let halfway = 600 * SwipeArrow.fullAt / 2
        arrow.follow(CGRect(x: 600 - halfway, y: 0, width: 600, height: 400))
        XCTAssertFalse(arrow.disc.isHidden)
        XCTAssertEqual(arrow.disc.frame.midX, 600, accuracy: 0.5, "forward: centred on the right edge")
        XCTAssertEqual(arrow.disc.frame.width, SwipeArrow.radius, accuracy: 0.5, "half grown halfway there")
    }
}
