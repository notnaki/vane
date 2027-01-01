import AppKit
import WebKit
import XCTest
@testable import vane

/// Back and Forward pass over what Chrome passes over, and nothing the user clicked through.
@MainActor final class BackForwardStepsTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var window: NSWindow!
    private var tab: Tab!
    private var web: WKWebView { tab.web }

    private func open() async throws {
        TestEnvironment.prepare(); _ = NSApplication.shared
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        // Every link is one page that changes itself, as Reddit does.
        server.pages["/app"] = """
        <body style="margin:0"><a id="next" href="/one" style="position:fixed;inset:0">next</a><script>
        const names = ['/two', '/three', '/four'];
        window.active = [];
        navigation.addEventListener('navigate', e => {
          if (!e.canIntercept || e.navigationType !== 'push') return;
          active.push(navigator.userActivation.isActive);
          e.intercept({handler: async () => { next.href = names.shift(); }});
        });
        </script></body>
        """
        server.pages["/start"] = "<body style='margin:0'><a href='/app' style='position:fixed;inset:0'>app</a></body>"
        // Never ordered in.
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        tab = Tab()
        web.frame = window.contentView!.bounds
        window.contentView!.addSubview(web)
        web.load(URLRequest(url: try server.url("/start")))
        try await arrive("/start")
    }

    override func tearDown() async throws {
        tab?.tearDown(); window?.close(); server?.stop()
        tab = nil; window = nil; server = nil
    }

    private func arrive(_ path: String, line: UInt = #line) async throws {
        try await compatibilityWait(line: line) { !self.web.isLoading && self.web.url?.path == path && self.tab.address.hasSuffix(path) }
    }

    /// `between` runs after the press and before the release, as on a Mac too busy to keep up.
    private func click(between: () -> Void = {}) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 200, y: 200), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { web.mouseDown(with: event); between() } else { web.mouseUp(with: event) }
        }
    }

    /// A click that leaves the page where it is.
    private func touch() async throws {
        let before = tab.userInputAt
        try click()
        try await compatibilityWait { self.tab.userInputAt != before }
    }

    private func push(_ path: String) async throws {
        web.perform(NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:"),
                    with: "history.pushState({}, '', '\(path)')", with: nil)
        try await arrive(path)
    }

    /// The report: Google, Reddit, its notifications, a post, and one Back went to Google.
    func testEachClickedStepIsOneBack() async throws {
        try await open()
        try click(); try await arrive("/app")
        try click(); try await arrive("/one")
        try click(); try await arrive("/two")
        let active = try await web.evaluateJavaScript("active.join()") as? String
        XCTAssertEqual(active, "true,true", "Vane's own checks leave the page its click")
        for path in ["/one", "/app", "/start"] {
            tab.back(); try await arrive(path)
        }
        XCTAssertFalse(tab.canGoBack)
        for path in ["/app", "/one", "/two"] {
            tab.forward(); try await arrive(path)
        }
    }

    /// A check that lands between the press and the release: the click is still the user's.
    func testAQuietCheckInTheMiddleOfAClickLeavesIt() async throws {
        try await open()
        try click(); try await arrive("/app")
        let checks: [(path: String, ask: (@escaping WKWebView.QuietReply) -> Void)] = [
            ("/one", { self.web.evaluateQuietly("1", in: .defaultClient, completionHandler: $0) }),
            ("/two", { self.web.callQuietly("return value", arguments: ["value": 1], in: .defaultClient, completionHandler: $0) }),
        ]
        for (path, ask) in checks {
            var answer: Int?, answered = false
            try click {
                ask { answer = (try? $0.get()) as? Int; answered = true }
                let limit = Date().addingTimeInterval(4)
                while !answered, Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            }
            XCTAssertEqual(answer, 1)
            try await arrive(path)
        }
        let active = try await web.evaluateJavaScript("active.join()") as? String
        XCTAssertEqual(active, "true,true")
    }

    /// Entries a page added by itself, with no input, are passed over: a site can't trap Back.
    func testAPageNobodyTouchedCannotHoldBack() async throws {
        try await open()
        try click(); try await arrive("/app")
        try await push("/trap1"); try await push("/trap2")
        XCTAssertTrue(tab.canGoBack)
        let all = (web as? LinkContextWebView)?.entries(back: true).map(\.url.path)
        XCTAssertEqual(all, ["/start", "/app", "/trap1"], "the button's menu still lists them")
        tab.back(); try await arrive("/start")
        tab.forward(); try await arrive("/trap2")
    }

    /// Chrome: input anywhere in the document makes all of its entries count again.
    func testInputBringsADocumentsEntriesBack() async throws {
        try await open()
        try click(); try await arrive("/app")
        try await push("/a"); try await push("/b")
        web.perform(NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:"), with: "next.remove()", with: nil)
        try await touch()
        tab.back(); try await arrive("/a")
        tab.back(); try await arrive("/app")
    }

    /// A page put in another's place is a new document: what it does alone is not held
    /// against the one the user clicked through.
    func testAReplacedPageDoesNotTakeTheOthersWithIt() async throws {
        try await open()
        server.pages["/login"] = "<body>login</body>"
        try click(); try await arrive("/app")
        try click(); try await arrive("/one")
        web.perform(NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:"), with: "location.replace('/login')", with: nil)
        try await arrive("/login")
        try await push("/provider")
        tab.back(); try await arrive("/app")
    }

    /// Nothing behind but what a page did alone: the address stays true to the page shown.
    func testASwipeWithNowhereToGoKeepsTheAddressTrue() async throws {
        try await open()
        try await push("/alone")
        tab.back()
        web.perform(NSSelectorFromString("_beginBackSwipeForTesting"))
        web.perform(NSSelectorFromString("_completeBackSwipeForTesting"))
        try await Task.sleep(for: .milliseconds(500))    // delay: nothing may happen
        let shown = try await web.evaluateJavaScript("location.href") as? String
        XCTAssertEqual(web.url?.absoluteString, shown)
        XCTAssertEqual(tab.address, shown)
    }

    /// WebKit picks a swipe's page by its own rule; Vane's is where it must end.
    func testASwipeFollowsTheSameRule() async throws {
        try await open()
        try click(); try await arrive("/app")
        try await push("/a"); try await push("/b")
        web.perform(NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:"),
                    with: "next.remove(); window.kept = true", with: nil)
        try await touch()
        func swiping(_ layer: CALayer) -> Bool {
            layer.name == "Gesture Swipe Root Layer" || (layer.sublayers ?? []).contains(where: swiping)
        }
        web.perform(NSSelectorFromString("_beginBackSwipeForTesting"))
        try await compatibilityWait { swiping(self.web.layer!) }
        web.perform(NSSelectorFromString("_completeBackSwipeForTesting"))
        try await arrive("/a")
        try await Task.sleep(for: .milliseconds(500))    // delay: a second, wrong step would come right behind the first
        XCTAssertEqual(web.url?.path, "/a", "and it stays there")
        let kept = try await web.evaluateJavaScript("window.kept === true") as? Bool
        XCTAssertEqual(kept, true, "the same page, not loaded again")
    }
}
