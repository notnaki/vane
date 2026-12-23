import AppKit
import WebKit
import XCTest
@testable import vane

@MainActor final class CallPopoutTests: XCTestCase {
    /// Close at the right edge, the site name in the middle, at the window's narrowest and
    /// as it opens.
    func testHeaderSpansTheWindow() throws {
        for width in [CGFloat(420), 720] {
            let panel = CallPopoutWindow(frame: NSRect(x: 0, y: 0, width: width, height: 560), back: {}, dismiss: {})
            defer { panel.close() }
            let content = try XCTUnwrap(panel.contentView)
            content.layoutSubtreeIfNeeded()
            let views = try XCTUnwrap(content.subviews.compactMap { $0 as? NSStackView }.first).views
            let frames = views.map { $0.convert($0.bounds, to: content) }
            XCTAssertEqual(content.bounds.width, width)
            XCTAssertEqual(frames[0].minX, 12, accuracy: 1)
            XCTAssertEqual(frames[1].midX, width / 2, accuracy: 1)
            XCTAssertEqual(frames[2].maxX, width - 12, accuracy: 1)
        }
    }

    /// A page that lays itself out in script, as Meet does, hears every size it is given: when
    /// its hidden tab moves to the call window, and when that window is resized after.
    func testThePageHearsItsSizeInTheCallWindow() async throws {
        // The call window comes on screen: not on a Mac somebody is using.
        guard ProcessInfo.processInfo.environment["CI"] != nil else { throw XCTSkip("Shows a window: CI only") }
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = WebHost(nil)
        host.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        window.contentView = host
        window.orderFrontRegardless()
        let tab = Tab(profileID: UUID())
        defer { CallPopout.reset(tab); tab.tearDown(); window.orderOut(nil); window.contentView = nil; window.close() }
        host.show(tab.web)
        tab.web.loadHTMLString("""
            <style>html, body { margin: 0; height: 100% } #stage { height: 100% }
            #tile { position: absolute; transition: width .3s, height .3s }</style>
            <div id=stage><div id=tile></div></div><script>
            window.events = []; window.observed = ''; window.resized = '';
            const say = () => `${innerWidth}x${innerHeight}`;
            addEventListener('resize', () => { resized = say(); events.push('resize ' + resized); });
            document.addEventListener('visibilitychange', () => events.push(document.visibilityState));
            new ResizeObserver(([entry]) => { const box = entry.contentRect;
                observed = `${box.width}x${box.height}`; events.push('observed ' + observed);
                tile.style.width = box.width + 'px'; tile.style.height = box.height + 'px'; }).observe(stage);
            </script>
            """, baseURL: nil)
        func state() async throws -> [String] {
            try await tab.web.callAsyncJavaScript("""
                const box = document.getElementById('tile')?.getBoundingClientRect();
                return [window.observed, window.resized, `${box?.width}x${box?.height}`, (window.events ?? []).join(', '), document.visibilityState];
                """, arguments: [:], in: nil, contentWorld: .page) as? [String] ?? []
        }
        func settles(at size: NSSize, _ what: String) async throws {
            let want = "\(Int(size.width))x\(Int(size.height))"
            var last: [String] = []
            do { try await compatibilityWait { last = try await state(); return last.prefix(3).allSatisfy { $0 == want } && last.last == "visible" } }
            catch { XCTFail("\(what): wanted \(want), have \(last)"); throw error }
            print("CallPopout \(what): \(last)")
        }
        try await compatibilityWait { try await state().first == "1200x800" }

        // The user left the tab: its page is hidden before the call window takes it.
        WebHost.conceal(tab.web)
        try await compatibilityWait { try await state().last == "hidden" }
        tab.inMeetCall = true
        CallPopout.toggle(tab)
        let panel = try XCTUnwrap(tab.web.window as? CallPopoutWindow)
        try await settles(at: tab.web.frame.size, "opened")

        panel.setContentSize(NSSize(width: 660, height: 560))
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(tab.web.frame.width, 660)
        try await settles(at: tab.web.frame.size, "resized")
    }
}
