import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneControl

/// The page driver's own steps, on a web view in a window that is never ordered in.
@MainActor final class PageDriverTests: XCTestCase {
    private var window: NSWindow?

    private func page(_ html: String, inWindow: Bool = false) async throws -> WKWebView {
        TestEnvironment.prepare()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        if inWindow {
            let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = web
            self.window = window
        }
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://driver.test/")!), responseHTML: "<!doctype html><body>" + html)
        let deadline = Date.now + 10
        while web.isLoading, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(web.isLoading)
        addTeardownBlock { @MainActor in web.stopLoading(); self.window = nil }
        return web
    }

    private func css(_ selector: String) -> [String: Any] { ["kind": "css", "value": selector] }

    private func string(_ web: WKWebView, _ body: String) async throws -> String? {
        try await PageDriver.js(web, body) as? String
    }

    func testAWrappedLinkIsAimedAtOnALineOfIts() async throws {
        let web = try await page("<p style='width:300px;font:16px monospace'>aaaaaaaaaaaaaaaaaaaaaaaaaa <a href=/x>bb cc</a> dddddddddddddddddddddd")
        let hits = try await string(web, """
            const a = document.querySelector('a'), b = a.getBoundingClientRect(), p = V.center({kind: 'css', value: 'a'});
            return [a.getClientRects().length, document.elementFromPoint(b.x + b.width / 2, b.y + b.height / 2)?.tagName,
                    document.elementFromPoint(p.x, p.y)?.tagName].join();
            """)
        XCTAssertEqual(hits, "2,P,A")
    }

    func testAnEditorsTextIsNotItsName() async throws {
        let web = try await page("<div id=box><div id=ed contenteditable>my secret draft</div></div><div id=wrap><textarea hidden>my secret</textarea></div><button id=b>Send</button>")
        let names = try await string(web, "return ['#box', '#ed', '#wrap', '#b'].map(s => V.aim({kind: 'css', value: s}).name).join()")
        XCTAssertEqual(names, ",,,Send")
    }

    func testFillSetsTheInputsThatTakeNoTypedText() async throws {
        let web = try await page("""
            <input id=date type=date><input id=time type=time><input id=color type=color><input id=range type=range value=10>
            <input id=off type=date disabled>
            <script>for (const t of ['input', 'change']) addEventListener(t, e => document.body.dataset.log = (document.body.dataset.log || '') + e.target.id + ':' + t + ' ');</script>
            """)
        for (id, value) in [("date", "2026-12-23"), ("time", "09:30"), ("color", "#ff8800"), ("range", "70")] {
            try await PageDriver.fill(css("#" + id), value, web)
            let now = try await string(web, "return document.querySelector('#\(id)').value")
            XCTAssertEqual(now, value)
        }
        let log = try await string(web, "return document.body.dataset.log")
        XCTAssertEqual(log, "date:input date:change time:input time:change color:input color:change range:input range:change ")
        for (id, bad) in [("date", "tomorrow"), ("color", "red"), ("range", "lots"), ("off", "2026-12-23")] {
            do { try await PageDriver.fill(css("#" + id), bad, web); XCTFail("\(id) took \(bad)") }
            catch let error as ControlError { XCTAssertEqual(error.code, "page_error") }
        }
        let kept = try await string(web, "return ['date', 'color', 'range'].map(id => document.querySelector('#' + id).value).join()")
        XCTAssertEqual(kept, "2026-12-23,#ff8800,70", "a value that doesn't fit changes nothing")
        try await PageDriver.fill(css("#date"), "", web)
        let cleared = try await string(web, "return document.querySelector('#date').value")
        XCTAssertEqual(cleared, "")
    }

    func testCheckTicksAStyledBoxAndSaysWhenItCannot() async throws {
        let hidden = "position:absolute;width:1px;height:1px;clip:rect(0 0 0 0);overflow:hidden"
        let web = try await page("""
            <div style='position:relative;width:300px;height:40px'><input id=styled type=checkbox style='\(hidden)'>
              <div style='position:absolute;inset:0' onclick="document.body.dataset.hit = 'cover'">cover</div></div>
            <label for=none>Terms</label><input id=none type=checkbox style='display:none'>
            <input id=off type=checkbox disabled style='\(hidden)'>
            """)
        try await PageDriver.check(css("#styled"), true, web)
        try await PageDriver.check(css("#none"), true, web)
        let ticked = try await string(web, """
            return [...document.querySelectorAll('#styled, #none')].map(box => box.checked).join() + ',' + (document.body.dataset.hit || '');
            """)
        XCTAssertEqual(ticked, "true,true,")
        try await PageDriver.check(css("#styled"), false, web)
        let off = try await PageDriver.js(web, "return document.querySelector('#styled').checked") as? Bool
        XCTAssertEqual(off, false)
        do { try await PageDriver.check(css("#off"), true, web); XCTFail("a disabled box can't be ticked") }
        catch let error as ControlError { XCTAssertEqual(error.message, "that is still unchecked after the click") }
    }

    func testCheckClicksAnOrdinaryBoxAndItsLabelNatively() async throws {
        let web = try await page("""
            <input id=box type=checkbox onclick="document.body.dataset.trusted = event.isTrusted"><br><label id=label>Agree <input id=inner type=checkbox></label>
            """, inWindow: true)
        try await PageDriver.check(css("#box"), true, web)
        try await PageDriver.check(css("#label"), true, web)
        let state = try await string(web, "return [document.querySelector('#box').checked, document.querySelector('#inner').checked, document.body.dataset.trusted].join()")
        XCTAssertEqual(state, "true,true,true")
    }

    func testKeysParse() throws {
        func key(_ spec: String) throws -> String {
            let key = try PageDriver.KeyPress(spec)
            return "\(key.keyCode) \(key.characters)\(key.flags.contains(.shift) ? " shift" : "")\(key.flags.contains(.control) ? " control" : "")"
        }
        for (spec, want) in ["/": "44 /", "?": "44 ? shift", "Slash": "44 /", "Shift+Slash": "44 ? shift", ".": "47 .", "-": "27 -",
                             " ": "49  ", "Space": "49  ", "Shift+1": "18 ! shift", "!": "18 ! shift", "+": "24 + shift",
                             "Control++": "24 + shift control", "a": "0 a", "Shift+a": "0 A shift", "A": "0 A shift", "Control+A": "0 a control", "KeyA": "0 a", "Digit7": "26 7",
                             "Enter": "36 \r", "\\": "42 \\", "\"": "39 \" shift"] {
            XCTAssertEqual(try key(spec), want, spec)
        }
        XCTAssertTrue(try PageDriver.KeyPress("ArrowUp").flags.contains(.function))
        for bad in ["", "Control+", "Hyper+a", "é", "Nope", "Control"] { XCTAssertThrowsError(try PageDriver.KeyPress(bad), bad) }
        XCTAssertEqual(try PageDriver.KeyPress("Meta+a").command, "selectAll:")
        XCTAssertEqual(try PageDriver.KeyPress("Meta+Shift+z").command, "redo:")
        for none in ["a", "Control+a", "Meta+c", "Meta+x", "Meta+v", "Meta+w"] { XCTAssertNil(try PageDriver.KeyPress(none).command, none) }
    }

    func testPressTypesSymbolsAndRunsEditingCommandsThePageLeavesAlone() async throws {
        let web = try await page("""
            <input id=q><script>addEventListener('keydown', e => {
              document.body.dataset.keys = (document.body.dataset.keys || '') + e.key + e.code + ' ';
              if (document.body.dataset.take) e.preventDefault(); });</script>
            """, inWindow: true)
        _ = try await PageDriver.js(web, "document.querySelector('#q').focus()")
        for spec in ["/", "?", "Shift+1", "Space", "x"] { try await PageDriver.press(.init(spec), web) }
        let typed = try await string(web, "return document.querySelector('#q').value + '|' + document.body.dataset.keys")
        XCTAssertEqual(typed, "/?! x|/Slash ?Slash !Digit1  Space xKeyX ")
        let selection = "const q = document.querySelector('#q'); return q.selectionStart + '-' + q.selectionEnd"
        _ = try await PageDriver.js(web, "document.body.dataset.take = 1")
        try await PageDriver.press(.init("Meta+a"), web)
        let left = try await string(web, selection)
        XCTAssertEqual(left, "5-5", "the page took the key")
        _ = try await PageDriver.js(web, "delete document.body.dataset.take")
        try await PageDriver.press(.init("Meta+a"), web)
        let all = try await string(web, selection)
        XCTAssertEqual(all, "0-5")
        let value = "return document.querySelector('#q').value"
        try await PageDriver.press(.init("Meta+z"), web)
        let undone = try await string(web, value)
        XCTAssertNotEqual(undone, "/?! x")
        try await PageDriver.press(.init("Meta+Shift+z"), web)
        let redone = try await string(web, value)
        XCTAssertEqual(redone, "/?! x")
    }

    func testAnActionReportsATabThatOpenedMeanwhileOnce() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: false, profileID: UUID(), session: [])
        let blank = try XCTUnwrap(URL(string: "about:blank"))
        let tab = store.newBlankTab(focus: false, loading: blank)
        for _ in 0..<500 where tab.web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let scroll = try XCTUnwrap(ControlMethods.find("browse.scroll"))
        let request = try ControlRequest.parse(Data(#"{"method":"browse.scroll","params":{"tab":"\#(ControlMethods.label(tab: tab))"}}"#.utf8))
        let opening = Task {
            try await Task.sleep(for: .milliseconds(120))
            return store.newBlankTab(focus: false, loading: blank)
        }
        let first = try await scroll.run(request) as? [String: Any]
        let opened = try await opening.value
        XCTAssertEqual(first?["notes"] as? [String], ["opened \(ControlMethods.label(tab: opened))"])
        let second = try await scroll.run(request) as? [String: Any]
        XCTAssertNotNil(second?["text"])
        XCTAssertNil(second?["notes"])
        store.close(opened.id)
        store.close(tab.id)
    }

    func testWaitEndsAtItsTimeoutWhenThePageNeverAnswers() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: false, profileID: UUID(), session: [])
        let tab = store.newBlankTab(focus: false, loading: try XCTUnwrap(URL(string: "about:blank")))
        let label = ControlMethods.label(tab: tab), start = Date.now
        let request = try ControlRequest.parse(Data(
            #"{"method":"browse.wait","params":{"tab":"\#(label)","fn":"new Promise(() => {})","timeout":1}}"#.utf8))
        do { _ = try await XCTUnwrap(ControlMethods.find("browse.wait")).run(request); XCTFail("nothing to wait for") }
        catch let error as ControlError { XCTAssertEqual(error.code, "timeout") }
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 8, "it took 20 s, one script call's own limit")
        store.close(tab.id)
    }

    /// Holds the page's alert() open, as a sheet nobody has answered does.
    private final class Held: NSObject, WKUIDelegate {
        var answer: (() -> Void)?
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping @MainActor @Sendable () -> Void) { answer = completionHandler }
    }

    func testPicturesGiveUpWhileADialogIsHeld() async throws {
        let web = try await page("<p>hello")
        let held = Held()
        web.uiDelegate = held
        let pdf = try await PageDriver.rendered { try await web.pdf() }
        XCTAssertTrue(pdf.starts(with: Array("%PDF".utf8)))
        web.evaluateJavaScript("alert('hi')", in: nil, in: .page) { _ in }
        let deadline = Date.now + 5
        while held.answer == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(held.answer)
        for picture in [{ _ = try await web.pdf() }, { _ = try await PageCapture.fullPage(in: web) },
                        { _ = try await web.takeSnapshot(configuration: nil) }] as [@MainActor () async throws -> Void] {
            do { try await PageDriver.rendered(timeout: 0.5, picture); XCTFail("answered under a dialog") }
            catch let error as ControlError { XCTAssertEqual(error.code, "busy") }
        }
        held.answer?()
        try await Task.sleep(for: .milliseconds(300))
    }
}
