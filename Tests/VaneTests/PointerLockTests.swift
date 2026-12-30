import AppKit
import WebKit
import XCTest
@testable import vane

/// The answers only. WebKit is never let take the real pointer, and no window is ordered in:
/// this one is off every display, so no notice shows either.
@MainActor final class PointerLockTests: XCTestCase {
    private final class Window: NSWindow {
        var key = true
        override var isKeyWindow: Bool { key }
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    private func ask(_ tab: Tab) throws -> Bool {
        let selector = NSSelectorFromString("_webViewDidRequestPointerLock:completionHandler:")
        XCTAssertTrue(tab.responds(to: selector), "WebKit refuses every request without it")
        var answer: Bool?
        let reply: @convention(block) (Bool) -> Void = { answer = $0 }
        tab.perform(selector, with: tab.web, with: reply)
        return try XCTUnwrap(answer)
    }

    func testAPageInTheKeyWindowGetsThePointerAndEscapeReachesItFirst() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let tab = Tab(isPrivate: true)
        let window = Window(contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.makeFirstResponder(tab.web)
        defer { tab.tearDown(); window.contentView = nil; window.close() }

        func escape(in target: NSWindow, at time: TimeInterval = 1, held: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time,
                                           windowNumber: target.windowNumber, context: nil, characters: "\u{1b}",
                                           charactersIgnoringModifiers: "\u{1b}", isARepeat: held, keyCode: 53))
        }
        XCTAssertFalse(Tab.escapeFreesPointer(try escape(in: window)), "Escape is Vane's until a page has the pointer")

        window.key = false
        XCTAssertFalse(try ask(tab))
        XCTAssertNil(Tab.pointerHolder)

        window.key = true
        XCTAssertTrue(try ask(tab))
        XCTAssertTrue(Tab.pointerHolder === tab.web)
        let press = try escape(in: window)
        XCTAssertTrue(press.window === window)
        XCTAssertTrue(Tab.escapeFreesPointer(press))

        tab.perform(NSSelectorFromString("_webViewDidLosePointerLock:"), with: tab.web)
        XCTAssertNil(Tab.pointerHolder)
        XCTAssertTrue(Tab.escapeFreesPointer(press), "WebKit sends it again: it must not also close a Peek or stop the page")
        XCTAssertTrue(Tab.escapeFreesPointer(try escape(in: window, at: 2, held: true)))
        XCTAssertFalse(Tab.escapeFreesPointer(try escape(in: window, at: 3)), "The next press is Vane's again")

        // A page that never answers Escape.
        XCTAssertTrue(try ask(tab))
        XCTAssertTrue(window.firstResponder === tab.web)
        XCTAssertTrue(Tab.escapeFreesPointer(try escape(in: window, at: 4)))
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertFalse(window.firstResponder === tab.web, "Losing the focus is what makes WebKit let go")

        XCTAssertTrue(try ask(tab))
        tab.tearDown()
        XCTAssertNil(Tab.pointerHolder, "A closed page must not keep Escape")
    }

    func testTheNoticeIsAToastThatGoesWhenThePointerIsBack() throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let store = TabStore(isPrivate: true), tab = Tab(isPrivate: true)
        let window = Window(contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        store.window = window
        if !TabStore.all.contains(where: { $0 === store }) { TabStore.all.append(store) }
        defer {
            tab.tearDown(); store.window = nil; store.dropStashes(); TabStore.all.removeAll { $0 === store }
            window.contentView = nil; window.close()
        }
        let page = URL(string: "https://user:secret@example.com/game")
        FullscreenNotice.pointerTaken(pageURL: page, over: tab.web)
        let toast = try XCTUnwrap(Toasts.shared.queue.latest)
        XCTAssertEqual(toast.text, "Press Esc to show pointer")
        XCTAssertEqual(toast.detail, "Hidden by example.com")
        XCTAssertEqual(toast.owner, ObjectIdentifier(store))
        FullscreenNotice.pointerFreed(over: tab.web)
        XCTAssertNil(Toasts.shared.queue.latest)

        FullscreenNotice.pointerTaken(pageURL: page, over: tab.web)
        Toasts.show("Copied URL", in: store)
        FullscreenNotice.pointerFreed(over: tab.web)
        XCTAssertEqual(Toasts.shared.queue.latest?.text, "Copied URL", "Only its own toast goes")
        if let left = Toasts.shared.queue.latest { Toasts.shared.dismiss(left) }
    }

    func testTheNoticeNamesTheSiteAndTheWayOut() {
        let page = URL(string: "https://user:secret@example.com/game?token=secret")
        XCTAssertEqual(FullscreenNotice.text(pageURL: page, pointer: true, holdsEscape: false),
                       "https://example.com hid your pointer · Press Esc to show it")
        XCTAssertEqual(FullscreenNotice.text(pageURL: nil, pointer: true, holdsEscape: true),
                       "This page hid your pointer · Press Esc to show it")
        XCTAssertEqual(FullscreenNotice.text(pageURL: page, pointer: false, holdsEscape: false),
                       "Full screen · Browsing https://example.com · Press Esc to exit")
    }
}
