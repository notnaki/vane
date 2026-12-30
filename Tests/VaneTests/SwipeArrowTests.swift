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

    /// Back within a page (Blackboard's gradebook) is a step in the page's own history: the
    /// page must live on, not load again.
    func testBackSwipeWithinAPageKeepsThePage() async throws {
        TestEnvironment.prepare(); _ = NSApplication.shared
        let server = try NavigationHTTPFixture()
        defer { server.stop() }
        try await compatibilityWait { server.port != nil }
        server.pages["/list"] = "<body>List</body>"
        // Never ordered in: WebKit's test swipe needs a window, not one on screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tab = Tab()
        defer { tab.tearDown() }
        let web = tab.web
        web.frame = window.contentView!.bounds
        window.contentView!.addSubview(web)
        XCTAssertNotNil(SwipeArrow.on(web))
        web.load(URLRequest(url: try server.url("/list")))
        try await compatibilityWait { !web.isLoading && web.url?.path == "/list" }
        _ = try await web.evaluateJavaScript("window.kept = true; history.pushState({}, '', '/item'); 1")
        try await compatibilityWait { web.url?.path == "/item" && web.backForwardList.backItem != nil }
        let document = tab.readingDocumentGeneration

        web.perform(NSSelectorFromString("_beginBackSwipeForTesting"))
        try await compatibilityWait { self.layer(named: "Gesture Swipe Root Layer", in: web.layer!) != nil }
        web.perform(NSSelectorFromString("_completeBackSwipeForTesting"))
        try await compatibilityWait { web.url?.path == "/list" && tab.address.hasSuffix("/list") }
        // A second load would start right behind the step back.
        try await Task.sleep(for: .milliseconds(500))
        let kept = try await web.evaluateJavaScript("window.kept === true") as? Bool
        XCTAssertEqual(kept, true, "the same page, not a fresh load of it")
        XCTAssertEqual(tab.readingDocumentGeneration, document, "and no navigation began")
    }

    /// The circle slides in at the edge the swipe goes towards: back on the left, as the
    /// page would have moved, forward on the right, as the snapshot would have come in.
    func testArrowSlidesInAtTheEdgeItGoesTo() throws {
        TestEnvironment.prepare()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let arrow = try XCTUnwrap(SwipeArrow.attach(to: web))
        XCTAssertTrue(arrow.disc.isHidden, "nothing until a swipe")

        // Going back WebKit moves only the proxy; its layer reports the move by itself.
        arrow.proxy.layer?.transform = CATransform3DMakeTranslation(600 * SwipeArrow.fullAt, 0, 0)
        XCTAssertFalse(arrow.disc.isHidden)
        XCTAssertEqual(arrow.disc.frame.midX, 0, accuracy: 0.5, "back: all the way in, centred on the left edge")
        XCTAssertEqual(arrow.disc.frame.width, SwipeArrow.radius * 2, accuracy: 0.5, "one size throughout")

        arrow.proxy.layer?.transform = CATransform3DIdentity
        XCTAssertTrue(arrow.disc.isHidden, "drawn back: gone again")
        arrow.reset()

        // Going forward WebKit slides the snapshot in from the right and reports where.
        let halfway = 600 * SwipeArrow.fullAt / 2
        arrow.snapshot = CGRect(x: 600 - halfway, y: 0, width: 600, height: 400)
        arrow.follow()
        XCTAssertFalse(arrow.disc.isHidden)
        XCTAssertEqual(arrow.disc.frame.midX, 600 + SwipeArrow.radius / 2, accuracy: 0.5,
                       "forward: halfway in from the right edge")

        arrow.release(to: nil, in: web)
        XCTAssertTrue(arrow.disc.isHidden, "let go: gone at once")
        arrow.snapshot = CGRect(x: 600 - halfway * 2, y: 0, width: 600, height: 400)
        arrow.follow()
        XCTAssertTrue(arrow.disc.isHidden, "WebKit's slide-off after the release brings nothing back")
    }
}
