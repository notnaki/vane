import AppKit
import Network
import WebKit
import XCTest
@testable import vane

/// Logins inside a cross-origin https iframe (App Store Connect's idmsa widget) belong to
/// the iframe's origin: offered, saved and filled for it, never for the page around it.
@MainActor final class PasswordFrameAutofillTests: XCTestCase {
    private final class Capture: NSObject, WKScriptMessageHandler {
        var messages: [(body: [String: Any], frame: WKFrameInfo)] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append((body, message.frameInfo)) }
        }
        func last(where match: ([String: Any]) -> Bool) -> (body: [String: Any], frame: WKFrameInfo)? {
            messages.last { match($0.body) }
        }
    }

    /// Accepts only the local fixture's self-signed certificate.
    private final class TrustLocalhost: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.host == "localhost", let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else { completionHandler(.performDefaultHandling, nil) }
        }
    }

    /// A real https origin on localhost, so the iframe is genuinely cross-origin to the
    /// simulated top page. Every request gets the same page.
    private func serve(_ html: String) async throws -> (NWListener, Int) {
        let identity = try ClientCertificateFixture.identity("localhost", usage: "serverAuth")
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try XCTUnwrap(sec_identity_create(identity)))
        let listener = try NWListener(using: NWParameters(tls: tls), on: .any)
        let response = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: " +
                             String(html.utf8.count) + "\r\nConnection: close\r\n\r\n" + html).utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        try await wait { (listener.port?.rawValue ?? 0) != 0 }
        return (listener, Int(try XCTUnwrap(listener.port).rawValue))
    }

    private static let widget = """
        <!doctype html><body><div id=widget>
        <input id=user autocomplete=username><input id=password type=password autocomplete=current-password>
        <button id=signin type=button style='width:120px;height:40px'>Sign In</button></div>
        <script>signin.addEventListener('click', () => fetchLike());
        function fetchLike() { setTimeout(() => { widget.innerHTML = '<p>Enter the code</p><input autocomplete=one-time-code>' }, 50) }
        </script></body>
        """

    private func fixture(port: Int) async throws -> (WKWebView, Capture) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        let capture = Capture(), trust = TrustLocalhost()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(capture, contentWorld: Autofill.world, name: "vanepw")
        config.userContentController.addUserScript(WKUserScript(source: Autofill.script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: Autofill.world))
        config.userContentController.addUserScript(WKUserScript(source: Autofill.placementListener,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Autofill.world))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.navigationDelegate = trust
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        Self.keepAwake(web)
        window.setFrameOrigin(CGPoint(x: -4000, y: -4000))
        window.orderFront(nil)
        addTeardownBlock { @MainActor in
            _ = trust
            web.stopLoading()
            config.userContentController.removeScriptMessageHandler(forName: "vanepw", contentWorld: Autofill.world)
            window.contentView = nil
            window.close()
        }
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://appstore.example.test/login")!), responseHTML: """
            <!doctype html><body style='margin:0'>
            <form><input id=topUser autocomplete=username><input id=topPassword type=password></form>
            <iframe id=embedded src='https://localhost:\(port)/'
              style='position:absolute;left:100px;top:200px;width:400px;height:300px;border:0'></iframe></body>
            """)
        try await wait { capture.messages.contains { !$0.frame.isMainFrame && $0.body["ready"] as? Bool == true } }
        return (web, capture)
    }

    /// These windows sit off screen, so macOS calls them occluded and WebKit runs their page
    /// at background priority, where a loaded CI runner stalls it for seconds. A page someone
    /// is signing in to is on screen and never slowed that way, so the fixture's must not be.
    private static func keepAwake(_ web: WKWebView) {
        XCTAssertTrue(web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")))
        web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
    }

    private func frame(_ capture: Capture) throws -> WKFrameInfo {
        try XCTUnwrap(capture.messages.first { !$0.frame.isMainFrame }?.frame)
    }

    /// Readiness, not latency: like PasswordAutofillTests, shared CI runners have needed over
    /// 10 s here while every local run takes about a second.
    private func wait(line: UInt = #line, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out", line: line); throw CancellationError()
    }

    private func js(_ web: WKWebView, _ source: String, frame: WKFrameInfo? = nil,
                    world: WKContentWorld = .page) async throws -> Any? {
        let data: Data? = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(source, in: frame, in: world) { result in
                do {
                    let value: Any? = try result.get()
                    guard let value else { continuation.resume(returning: nil); return }
                    continuation.resume(returning: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
                } catch { continuation.resume(throwing: error) }
            }
        }
        return try data.map { try JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }

    /// A browser-generated (trusted) click at a point in the top page's CSS pixels.
    private func click(_ web: WKWebView, at point: CGPoint) throws {
        let local = web.isFlipped ? point : CGPoint(x: point.x, y: web.bounds.height - point.y)
        let location = web.convert(local, to: nil), window = try XCTUnwrap(web.window)
        for (number, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: number, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
        }
    }

    func testFrameOriginComesFromWebKitsFrameAndNeedsASecurePage() {
        let page = PasswordOrigin(host: "appstoreconnect.apple.com")
        let frame = Tab.passwordFrameOrigin(scheme: "https", host: "idmsa.apple.com", port: 0, isMainFrame: false, page: page)
        XCTAssertEqual(frame, PasswordOrigin(host: "idmsa.apple.com"))
        XCTAssertEqual(Tab.passwordFrameOrigin(scheme: "https", host: "localhost", port: 8443, isMainFrame: false, page: page),
                       PasswordOrigin(host: "localhost", port: 8443))
        XCTAssertNil(Tab.passwordFrameOrigin(scheme: "http", host: "idmsa.apple.com", port: 0, isMainFrame: false, page: page),
                     "A plaintext frame is never a password origin")
        XCTAssertNil(Tab.passwordFrameOrigin(scheme: "", host: "", port: 0, isMainFrame: false, page: page),
                     "An opaque (sandboxed) frame is never a password origin")
        XCTAssertNil(Tab.passwordFrameOrigin(scheme: "https", host: "idmsa.apple.com", port: 0, isMainFrame: false, page: nil),
                     "A frame on an insecure page is never a password origin")
        XCTAssertNil(Tab.passwordFrameOrigin(scheme: "https", host: "idmsa.apple.com", port: 0, isMainFrame: true, page: page),
                     "The main frame must be the tab's own secure origin")
        XCTAssertEqual(Tab.passwordFrameOrigin(scheme: "https", host: "appstoreconnect.apple.com", port: 443,
                                               isMainFrame: true, page: page), page)
    }

    func testFormlessSignInOffersOnlyOnceItsPasswordFieldGoes() async throws {
        let (listener, port) = try await serve("""
            <!doctype html><body><input id=user autocomplete=username><input id=password type=password>
            <button id=signin type=button style='width:120px;height:40px'>Sign In</button></body>
            """)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        _ = try await js(web, "user.value = 'ada'; password.value = 'wrong'; true", frame: frame)
        let center = try await js(web, """
            (() => { const r = signin.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
            """, frame: frame)
        let button = try XCTUnwrap(center as? [Double])
        try click(web, at: CGPoint(x: 100 + button[0], y: 200 + button[1]))
        // A failed attempt leaves the field on screen: nothing is offered.
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertFalse(capture.messages.contains { $0.body["password"] != nil })
        _ = try await js(web, "password.remove(); true", frame: frame)
        try await wait { capture.messages.contains { $0.body["password"] != nil } }
        XCTAssertEqual(capture.last { $0["password"] != nil }?.body["password"] as? String, "wrong",
                       "The password field going away within the window is the sign-in completing")
    }

    func testSavedFrameLoginFillsOnlyThatFrame() async throws {
        let (listener, port) = try await serve(Self.widget)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        let frameOrigin = PasswordOrigin(host: "localhost", port: port)
        _ = try await js(web, "password.focus(); true", frame: frame)
        try await wait { capture.messages.contains { !$0.frame.isMainFrame && $0.body["focus"] as? Bool == true } }
        let focus = try XCTUnwrap(capture.messages.last { !$0.frame.isMainFrame && $0.body["focus"] as? Bool == true })
        let target = try XCTUnwrap(focus.body["target"] as? String)
        XCTAssertNotNil(focus.body["frame"] as? String, "A frame's copy names itself")
        XCTAssertNil(focus.body["locate"], "The frame posts nothing to the page until native arms it")
        // Native arms the main frame, then has the frame post the nonce up.
        let nonce = Tab.passwordFrameNonce()
        let armed = try await js(web, Autofill.armPlacementJS(nonce: nonce), world: Autofill.world) as? Bool
        XCTAssertEqual(armed, true)
        _ = try await js(web, Autofill.locateJS(nonce: nonce), frame: frame, world: Autofill.world)
        // The main frame places the frame for the chooser: its content box in the page.
        try await wait { capture.messages.contains { $0.body["frameRect"] as? String == nonce } }
        let placement = try XCTUnwrap(capture.last { $0["frameRect"] as? String == nonce })
        XCTAssertTrue(placement.frame.isMainFrame)
        XCTAssertEqual(placement.body["x"] as? Double ?? -1, 100, accuracy: 0.5)
        XCTAssertEqual(placement.body["y"] as? Double ?? -1, 200, accuracy: 0.5)
        XCTAssertEqual(placement.body["sx"] as? Double ?? -1, 1, accuracy: 0.01)

        // The embedder can neither fill its own fields with the frame's login…
        let topWithFrameLogin = try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: frameOrigin),
                                             world: Autofill.world) as? Bool
        XCTAssertNotEqual(topWithFrameLogin, true)
        // …nor reach into the frame with an ordinary fill while the frame has focus.
        let topReach = try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret"), world: Autofill.world) as? Bool
        XCTAssertNotEqual(topReach, true)
        var top = try await js(web, "[topUser.value, topPassword.value].join('|')") as? String
        XCTAssertEqual(top, "|")
        var inFrame = try await js(web, "password.value", frame: frame) as? String
        XCTAssertEqual(inFrame, "")
        // The frame refuses a login for the page around it.
        let pageLogin = try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target,
                                      origin: PasswordOrigin(host: "appstore.example.test")),
                                      frame: frame, world: Autofill.world) as? Bool
        XCTAssertNotEqual(pageLogin, true)
        inFrame = try await js(web, "password.value", frame: frame) as? String
        XCTAssertEqual(inFrame, "")
        // Its own origin's login, sent to that frame for that target, fills it.
        let own = try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target,
                                focused: true, origin: frameOrigin), frame: frame, world: Autofill.world) as? Bool
        XCTAssertEqual(own, true)
        inFrame = try await js(web, "[user.value, password.value].join('|')", frame: frame) as? String
        XCTAssertEqual(inFrame, "ada|fixture-secret")
        top = try await js(web, "[topUser.value, topPassword.value].join('|')") as? String
        XCTAssertEqual(top, "|")
    }

    func testFrameOfferIsSavedUnderTheFrameOriginAndLastsOnItsPage() async throws {
        TestEnvironment.prepare()
        let profile = UUID(), tab = Tab(profileID: profile)
        let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.orderFront(nil)
        defer { tab.tearDown(); window.contentView = nil; window.close() }
        var reader = Passwords.Reader()
        reader.password = { _, _, _ in nil }
        reader.revision = { _, _, _ in nil }
        reader.matches = { _, _ in [] }
        tab.passwordReader = reader
        let page = PasswordOrigin(host: "appstore.example.test"), frame = PasswordOrigin(host: "idmsa.example.test")
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://appstore.example.test/login")!),
                                     responseHTML: "<p>signing in</p>")
        try await wait { !tab.web.isLoading && tab.web.url?.host == "appstore.example.test" }

        // The frame's origin as a main-frame offer is refused: the tab is not on that site.
        tab.offerSubmittedPassword(origin: frame, account: "ada", password: "typed", attempt: "a")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(tab.pendingSave)

        tab.offerSubmittedPassword(origin: frame, account: "ada", password: "typed", attempt: "b", page: page)
        try await wait { tab.pendingSave != nil }
        let offer = try XCTUnwrap(tab.pendingSave)
        XCTAssertEqual(offer.origin, frame, "Saved for the iframe's site, never the page's")
        XCTAssertEqual(offer.page, page)
        XCTAssertEqual(offer.title, "Save password for idmsa.example.test?")

        // Signing in moves the page on within its own site: the offer stays.
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://appstore.example.test/apps")!),
                                     responseHTML: "<p>apps</p>")
        try await wait { !tab.web.isLoading && tab.web.url?.path == "/apps" }
        XCTAssertEqual(tab.pendingSave?.id, offer.id)
        // Another site ends it.
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://elsewhere.example.test/")!),
                                     responseHTML: "<p>elsewhere</p>")
        try await wait { !tab.web.isLoading && tab.web.url?.host == "elsewhere.example.test" }
        XCTAssertNil(tab.pendingSave)
    }

    func testMainFrameReadsNoFrameMessageUntilArmedAndAnswersOnce() async throws {
        let (listener, port) = try await serve(Self.widget)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        // Unarmed: a frame's post is never read, so nothing is placed.
        let early = Tab.passwordFrameNonce()
        _ = try await js(web, Autofill.locateJS(nonce: early), frame: frame, world: Autofill.world)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(capture.messages.contains { $0.body["frameRect"] != nil })
        // Armed with another nonce, a stale or guessed one is still ignored.
        let nonce = Tab.passwordFrameNonce()
        _ = try await js(web, Autofill.armPlacementJS(nonce: nonce), world: Autofill.world)
        _ = try await js(web, Autofill.locateJS(nonce: early), frame: frame, world: Autofill.world)
        _ = try await js(web, Autofill.locateJS(nonce: nonce), frame: frame, world: Autofill.world)
        try await wait { capture.messages.contains { $0.body["frameRect"] as? String == nonce } }
        // One answer per arming.
        _ = try await js(web, Autofill.locateJS(nonce: nonce), frame: frame, world: Autofill.world)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(capture.messages.filter { $0.body["frameRect"] != nil }.count, 1)
        XCTAssertFalse(capture.messages.contains { $0.body["frameRect"] as? String == early })
        // A busy page may deliver the frame's post long after arming: it is still answered.
        let late = Tab.passwordFrameNonce()
        _ = try await js(web, Autofill.armPlacementJS(nonce: late), world: Autofill.world)
        _ = try await js(web, "(() => { const now = Date.now(); Date.now = () => now + 50000 })(); true", world: Autofill.world)
        // Another message first, which is what makes the main frame drop the ones that ran out.
        _ = try await js(web, Autofill.locateJS(nonce: early), frame: frame, world: Autofill.world)
        _ = try await js(web, Autofill.locateJS(nonce: late), frame: frame, world: Autofill.world)
        try await wait { capture.messages.contains { $0.body["frameRect"] as? String == late } }
    }

    /// Clickjacking: a frame the page fades out or covers is reported hidden, so no list opens.
    func testHiddenOrCoveredFrameIsPlacedAsHidden() async throws {
        let (listener, port) = try await serve(Self.widget)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        func placement() async throws -> [String: Any] {
            let nonce = Tab.passwordFrameNonce()
            _ = try await js(web, Autofill.armPlacementJS(nonce: nonce), world: Autofill.world)
            _ = try await js(web, Autofill.locateJS(nonce: nonce), frame: frame, world: Autofill.world)
            try await wait { capture.messages.contains { $0.body["frameRect"] as? String == nonce } }
            return try XCTUnwrap(capture.messages.last { $0.body["frameRect"] as? String == nonce }?.body)
        }
        let visible = try await placement()
        XCTAssertNil(visible["hidden"], "A plainly visible frame")
        _ = try await js(web, "document.getElementById('embedded').style.opacity = '0.01'; true")
        let faded = try await placement()
        XCTAssertEqual(faded["hidden"] as? Int, 1, "Faded out")
        _ = try await js(web, """
            document.getElementById('embedded').style.opacity = '1';
            var c = document.createElement('div');
            c.style.cssText = 'position:absolute;left:0;top:0;width:800px;height:600px;background:white;z-index:9';
            document.body.appendChild(c); true
            """)
        let covered = try await placement()
        XCTAssertEqual(covered["hidden"] as? Int, 1, "Covered")
    }

    /// Show/hide eyes, Cancel, Back and "another way in" sit beside a password; pressing
    /// one and then the field going away is not a sign-in.
    func testFormlessCaptureIgnoresEyeCancelAndOtherButtons() async throws {
        let (listener, port) = try await serve("""
            <!doctype html><body style='margin:0'>
            <button id=back type=button style='display:block;width:120px;height:30px'>Go</button>
            <input id=user autocomplete=username>
            <div id=wrap><input id=password type=password><button id=eye type=button style='width:30px;height:30px'>*</button></div>
            <button id=labelled type=button aria-label='Show password' style='width:30px;height:30px'>o</button>
            <button id=pressed type=button aria-pressed=false style='width:30px;height:30px'>p</button>
            <button id=cancel type=button style='display:block;width:120px;height:30px'>Cancel</button>
            <button id=sms type=button style='display:block;width:120px;height:30px'>Use SMS instead</button>
            <button id=signin type=button style='display:block;width:120px;height:30px'>Sign In</button>
            <script>var clicks = 0; addEventListener('click', () => clicks++, true)</script></body>
            """)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        _ = try await js(web, "user.value = 'ada'; password.value = 'typed'; true", frame: frame)
        for id in ["back", "eye", "labelled", "pressed", "cancel", "sms"] {
            let center = try await js(web, """
                (() => { const r = \(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
                """, frame: frame)
            let point = try XCTUnwrap(center as? [Double])
            try click(web, at: CGPoint(x: 100 + point[0], y: 200 + point[1]))
        }
        // Wait until every click reached the frame, then take the field away.
        try await wait { try await self.js(web, "clicks", frame: frame) as? Int == 6 }
        _ = try await js(web, "password.style.display = 'none'; true", frame: frame)
        try await Task.sleep(for: .milliseconds(1400))
        XCTAssertFalse(capture.messages.contains { $0.body["password"] != nil },
                       "None of those buttons is the sign-in")
        // The sign-in after the password still is.
        _ = try await js(web, "password.style.display = ''; true", frame: frame)
        let center = try await js(web, """
            (() => { const r = signin.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
            """, frame: frame)
        let point = try XCTUnwrap(center as? [Double])
        try click(web, at: CGPoint(x: 100 + point[0], y: 200 + point[1]))
        try await wait { try await self.js(web, "clicks", frame: frame) as? Int == 7 }
        _ = try await js(web, "password.remove(); true", frame: frame)
        try await wait { capture.messages.contains { $0.body["password"] != nil } }
        XCTAssertEqual(capture.last { $0["password"] != nil }?.body["password"] as? String, "typed")
    }

    /// A password step whose only sign-in is an arrow beside the field, like Apple's: the
    /// wrapper rule that drops eye buttons must not drop a button that says it signs in.
    func testFormlessArrowBesideThePasswordStillSignsIn() async throws {
        let (listener, port) = try await serve("""
            <!doctype html><body style='margin:0'>
            <div><input id=password type=password><button id=go type=button aria-label='Sign In' style='width:30px;height:30px'>&rarr;</button></div>
            <script>var clicks = 0; addEventListener('click', () => clicks++, true)</script></body>
            """)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        _ = try await js(web, "password.value = 'typed'; true", frame: frame)
        let center = try await js(web, """
            (() => { const r = go.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
            """, frame: frame)
        let point = try XCTUnwrap(center as? [Double])
        try click(web, at: CGPoint(x: 100 + point[0], y: 200 + point[1]))
        try await wait { try await self.js(web, "clicks", frame: frame) as? Int == 1 }
        _ = try await js(web, "password.remove(); true", frame: frame)
        try await wait { capture.messages.contains { $0.body["password"] != nil } }
        XCTAssertEqual(capture.last { $0["password"] != nil }?.body["password"] as? String, "typed")
    }

    /// Google's first step: no form, and a Next that is a plain button. The name still carries
    /// to the password page; another button sends nothing.
    func testANextButtonOfNoFormSendsTheUsernameStep() async throws {
        let (listener, port) = try await serve("""
            <!doctype html><body style='margin:0'><input id=user type=email name=identifier autocomplete='username webauthn'>
            <button id=other type=button style='display:block;width:120px;height:30px'>Create account</button>
            <button id=next type=button style='display:block;width:120px;height:30px'>Next</button>
            <script>var clicks = 0; addEventListener('click', () => clicks++, true)</script></body>
            """)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        _ = try await js(web, "user.value = 'ada'; true", frame: frame)
        for (index, id) in ["other", "next"].enumerated() {
            let center = try await js(web, """
                (() => { const r = \(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
                """, frame: frame)
            let point = try XCTUnwrap(center as? [Double])
            try click(web, at: CGPoint(x: 100 + point[0], y: 200 + point[1]))
            try await wait { try await self.js(web, "clicks", frame: frame) as? Int == index + 1 }
        }
        try await wait { capture.messages.contains { $0.body["usernameStep"] != nil } }
        XCTAssertEqual(capture.messages.compactMap { $0.body["usernameStep"] as? String }, ["ada"])
    }

    /// A form's own button: its page encrypts the password before the form is sent, or signs
    /// in from the click and never sends the form.
    func testFormButtonOffersWhatWasTypedWhenItWasPressed() async throws {
        // The last is ASP.NET's: a link whose script takes the form from there.
        for (control, handler) in [("button", "password.value='0123456789abcdef'"), ("button", "event.preventDefault(); login.remove()"),
                                   ("a href='javascript:void(0)'", "login.remove()")] {
            let tag = String(control.prefix(while: { $0 != " " }))
            let (listener, port) = try await serve("""
                <!doctype html><body style='margin:0'><form id=login onsubmit='event.preventDefault()'>
                <input id=user autocomplete=username><input id=password type=password>
                <\(control) id=signin style='display:block;width:120px;height:30px'>Sign In</\(tag)></form>
                <script>signin.onclick = event => { \(handler) }</script></body>
                """)
            defer { listener.cancel() }
            let (web, capture) = try await fixture(port: port)
            let frame = try frame(capture)
            _ = try await js(web, "user.value = 'ada'; password.value = 'typed'; true", frame: frame)
            let center = try await js(web, """
                (() => { const r = signin.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
                """, frame: frame)
            let point = try XCTUnwrap(center as? [Double])
            try click(web, at: CGPoint(x: 100 + point[0], y: 200 + point[1]))
            try await wait { capture.messages.contains { $0.body["password"] != nil } }
            XCTAssertEqual(capture.messages.compactMap { $0.body["password"] as? String }, ["typed"], handler)
            XCTAssertEqual(capture.last { $0["password"] != nil }?.body["account"] as? String, "ada", handler)
        }
    }

    // MARK: - A real Tab

    private final class KeyFixtureWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private final class OriginLog: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [PasswordOrigin] = []
        func append(_ origin: PasswordOrigin) { lock.withLock { all.append(origin) } }
        var origins: [PasswordOrigin] { lock.withLock { all } }
    }

    private final class HeldPrompt {
        var held: [@MainActor (Bool) -> Void] = []
        var answer: Bool?
    }

    /// Every frame's location, from the page world, so a test can address each frame.
    private final class FrameLog: NSObject, WKScriptMessageHandler {
        var frames: [(href: String, frame: WKFrameInfo)] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let href = message.body as? String { frames.append((href, message.frameInfo)) }
        }
        func frame(port: Int, containing marker: String? = nil) -> WKFrameInfo? {
            frames.last { !$0.frame.isMainFrame && $0.frame.securityOrigin.port == port
                && marker.map($0.href.contains) != false }?.frame
        }
    }

    /// A real `Tab` (its own message handler, frame routing and chooser) on a simulated
    /// https page embedding one local TLS frame per port. The fixture answers only the
    /// local certificate itself, so no certificate exception is ever recorded.
    private func withFrameTab(ports: [Int], prompt: HeldPrompt = HeldPrompt(),
                              _ body: (Tab, FrameLog, OriginLog) async throws -> Void) async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        UserDefaults.vane.removeObject(forKey: PasswordFillGate.requiredKey)
        let tab = Tab(profileID: UUID())
        tab.challengeAnswerForTesting = { challenge in
            guard challenge.protectionSpace.host == "localhost", let trust = challenge.protectionSpace.serverTrust else { return nil }
            return (.useCredential, URLCredential(trust: trust))
        }
        let read = OriginLog()
        var reader = Passwords.Reader()
        reader.matches = { origin, _ in
            read.append(origin)
            return [.init(origin: origin, account: "ada")]
        }
        reader.password = { _, account, _ in account + "-secret" }
        reader.revision = { _, _, _ in nil }
        tab.passwordReader = reader
        let gate = PasswordFillGate(workspace: NotificationCenter(), distributed: NotificationCenter())
        gate.authenticate = { _, done in
            if let answer = prompt.answer { done(answer) } else { prompt.held.append(done) }
            return nil
        }
        tab.passwordFillGate = gate
        let log = FrameLog()
        let controller = tab.web.configuration.userContentController
        controller.add(log, contentWorld: .page, name: "vaneFrameLog")
        controller.addUserScript(WKUserScript(source: "webkit.messageHandlers.vaneFrameLog.postMessage(location.href)",
                                              injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .page))
        let window = KeyFixtureWindow(contentRect: CGRect(x: -4000, y: -4000, width: 900, height: 700),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        tab.web.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        window.contentView = tab.web
        Self.keepAwake(tab.web)
        window.orderFront(nil)
        defer {
            controller.removeScriptMessageHandler(forName: "vaneFrameLog", contentWorld: .page)
            tab.tearDown(); window.contentView = nil; window.close()
        }
        XCTAssertTrue(window.makeFirstResponder(tab.web))
        XCTAssertTrue(tab.pageHoldsKeyboard, "The fixture page must start with the keyboard")
        let frames = ports.enumerated().map { index, port in
            "<iframe id=f\(index) src='https://localhost:\(port)/' style='position:absolute;left:\(50 + index * 420)px;" +
                "top:200px;width:400px;height:300px;border:0'></iframe>"
        }.joined()
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://appstore.example.test/login")!),
                                     responseHTML: "<!doctype html><body style='margin:0'>\(frames)</body>")
        try await wait { ports.allSatisfy { log.frame(port: $0) != nil } }
        for port in ports {
            let frame = try XCTUnwrap(log.frame(port: port))
            try await wait { try await self.js(tab.web, "typeof window.__vaneLocate === 'function'", frame: frame,
                                               world: Autofill.world) as? Bool == true }
        }
        try await body(tab, log, read)
    }

    private func focusPassword(_ tab: Tab, _ frame: WKFrameInfo) async throws {
        _ = try await js(tab.web, "password.focus(); true", frame: frame)
    }

    func testRealTabRoutesAFrameLoginByWebKitsFrameOrigin() async throws {
        let (listener, port) = try await serve(Self.widget)
        defer { listener.cancel() }
        try await withFrameTab(ports: [port]) { tab, log, read in
            let frame = try XCTUnwrap(log.frame(port: port))
            let frameOrigin = PasswordOrigin(host: "localhost", port: port)
            // A focus in the frame lists the frame origin's logins, under its field.
            try await focusPassword(tab, frame)
            try await wait { tab.passwordChoice != nil }
            let choice = try XCTUnwrap(tab.passwordChoice)
            XCTAssertEqual(choice.host, "localhost")
            XCTAssertEqual(choice.port, port)
            XCTAssertEqual(read.origins, [frameOrigin], "Names are read for the frame's origin, never the page's")
            XCTAssertGreaterThan(choice.anchor.minY, 200, "Placed inside the frame, below its top in the page")

            // A script-driven sign-in in the frame is offered for the frame's origin.
            tab.closeChooser(.escape)
            _ = try await js(tab.web, "user.value = 'ada@example.test'; password.value = 'typed-secret'; true", frame: frame)
            let center = try await js(tab.web, """
                (() => { const r = signin.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
                """, frame: frame)
            let button = try XCTUnwrap(center as? [Double])
            try click(tab.web, at: CGPoint(x: 50 + button[0], y: 200 + button[1]))
            try await wait { tab.pendingSave != nil }
            let offer = try XCTUnwrap(tab.pendingSave)
            XCTAssertEqual(offer.origin, frameOrigin, "Saved under the iframe's origin")
            XCTAssertEqual(offer.page, PasswordOrigin(host: "appstore.example.test"))
            XCTAssertEqual(offer.account, "ada@example.test")
        }
    }

    func testSiblingFrameCannotCloseAnotherFramesListOrCancelItsFill() async throws {
        let (listenerA, portA) = try await serve(Self.widget)
        let (listenerB, portB) = try await serve(Self.widget)
        defer { listenerA.cancel(); listenerB.cancel() }
        let prompt = HeldPrompt()
        try await withFrameTab(ports: [portA, portB], prompt: prompt) { tab, log, _ in
            let a = try XCTUnwrap(log.frame(port: portA)), b = try XCTUnwrap(log.frame(port: portB))
            try await focusPassword(tab, a)
            try await wait { tab.passwordChoice?.port == portA }
            let target = try XCTUnwrap(tab.passwordChoice?.target)
            // A history move and a synthetic pointerdown in the sibling: both used to close it.
            _ = try await js(tab.web, """
                window.dispatchEvent(new PopStateEvent('popstate'));
                document.body.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); true
                """, frame: b)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(tab.passwordChoice?.target, target, "The sibling cannot close the other frame's list")
            // The frame's own history move still closes its own list.
            _ = try await js(tab.web, "window.dispatchEvent(new PopStateEvent('popstate')); true", frame: a)
            try await wait { tab.passwordChoice == nil }
            _ = try await js(tab.web, "password.blur(); password.focus(); true", frame: a)
            try await wait { tab.passwordChoice?.target == target }

            // A fill waiting on the system prompt survives the sibling's dismiss too.
            tab.fillChosen(host: "localhost", account: "ada", port: portA, target: target)
            try await wait { !prompt.held.isEmpty }
            _ = try await js(tab.web, "window.dispatchEvent(new PopStateEvent('popstate')); true", frame: b)
            try await Task.sleep(for: .milliseconds(300))
            prompt.held.forEach { $0(true) }
            try await wait {
                try await self.js(tab.web, "[user.value, password.value].join('|')", frame: a) as? String == "ada|ada-secret"
            }
            let sibling = try await js(tab.web, "password.value", frame: b) as? String
            XCTAssertEqual(sibling, "")
        }
    }

    func testFrameThatNavigatesToAnotherOriginBeforeTheFillGetsNothing() async throws {
        let (listenerA, portA) = try await serve(Self.widget)
        let (listenerB, portB) = try await serve(Self.widget)
        defer { listenerA.cancel(); listenerB.cancel() }
        let prompt = HeldPrompt()
        prompt.answer = true
        try await withFrameTab(ports: [portA], prompt: prompt) { tab, log, _ in
            let a = try XCTUnwrap(log.frame(port: portA))
            try await focusPassword(tab, a)
            try await wait { tab.passwordChoice?.port == portA }
            let target = try XCTUnwrap(tab.passwordChoice?.target)
            // The frame moves to another origin between the list and the choice.
            _ = try await js(tab.web, "f0.src = 'https://localhost:\(portB)/?moved'; true")
            try await wait { log.frame(port: portB, containing: "moved") != nil }
            let moved = try XCTUnwrap(log.frame(port: portB, containing: "moved"))
            try await wait { try await self.js(tab.web, "typeof window.__vaneLocate === 'function'", frame: moved,
                                               world: Autofill.world) as? Bool == true }
            tab.fillChosen(host: "localhost", account: "ada", port: portA, target: target)
            try await Task.sleep(for: .milliseconds(600))
            let values = try await js(tab.web, "[user.value, password.value].join('|')", frame: moved) as? String
            XCTAssertEqual(values, "|", "The other origin's document gets nothing meant for the first")
        }
    }
}
