import WebKit
import XCTest
@testable import vane
import VaneCore

@MainActor final class AutoDownloadsTests: XCTestCase {
    func testOnePerInputThenAskOnceAndTheAnswerHolds() {
        var s: AutoDownloads.State?
        let page = UUID()
        XCTAssertEqual(AutoDownloads.decide(&s, input: 1, document: page), .allow)
        XCTAssertEqual(AutoDownloads.decide(&s, input: 1, document: page), .ask)
        XCTAssertEqual(AutoDownloads.decide(&s, input: 1, document: page), .wait, "no second sheet while asking: it gets the same answer")
        XCTAssertEqual(AutoDownloads.decide(&s, input: 2, document: page), .allow, "a new click allows one")
        s?.asking = false; s?.verdict = false
        XCTAssertEqual(AutoDownloads.decide(&s, input: 2, document: page), .refuse)
        XCTAssertEqual(AutoDownloads.decide(&s, input: 3, document: page), .allow, "a new click allows one")
        s?.verdict = false
        XCTAssertEqual(AutoDownloads.decide(&s, input: 3, document: UUID()), .refuse,
                       "Don't Allow holds when the page re-loads itself, so the sheet can't loop")
        XCTAssertEqual(AutoDownloads.decide(&s, input: 4, document: s!.document), .allow, "a click lifts it: one download")
        XCTAssertEqual(AutoDownloads.decide(&s, input: 4, document: s!.document), .ask, "and asks again for more")
        s?.asking = false
        s?.verdict = true
        XCTAssertEqual(AutoDownloads.decide(&s, input: 3, document: s!.document), .allow)
        XCTAssertEqual(AutoDownloads.decide(&s, input: 3, document: s!.document), .allow, "allowed pages download freely")
    }

    /// WebKit drops a page's open decision when the page goes on to its next file.
    func testFilesStartedDuringTheQuestionGoAheadAndWaitForTheAnswer() {
        for answer in [true, false] {
            let tab = Tab(isPrivate: true, profileID: UUID()), web = WKWebView()
            tab.autoDownloads = AutoDownloads.State(input: AutoDownloads.lastInput, document: tab.committedDocument, count: 1, asking: true)
            var told: [Bool] = [], later: [Bool] = []
            for _ in 0..<3 {
                let decision = NSObject(), download = NSObject()
                AutoDownloads.gate(tab, web: web, decision: decision) { told.append($0) }
                DownloadAnswer.pass(from: decision, to: download)
                DownloadAnswer.wait(download) { later.append($0) }
            }
            XCTAssertEqual(told, [true, true, true])
            XCTAssertEqual(later, [], "none has a place on disk yet")
            AutoDownloads.settle(tab.id, answer)
            XCTAssertEqual(later, [answer, answer, answer])
        }
        var plain: Bool?
        DownloadAnswer.wait(NSObject()) { plain = $0 }
        XCTAssertEqual(plain, true, "one that never had to wait goes on at once")
    }

    /// A page already open that a link names comes forward, but not from a click that asked to stay.
    func testAClickForALinkOfItsOwnBringsNoOtherPageForward() throws {
        func press(_ type: NSEvent.EventType, _ modifiers: NSEvent.ModifierFlags) throws -> Bool {
            AutoDownloads.note(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: AutoDownloads.lastInput, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            return AutoDownloads.lastInputOpensElsewhere
        }
        XCTAssertTrue(try press(.leftMouseDown, .command))
        XCTAssertFalse(try press(.leftMouseDown, []))
        XCTAssertTrue(try press(.otherMouseDown, []))
        XCTAssertFalse(try press(.leftMouseDown, .capsLock))
    }

    func testOnlyInputToThePagesOwnWindowWhileItIsShowingCounts() {
        let here = ObjectIdentifier(NSObject.self), there = ObjectIdentifier(NSString.self)
        XCTAssertEqual(AutoDownloads.input(5, to: here, page: here, hidden: false, previous: 2), 5)
        XCTAssertEqual(AutoDownloads.input(5, to: there, page: here, hidden: false, previous: 2), 2,
                       "a click in another window gives this page nothing")
        XCTAssertEqual(AutoDownloads.input(5, to: here, page: here, hidden: true, previous: 2), 2,
                       "nor does one in its window while another tab is showing")
        XCTAssertEqual(AutoDownloads.input(5, to: nil, page: nil, hidden: false, previous: 2), 2)
        XCTAssertEqual(AutoDownloads.input(5, to: there, page: here, hidden: false, previous: nil), 5)

        // So a refused page stays refused while the user works elsewhere.
        var s: AutoDownloads.State?
        let page = UUID()
        XCTAssertEqual(AutoDownloads.decide(&s, input: AutoDownloads.input(1, to: here, page: here, hidden: false, previous: nil), document: page), .allow)
        s?.verdict = false
        XCTAssertEqual(AutoDownloads.decide(&s, input: AutoDownloads.input(2, to: there, page: here, hidden: false, previous: s?.input), document: page), .refuse)
    }

    /// The wiring, headless: two windows that are never ordered in, a page in one of them.
    func testTheGateCreditsOnlyInputToThePagesWindowWhileItsTabIsShowing() throws {
        func window() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let pageWindow = window(), otherWindow = window()
        defer { pageWindow.close(); otherWindow.close() }
        XCTAssertFalse(pageWindow.isVisible)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pageWindow.contentView?.addSubview(web)
        let tab = Tab(isPrivate: true, profileID: UUID())
        var stamp: TimeInterval = 1_000
        func press(in window: NSWindow) throws {
            stamp += 1
            AutoDownloads.note(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10),
                modifierFlags: [], timestamp: stamp, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        func download() -> Bool {
            var allowed: Bool?
            AutoDownloads.gate(tab, web: web) { allowed = $0 }
            return allowed ?? false
        }

        try press(in: pageWindow)
        XCTAssertTrue(download(), "a click in the page's window allows one download")
        // A second download would ask; the window is not on screen, so it is refused instead.
        XCTAssertFalse(download())
        try press(in: otherWindow)
        XCTAssertFalse(download(), "a click in another window gives this page nothing")
        try press(in: pageWindow)
        web.isHidden = true
        XCTAssertFalse(download(), "nor does one in its window while another tab is showing")
        web.isHidden = false
        try press(in: pageWindow)
        XCTAssertTrue(download(), "a click on the page itself allows the next one")
    }

    /// A pop-up that never showed a page of its own shares its opener's count.
    func testABlankPopupsDownloadCountsWithItsOpeners() {
        func page() -> (tab: Tab, web: WKWebView) {
            (Tab(isPrivate: true, profileID: UUID()), WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
        }
        func download(_ page: (tab: Tab, web: WKWebView)) -> Bool {
            var allowed: Bool?
            AutoDownloads.gate(page.tab, web: page.web) { allowed = $0 }
            return allowed ?? false
        }
        let opener = page()
        func popup(click: TimeInterval?) -> (tab: Tab, web: WKWebView) {
            let made = page()
            made.tab.extensionParent = opener.tab
            made.tab.openedByScript = true
            if let click { opener.tab.popupInput = click }
            return made
        }
        // No window is on screen, so what would ask is refused instead.
        XCTAssertTrue(download(popup(click: 1_000)), "one for the click that opened it")
        XCTAssertFalse(download(popup(click: nil)), "a second pop-up without a click asks")
        XCTAssertFalse(download(opener), "as does the page's own second file")
        XCTAssertTrue(download(popup(click: 1_001)), "the next click allows the next")
        XCTAssertFalse(download(popup(click: nil)))
        XCTAssertTrue(download(page()), "a tab nobody opened has its own count")
        for _ in 0..<2 {
            let beside = page()
            beside.tab.extensionParent = opener.tab
            XCTAssertTrue(download(beside), "as does a link you opened in a new tab")
        }
    }
}
