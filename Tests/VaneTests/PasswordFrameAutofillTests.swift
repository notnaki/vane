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
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.navigationDelegate = trust
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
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

    private func frame(_ capture: Capture) throws -> WKFrameInfo {
        try XCTUnwrap(capture.messages.first { !$0.frame.isMainFrame }?.frame)
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out"); throw CancellationError()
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

    func testScriptDrivenFrameLoginOffersForTheFrameOriginOnly() async throws {
        let (listener, port) = try await serve(Self.widget)
        defer { listener.cancel() }
        let (web, capture) = try await fixture(port: port)
        let frame = try frame(capture)
        XCTAssertEqual(frame.securityOrigin.host, "localhost")
        XCTAssertEqual(frame.securityOrigin.port, port)
        _ = try await js(web, "user.value = 'ada@example.test'; password.value = 'typed-secret'; true", frame: frame)
        // The top page's own login is filled too; nothing in it is ever offered.
        _ = try await js(web, "topUser.value = 'top'; topPassword.value = 'top-secret'; true")
        let center = try await js(web, """
            (() => { const r = signin.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2] })()
            """, frame: frame)
        let button = try XCTUnwrap(center as? [Double])
        try click(web, at: CGPoint(x: 100 + button[0], y: 200 + button[1]))
        try await wait { capture.messages.contains { $0.body["password"] != nil } }
        let offer = try XCTUnwrap(capture.messages.first { $0.body["password"] != nil })
        XCTAssertFalse(offer.frame.isMainFrame, "The frame's own script captured its login")
        XCTAssertEqual(offer.frame.securityOrigin.host, "localhost")
        XCTAssertEqual(offer.body["account"] as? String, "ada@example.test")
        XCTAssertEqual(offer.body["password"] as? String, "typed-secret")
        XCTAssertEqual(Tab.passwordFrameOrigin(scheme: offer.frame.securityOrigin.protocol, host: offer.frame.securityOrigin.host,
                                               port: offer.frame.securityOrigin.port, isMainFrame: offer.frame.isMainFrame,
                                               page: PasswordOrigin(host: "appstore.example.test")),
                       PasswordOrigin(host: "localhost", port: port), "Saved under the iframe's origin")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(capture.messages.filter { $0.body["password"] != nil }.count, 1)
        XCTAssertFalse(capture.messages.contains { $0.frame.isMainFrame && $0.body["password"] != nil },
                       "The embedder never reports the frame's credentials, nor its own unsubmitted ones")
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
        let nonce = try XCTUnwrap(focus.body["locate"] as? String)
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
}
