import AppKit
import CoreGraphics
import WebKit
import Network
import XCTest
@testable import vane
@testable import VanePasswords

private final class PasswordFixtureReadHold: @unchecked Sendable {
    private let lock = NSLock()
    private var result: DispatchTimeoutResult?

    func record(_ result: DispatchTimeoutResult) { lock.withLock { self.result = result } }
    var completed: Bool { lock.withLock { result != nil } }
    var released: Bool { lock.withLock { result == .success } }
}

@MainActor final class PasswordAutofillTests: XCTestCase {
    private var nativeFixtureProfiles: Set<UUID> = []
    private var fixtureWallNow: () -> Date = { .now }
    private var continuationDiagnosticRecords: [String] = []
    private var continuationDiagnosticDropped = 0

    private func bufferContinuationDiagnostic(phase: String, _ state: String) {
        guard continuationDiagnosticRecords.count < 96 else {
            continuationDiagnosticDropped += 1
            return
        }
        continuationDiagnosticRecords.append("F17_CONTINUATION case=\(String(reflecting: name)) " +
            "phase=\(phase) uptime=\(ProcessInfo.processInfo.systemUptime) \(state)")
    }

    private func flushContinuationDiagnostics() {
        for record in continuationDiagnosticRecords { NativeFixtureDiagnostics.emit(record) }
        if continuationDiagnosticDropped > 0 {
            NativeFixtureDiagnostics.emit("F17_CONTINUATION case=\(String(reflecting: name)) " +
                "phase=diagnostic-overflow dropped=\(continuationDiagnosticDropped)")
        }
        continuationDiagnosticRecords.removeAll(keepingCapacity: true)
        continuationDiagnosticDropped = 0
    }
    override func tearDown() async throws {
        try await releaseNativeFixtureProfiles()
    }

    private func releaseNativeFixtureProfiles() async throws {
        let profiles = nativeFixtureProfiles
        nativeFixtureProfiles.removeAll()
        try await NativeFixtureProfileCleanup.release(profiles)
    }

    private final class Capture: NSObject, WKScriptMessageHandler {
        var messages: [[String: Any]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }
    }

    private func expectTrue(_ value: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(value, message, file: file, line: line)
    }
    private func expectFalse(_ value: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(value, message, file: file, line: line)
    }
    private func expectEqual<T: Equatable>(_ value: T, _ expected: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(value, expected, message, file: file, line: line)
    }

    private func fixture(_ html: String, url: URL = URL(string: "https://login.example.test/signin")!,
                         foreground: Bool = false,
                         present: (@MainActor (NSWindow, WKWebView) async throws -> NativeFixtureApplicationLoop)? = nil) async throws -> (WKWebView, Capture) {
        TestEnvironment.prepare()
        let app = NSApplication.shared
        WebKitStartup.prepare()
        let capture = Capture()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(capture, contentWorld: Autofill.world, name: "vanepw")
        config.userContentController.addUserScript(WKUserScript(source: Autofill.script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: Autofill.world))
        config.userContentController.addUserScript(WKUserScript(source: Autofill.shadowHint,
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        let cleanup: @MainActor @Sendable () -> Void = {
            web.stopLoading()
            config.userContentController.removeScriptMessageHandler(forName: "vanepw", contentWorld: Autofill.world)
            window.contentView = nil
            window.close()
        }
        var returned = false
        var presentationLoop: NativeFixtureApplicationLoop?
        defer { if !returned { cleanup() } }
        if foreground {
            let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
            let available = screen.visibleFrame.insetBy(dx: 20, dy: 20)
            let size = CGSize(width: min(window.frame.width, available.width),
                              height: min(window.frame.height, available.height))
            window.setFrame(CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2,
                                   width: size.width, height: size.height), display: false)
            if let present {
                presentationLoop = try await present(window, web)
            } else {
                window.makeKeyAndOrderFront(nil)
                app.activate(ignoringOtherApps: true)
            }
            try await wait(for: "document fixture to receive user interaction", diagnostics: {
                self.nativeWindowVisibilityState(window)
            }) {
                try (presentationLoop?.isReadyForInteraction() ?? true) && self.nativeContinuationReady(window, document: web)
            }
        } else {
            // DOM-only fixtures need attachment and viewport geometry, not native
            // presentation. Leave foreground ownership to the active UI task.
            window.setFrameOrigin(CGPoint(x: -4000, y: -4000))
        }
        web.loadSimulatedRequest(URLRequest(url: url),
                                 responseHTML: "<!doctype html><body><script>document.addEventListener(\"submit\",e=>e.preventDefault())</script>" + html + "</body>")
        try await wait { !web.isLoading }
        try await wait(for: "autofill bridge installation") {
            guard try await self.js(web, "typeof window.__vaneFill === 'function'", world: Autofill.world) as? Bool == true else { return false }
            guard foreground else { return true }
            return try (presentationLoop?.isReadyForInteraction() ?? true) && self.nativeContinuationReady(window, document: web)
        }
        if !foreground { addTeardownBlock { @MainActor in cleanup() } }
        returned = true
        return (web, capture)
    }

    /// Close the native loop inside the test body: XCTest cannot start teardown
    /// while NSApplication.run is still nested inside its test invocation.
    private func withDocumentFixture(_ html: String, _ body: (WKWebView, Capture) async throws -> Void) async throws {
        TestEnvironment.prepare()
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        defer { app.setActivationPolicy(policy) }
        var acquiredLoop: NativeFixtureApplicationLoop?
        var failure: (any Error)?
        do {
            let (web, capture) = try await fixture(html, foreground: true, present: { window, web in
                let loop = try await self.admitNativePresentation(window, document: web)
                acquiredLoop = loop
                return loop
            })
            _ = try XCTUnwrap(acquiredLoop)
            let window = try XCTUnwrap(web.window)
            defer {
                web.stopLoading()
                web.configuration.userContentController.removeScriptMessageHandler(forName: "vanepw", contentWorld: Autofill.world)
                window.contentView = nil
                window.close()
            }
            try await body(web, capture)
        } catch { failure = error }
        if let loop = acquiredLoop {
            do { try await loop.close() }
            catch {
                if failure == nil { failure = error }
                else { XCTFail("Document fixture AppKit loop cleanup also failed: \(error)") }
            }
        }
        if let failure { throw failure }
    }

    private struct FixtureTimeout: Error, CustomStringConvertible {
        let stage: String
        var description: String { "Password fixture timed out waiting for \(stage)" }
    }

    private struct FixtureFailure: Error, CustomStringConvertible {
        let stage: String
        let cause: Error
        let diagnostics: String
        let file: StaticString
        let line: UInt
        var description: String {
            "\(file):\(line): Failed waiting for \(stage): \(cause). \(diagnostics)"
        }
    }

    // Readiness, not a latency check: shared CI runners have taken over 5 s to install the
    // bridge, focus a field and read the Keychain (InvalidTransition is teardown noise after).
    private func wait(for stage: String = "fixture condition", file: StaticString = #filePath, line: UInt = #line,
                      timeout: Duration = .seconds(15), diagnostics: () async -> String = { "" },
                      _ condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock(), started = clock.now
        let deadline = started.advanced(by: timeout)
        let wallStarted = fixtureWallNow()
        do {
            while true {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw FixtureTimeout(stage: stage) }
                let ready = try await condition()
                try Task.checkCancellation()
                guard clock.now < deadline else { throw FixtureTimeout(stage: stage) }
                if ready { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            NativeFixtureDiagnostics.emit("\(file):\(line): Failed waiting for \(stage): \(error); " +
                "elapsedMonotonic=\(started.duration(to: clock.now)), " +
                "elapsedWallMetadata=\(fixtureWallNow().timeIntervalSince(wallStarted)); collecting native diagnostics")
            // XCTest records the thrown failure once. Recording XCTFail here too
            // obscures the original failure with a second, unexpected thrown error.
            let report = await diagnostics()
            NativeFixtureDiagnostics.emit("\(file):\(line): Failed waiting for \(stage): \(error). \(report)")
            throw FixtureFailure(stage: stage, cause: error, diagnostics: report, file: file, line: line)
        }
    }

    private func js(_ web: WKWebView, _ source: String, world: WKContentWorld = .page) async throws -> Any? {
        let data: Data? = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(source, in: nil, in: world) { result in
                do {
                    let value: Any? = try result.get()
                    guard let value else { continuation.resume(returning: nil); return }
                    continuation.resume(returning: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
                } catch { continuation.resume(throwing: error) }
            }
        }
        return try data.map { try JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }

    private func fill(_ web: WKWebView, account: String = "ada", automatic: Bool = false) async throws -> Bool {
        try await js(web, Autofill.fillJS(account: account, password: "fixture-secret", automatic: automatic),
                     world: Autofill.world) as? Bool == true
    }

    func testPasswordStepRejectsDifferentAccountAfterUsernameRemoval() async throws {
        let (web, _) = try await fixture("<form id=login><input id=user autocomplete=username></form>")
        let initial = try await fill(web)
        expectTrue(initial)
        _ = try await js(web, "login.innerHTML = '<input id=password type=password autocomplete=current-password>'")
        let wrong = try await fill(web, account: "bob", automatic: true)
        expectFalse(wrong, "The password step must preserve its own selected username")
        let correct = try await fill(web, automatic: true)
        expectTrue(correct)
        expectEqual(try await js(web, "password.value") as? String, "fixture-secret")
    }

    func testExistingFieldBecomesLoginThroughAttributeAndVisibilityChanges() async throws {
        try await withDocumentFixture("<form id=login hidden><input id=password type=text disabled></form>") { web, capture in
            let before = capture.messages.filter { $0["ready"] as? Bool == true }.count
            _ = try await js(web, "password.type='password'; password.disabled=false; login.hidden=false")
            // Observe the actual bridge notification in the admitted document context.
            try await wait { capture.messages.filter { $0["ready"] as? Bool == true }.count > before }
            XCTAssertGreaterThan(capture.messages.filter { $0["ready"] as? Bool == true }.count, before)
            expectTrue(try await fill(web))
        }
    }

    func testHiddenAndUnrelatedFieldsStayUntouched() async throws {
        let (web, _) = try await fixture("""
            <form><input id=search type=search><input id=otp autocomplete=one-time-code>
            <input id=invisible style='visibility:hidden' type=password>
            <input id=user autocomplete=username><input id=password type=password></form>
            """)
        _ = try await js(web, "password.focus()")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "[search.value,otp.value,invisible.value,user.value,password.value].join('|')") as? String,
                       "|||ada|fixture-secret")
    }

    func testFocusedSecondLoginDoesNotFillFirstLogin() async throws {
        let (web, _) = try await fixture("""
            <form><input id=firstUser autocomplete=username><input id=firstPassword type=password></form>
            <form><input id=secondUser autocomplete=username><input id=secondPassword type=password></form>
            """)
        _ = try await js(web, "secondPassword.focus()")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "[firstUser.value,firstPassword.value,secondUser.value,secondPassword.value].join('|')") as? String,
                       "||ada|fixture-secret")
    }

    func testEmbeddedSameOriginLoginFillsAndCapturesItsOwnFields() async throws {
        let (web, capture) = try await fixture("""
            <input id=decoy autocomplete=username>
            <iframe id=embedded srcdoc='<form><input id=user autocomplete=username><input id=password type=password></form>'></iframe>
            """)
        try await wait { try await self.js(web, "!!embedded.contentDocument.getElementById('password')") as? Bool == true }
        _ = try await js(web, "embedded.contentDocument.getElementById('password').focus()")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "embedded.contentDocument.getElementById('password').value") as? String, "fixture-secret")
        expectEqual(try await js(web, "decoy.value") as? String, "")
        _ = try await js(web, "embedded.contentDocument.forms[0].onsubmit=e=>e.preventDefault(); embedded.contentDocument.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] != nil } }
        expectEqual(capture.messages.last { $0["password"] != nil }?["account"] as? String, "ada")
    }

    func testSandboxedEmbeddedLoginCannotFillOrOffer() async throws {
        let (web, capture) = try await fixture("<iframe sandbox='allow-scripts' srcdoc='<form><input autocomplete=username><input type=password value=foreign></form>'></iframe>")
        try await Task.sleep(for: .milliseconds(200))
        expectFalse(try await fill(web))
        expectFalse(capture.messages.contains { $0["password"] != nil || $0["ready"] as? Bool == true })
    }

    func testReadOnlyIdentityAndNewPasswordsArePreserved() async throws {
        let (web, _) = try await fixture("<form><input autocomplete=username readonly value=ada><input id=otp autocomplete=one-time-code><input id=password type=password></form>")
        expectFalse(try await fill(web, account: "bob"))
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "otp.value") as? String, "")
        _ = try await js(web, "document.body.innerHTML='<form><input autocomplete=username><input id=newPassword type=password autocomplete=new-password></form>'")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "newPassword.value") as? String, "")
    }

    /// A site that shows, or turns what is typed into, small letters: still the same account.
    func testAnAccountInOtherCaseStillFills() async throws {
        for user in ["readonly value=ada", "oninput='this.value=this.value.toLowerCase()'"] {
            let (web, _) = try await fixture("<form><input id=user autocomplete=username \(user)><input id=password type=password></form>")
            expectTrue(try await fill(web, account: "Ada"), user)
            expectEqual(try await js(web, "user.value + ' ' + password.value") as? String, "ada fixture-secret", user)
        }
    }

    func testFillRefusesADocumentFromAnotherOrigin() async throws {
        let (web, _) = try await fixture("<form><input autocomplete=username><input id=password type=password></form>")
        let other = PasswordOrigin(host: "other.example.test")
        expectFalse(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: other),
                                 world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "password.value") as? String, "")
        let own = PasswordOrigin(host: "login.example.test")
        expectTrue(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: own),
                                world: Autofill.world) as? Bool == true)
    }

    /// A document that set document.domain shares its DOM with sibling hosts that did the
    /// same, so it is not filled.
    func testFillRefusesADocumentThatSetDocumentDomain() async throws {
        let (web, _) = try await fixture("<form><input autocomplete=username><input id=password type=password></form>")
        let own = PasswordOrigin(host: "login.example.test")
        expectTrue(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: own),
                                world: Autofill.world) as? Bool == true)
        _ = try await js(web, "password.value = ''; document.domain = 'example.test'; document.domain")
        expectEqual(try await js(web, "document.domain") as? String, "example.test")
        expectFalse(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: own),
                                 world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    /// Nor does such a document open the list, so nothing asks to unlock for a fill
    /// that would be refused.
    func testADocumentThatSetDocumentDomainOpensNoList() async throws {
        let (web, capture) = try await fixture("""
            <form><input id=user autocomplete=username><input id=password type=password></form>
            <button id=elsewhere>Elsewhere</button>
            """)
        let opened = { capture.messages.filter { $0["focus"] as? Bool == true }.count }
        _ = try await js(web, "password.focus()")
        try await wait(for: "focus to open the list") { opened() == 1 }
        _ = try await js(web, "elsewhere.focus(); password.focus()")
        try await wait(for: "a second focus to open it again") { opened() == 2 }
        _ = try await js(web, "elsewhere.focus(); document.domain = 'example.test'; password.focus()")
        try await Task.sleep(for: .milliseconds(300))
        expectEqual(opened(), 2)
    }

    /// Placement answers only a message the browser delivered from another frame, not a
    /// MessageEvent the page constructed and dispatched itself.
    func testPlacementIgnoresAPageDispatchedMessage() async throws {
        let (web, capture) = try await fixture("<iframe id=embedded style='width:200px;height:100px' srcdoc='<p>frame</p>'></iframe>")
        try await wait { try await self.js(web, "!!embedded.contentWindow && embedded.contentDocument.readyState === 'complete'") as? Bool == true }
        let nonce = Tab.passwordFrameNonce()
        _ = try await js(web, Autofill.armPlacementJS(nonce: nonce), world: Autofill.world)
        _ = try await js(web, "window.dispatchEvent(new MessageEvent('message', { data: { vanePasswordFrame: '\(nonce)' }, source: embedded.contentWindow })); true")
        try await Task.sleep(for: .milliseconds(200))
        expectFalse(capture.messages.contains { $0["frameRect"] != nil })
        _ = try await js(web, "embedded.contentWindow.eval(\"top.postMessage({ vanePasswordFrame: '\(nonce)' }, '*')\"); true")
        try await wait { capture.messages.contains { $0["frameRect"] as? String == nonce } }
    }

    /// Uploaded HTML served with `Content-Security-Policy: sandbox` keeps its site's URL but
    /// not its origin: Fill Password from the menu must not hand it that site's secret.
    func testFillRefusesAMainFrameSandboxedByItsServer() async throws {
        // The same page without the header fills, so the refusal is the sandbox's doing.
        expectTrue(try await fillServed(csp: nil))
        expectFalse(try await fillServed(csp: "sandbox allow-scripts allow-forms"))
    }

    private func fillServed(csp: String?) async throws -> Bool {
        TestEnvironment.prepare()
        WebKitStartup.prepare()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: Autofill.script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Autofill.world))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(CGPoint(x: -4000, y: -4000))     // attached for geometry, never shown
        window.contentView = web
        defer { window.contentView = nil; window.close() }
        let url = URL(string: "https://login.example.test/upload.html")!
        var headers = ["Content-Type": "text/html"]
        headers["Content-Security-Policy"] = csp
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
        web.loadSimulatedRequest(URLRequest(url: url), response: response,
            responseData: Data("<form><input autocomplete=username><input id=password type=password></form>".utf8))
        try await wait { !web.isLoading }
        let own = PasswordOrigin(host: "login.example.test")
        let filled = try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", origin: own),
                                  world: Autofill.world) as? Bool == true
        let value = try await js(web, "password.value") as? String
        XCTAssertEqual(filled, value == "fixture-secret")
        return filled
    }

    func testSelectedAccountContinuesAcrossUsernameNavigation() async throws {
        try await withNativeContinuationFixture(origin: PasswordOrigin(host: "login.example.test")) { tab, origin in
            tab.web.loadSimulatedRequest(URLRequest(url: origin.url.appendingPathComponent("username")),
                responseHTML: "<form><input id=user autocomplete=username></form>")
            try await wait { !tab.web.isLoading }
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await self.js(tab.web, "user.value") as? String == "bob" }
            let admitRequest = try await submitUsername(tab, origin: origin)
            try admitRequest()
            tab.web.loadSimulatedRequest(URLRequest(url: origin.url.appendingPathComponent("password")),
                responseHTML: "<form><input id=password type=password autocomplete=current-password></form>")
            try await wait { !tab.web.isLoading }
            try await wait { try await self.js(tab.web, "password.value") as? String == "bob-secret" }
            _ = try await js(tab.web, "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
            try await Task.sleep(for: .milliseconds(100))
            expectTrue(tab.pendingSave == nil, "An unchanged saved password must not create a save prompt")
        }
    }

    /// These tests exercise an owned user-interaction context, not pixel coverage.
    /// AppKit's occlusion getter can remain stale after activation; retain it in
    /// diagnostics rather than making it an extra credential-authorization gate.
    /// https://github.com/flutter/flutter/commit/272fe23e0e32d63fa6c34dbf9659411dcfabb970
    private func nativeContinuationReady(_ window: NSWindow, document: NSView) -> Bool {
        let app = NSApplication.shared, running = NSRunningApplication.current
        return app.isRunning && running.isFinishedLaunching && app.isActive &&
            !app.isHidden && !running.isHidden && app.keyWindow === window &&
            window.isKeyWindow && window.isVisible && !window.isMiniaturized &&
            window.isOnActiveSpace && window.alphaValue > 0 &&
            NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) } &&
            window.contentView === document && document.window === window &&
            !document.isHiddenOrHasHiddenAncestor && document.bounds.width > 0 && document.bounds.height > 0
    }

    private func admitNativePresentation(_ window: NSWindow, document: NSView,
                                         launchReadiness: @escaping @MainActor @Sendable () -> Bool = { true },
                                         afterPresentation: @escaping @MainActor @Sendable () -> Void = {}) async throws -> NativeFixtureApplicationLoop {
        // Activation is asynchronous. Bind the existing launch admission to the
        // exact visible owner, including recovery after window presentation.
        try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory,
            beforeHeartbeat: {
                window.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)
                afterPresentation()
            }, launchReadiness: {
                // A declined one-shot activation would otherwise hold readiness
                // false for the whole budget. Every caller is a pre-action wait.
                let ready = self.nativeContinuationReady(window, document: document)
                if !ready { reassertForeground(window) }
                return ready && launchReadiness()
            })
    }

    /// One bounded scalar record per admission/idle sample; no WindowServer probes.
    private func emitNativeContinuationReadiness(_ window: NSWindow, document: NSView, stage: StaticString) {
        let app = NSApplication.shared, running = NSRunningApplication.current
        bufferContinuationDiagnostic(phase: "owner-\(stage)",
              "window=\(ObjectIdentifier(window)), document=\(ObjectIdentifier(document)), " +
              "stage=\(stage), ready=\(nativeContinuationReady(window, document: document)), " +
              "appRunning=\(app.isRunning), finishedLaunching=\(running.isFinishedLaunching), active=\(app.isActive), " +
              "appHidden=\(app.isHidden), runningHidden=\(running.isHidden), exactKey=\(app.keyWindow === window), " +
              "windowKey=\(window.isKeyWindow), windowVisible=\(window.isVisible), miniaturized=\(window.isMiniaturized), " +
              "activeSpace=\(window.isOnActiveSpace), alphaPositive=\(window.alphaValue > 0), " +
              "onScreen=\(NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) }), " +
              "ownsContent=\(window.contentView === document), attached=\(document.window === window), " +
              "viewHidden=\(document.isHiddenOrHasHiddenAncestor), " +
              "positiveBounds=\(document.bounds.width > 0 && document.bounds.height > 0), " +
              "appOcclusion=\(app.occlusionState.rawValue), windowOcclusion=\(window.occlusionState.rawValue)")
    }

    private func withNativeContinuationFixture(origin: PasswordOrigin = PasswordOrigin(host: "continuation.example.test"),
                                                launchReadiness: @escaping @MainActor @Sendable () -> Bool = { true },
                                                afterPresentation: @escaping @MainActor @Sendable () -> Void = {},
                                                afterLoopAdmission: @escaping @MainActor @Sendable () -> Void = {},
                                                _ body: (Tab, PasswordOrigin) async throws -> Void) async throws {
        continuationDiagnosticRecords.removeAll(keepingCapacity: true)
        continuationDiagnosticDropped = 0
        // Emit only after body assertions, document teardown and loop join. Keep
        // diagnostic I/O outside username admission and the navigation outcome.
        defer { flushContinuationDiagnostics() }
        TestEnvironment.prepare()
        let profile = UUID()
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        expectTrue(Passwords.save(origin: origin, account: "bob", password: "bob-secret", profileID: profile))
        expectTrue(Passwords.save(origin: origin, account: "ada", password: "ada-secret", profileID: profile))
        nativeFixtureProfiles.insert(profile)
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        defer { app.setActivationPolicy(previousPolicy) }
        var acquiredLoop: NativeFixtureApplicationLoop?
        var fixtureError: (any Error)?
        do {
            let tab = Tab(profileID: profile)
            // These fixtures exercise credential documents, not trackpad history.
            // The normal browser enables swipe snapshots; WebKit takes those
            // synchronously through WindowServer when adding a history item.
            tab.web.allowsBackForwardNavigationGestures = false
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { tab.tearDown(); window.close() }
            window.contentView = tab.web
            // The account list opens only for a page that holds the keyboard.
            window.makeFirstResponder(tab.web)
            let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "A native account-selection fixture needs a display")
            let available = screen.visibleFrame.insetBy(dx: 20, dy: 20)
            let size = CGSize(width: min(window.frame.width, available.width),
                              height: min(window.frame.height, available.height))
            // Fit the complete decorated window, not just its content rectangle.
            window.setFrame(CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2,
                                   width: size.width, height: size.height), display: false)
            let loop: NativeFixtureApplicationLoop
            do {
                loop = try await admitNativePresentation(window, document: tab.web,
                    launchReadiness: launchReadiness, afterPresentation: afterPresentation)
            } catch {
                // Name the readiness getter that held a failed launch admission.
                emitNativeContinuationReadiness(window, document: tab.web, stage: "admission-failed")
                NativeFixtureDiagnostics.emit("Native continuation admission failed: \(error). " +
                    nativeWindowVisibilityState(window))
                throw error
            }
            acquiredLoop = loop
            afterLoopAdmission()
            // These fixtures choose native account rows. Establish that user-facing
            // context once, before loading; individual navigations must stand alone.
            let web = tab.web
            try await wait(for: "native continuation fixture to receive user interaction", diagnostics: {
                let running = NSRunningApplication.current
                let openValue = UserDefaults.standard.object(forKey: "NSOpen")
                let openAbsentOrEmpty = openValue == nil || (openValue as? String)?.isEmpty == true ||
                    (openValue as? [Any])?.isEmpty == true
                return "appActive=\(app.isActive), windowKey=\(window.isKeyWindow), windowVisible=\(window.isVisible), " +
                    "windowOcclusion=\(window.occlusionState.rawValue), onScreen=\(NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) }), " +
                    "priorPolicy=\(previousPolicy.rawValue), requestedPolicy=\(NSApplication.ActivationPolicy.accessory.rawValue), " +
                    "appPolicy=\(app.activationPolicy().rawValue), runningPolicy=\(running.activationPolicy.rawValue), " +
                    "runningActive=\(running.isActive), finishedLaunching=\(running.isFinishedLaunching), appRunning=\(app.isRunning), " +
                    "appDelegateNil=\(app.delegate == nil), NSOpenAbsentOrEmpty=\(openAbsentOrEmpty), " +
                    "isOnActiveSpace=\(window.isOnActiveSpace), isMiniaturized=\(window.isMiniaturized), " +
                    "viewsNeedDisplay=\(window.viewsNeedDisplay), contentNeedsLayout=\(web.needsLayout), " +
                    "contentNeedsDisplay=\(web.needsDisplay), alphaPositive=\(window.alphaValue > 0), " +
                    self.nativeWindowVisibilityState(window)
            }) {
                // The owned AppKit loop supplies event dispatch and deferred drawing.
                try loop.isReadyForInteraction() && nativeContinuationReady(window, document: web)
            }
            emitNativeContinuationReadiness(window, document: web, stage: "admission")
            try await body(tab, origin)
        } catch { fixtureError = error }
        if let loop = acquiredLoop {
            do { try await loop.close() }
            catch {
                if fixtureError == nil { fixtureError = error }
                else { XCTFail("Native continuation AppKit loop join also failed: \(error)") }
            }
        }
        if let fixtureError { throw fixtureError }
    }

    /// Failure-only scalar metadata: no window names, titles, images, or display mutations.
    private func nativeWindowVisibilityState(_ window: NSWindow) -> String {
        let app = NSApplication.shared, running = NSRunningApplication.current
        let owned = app.orderedWindows
        let ownedRows = owned.prefix(16).map { candidate in
            "appKitNumber=\(candidate.windowNumber), level=\(candidate.level.rawValue), " +
                "visible=\(candidate.isVisible), key=\(candidate.isKeyWindow), " +
                "occlusion=\(candidate.occlusionState.rawValue), alpha=\(candidate.alphaValue)"
        }.joined(separator: "; ")
        let application = "appHidden=\(app.isHidden), runningHidden=\(running.isHidden), " +
            "appOcclusion=\(app.occlusionState.rawValue), " +
            "frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier.description ?? "unavailable"), " +
            "ownAppKitWindowNumber=\(window.windowNumber), ownWindowLevel=\(window.level.rawValue), " +
            "ownWindowOrderedIndex=\(window.orderedIndex), parentAppKitWindowNumber=\(window.parent?.windowNumber.description ?? "none"), " +
            "tabbedWindowCount=\(window.tabbedWindows?.count ?? 0), " +
            "orderedAppWindowCount=\(owned.count), orderedAppWindows=[\(ownedRows)]"
        guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else {
            return application + ", processOwnedWindowServerRows=unavailable, particularWindowCorrelation=UNKNOWN"
        }
        func number(_ row: [String: Any], _ key: CFString) -> NSNumber? { row[key as String] as? NSNumber }
        func bounds(_ row: [String: Any]) -> CGRect? {
            guard let dictionary = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: dictionary as CFDictionary)
        }
        func state(_ row: [String: Any]) -> String {
            let rectangle = bounds(row).map { "\($0.origin.x),\($0.origin.y),\($0.width),\($0.height)" } ?? "unavailable"
            return "id=\(number(row, kCGWindowNumber)?.description ?? "unavailable"), " +
                "pid=\(number(row, kCGWindowOwnerPID)?.description ?? "unavailable"), " +
                "layer=\(number(row, kCGWindowLayer)?.description ?? "unavailable"), bounds=\(rectangle), " +
                "alpha=\(number(row, kCGWindowAlpha)?.description ?? "unavailable"), " +
                "onscreen=\(number(row, kCGWindowIsOnscreen)?.description ?? "unavailable")"
        }
        let processID = ProcessInfo.processInfo.processIdentifier
        let processRows = rows.filter { number($0, kCGWindowOwnerPID)?.int32Value == processID }
        let serverRows = processRows.prefix(16).map(state).joined(separator: "; ")
        return application + ", processOwnedWindowServerRowCount=\(processRows.count), " +
            "particularWindowCorrelation=UNKNOWN, processOwnedWindowServerRows=[\(serverRows)]"
    }

    private func continuationLoadState(_ tab: Tab, web: WKWebView, requestedURL: URL) -> String {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        var process: NativeFixtureDiagnostics.Identity?
        if web.responds(to: selector) {
            typealias Getter = @convention(c) (AnyObject, Selector) -> Int32
            let pid = unsafeBitCast(web.method(for: selector), to: Getter.self)(web, selector)
            process = NativeFixtureDiagnostics.identity(pid)
        }
        let native = process.map {
            "contentPID=\($0.pid), contentStart=\($0.start), contentPath=\($0.path), contentState=\($0.state)"
        } ?? "contentIdentity=unavailable"
        return "requested=\(requestedURL.absoluteString), webURL=\(web.url?.absoluteString ?? "nil"), " +
            "tabCurrentURL=\(tab.currentURL?.absoluteString ?? "nil"), " +
            "historyURL=\(web.backForwardList.currentItem?.url.absoluteString ?? "nil"), " +
            "loading=\(web.isLoading), progress=\(web.estimatedProgress), tabLoading=\(tab.loading), " +
            "suspended=\(tab.suspended), recovery=\(tab.needsRecovery), " + native
    }

    #if DEBUG
    @MainActor private final class NavigationStages {
        private var events: [Tab.NavigationStageEvent] = []
        private var dropped = 0

        func append(_ event: Tab.NavigationStageEvent) {
            guard events.count < 48 else { dropped += 1; return }
            events.append(event)
        }

        func snapshot(expected: ObjectIdentifier) -> String {
            var tokens: [Tab.NavigationStageIdentity: Int] = [.navigation(expected): 1]
            let records = events.map { event in
                let token: String
                if let identity = event.identity {
                    if tokens[identity] == nil { tokens[identity] = tokens.count + 1 }
                    token = "object#\(tokens[identity]!)"
                } else { token = "no-object" }
                return "\(event.stage)(\(token), \(event.detail))"
            }
            return "expected=object#1, events=[\(records.joined(separator: "; "))], dropped=\(dropped)"
        }
    }
    #endif

    private func loadContinuationPage(_ tab: Tab, origin: PasswordOrigin, path: String, html: String,
                                      beforeRequest: (@MainActor () throws -> Void)? = nil) async throws {
        let web = tab.web, url = origin.url.appendingPathComponent(path)
        let started = Date.now
        #if DEBUG
        let stages = NavigationStages()
        let previousObserver = tab.navigationStageObserver
        tab.navigationStageObserver = { [weak self, weak stages] event in
            previousObserver?(event)
            stages?.append(event)
            self?.bufferContinuationDiagnostic(phase: "navigation-\(event.stage)",
                "path=\(path) identity=\(String(describing: event.identity)) \(event.detail)")
        }
        defer { tab.navigationStageObserver = previousObserver }
        #endif
        let before = continuationLoadState(tab, web: web, requestedURL: url)
        #if DEBUG
        let documentScope = Tab.UsernameStepScope(tab: tab, web: web).document.uuidString
        #else
        let documentScope = "unavailable"
        #endif
        bufferContinuationDiagnostic(phase: "sdk-request-document-before-guard",
            "path=\(path) tab=\(tab.id) web=\(ObjectIdentifier(web)) " +
                "documentScope=\(documentScope) state={\(before)}")
        if let window = web.window {
            emitNativeContinuationReadiness(window, document: web, stage: "sdk-request-before-guard")
        } else {
            bufferContinuationDiagnostic(phase: "owner-sdk-request-before-guard",
                "path=\(path) web=\(ObjectIdentifier(web)) window=nil ready=false")
        }
        try beforeRequest?()
        let navigationID = ObjectIdentifier(web.loadSimulatedRequest(URLRequest(url: url), responseHTML: html))
        let after = continuationLoadState(tab, web: web, requestedURL: url)
        bufferContinuationDiagnostic(phase: "sdk-request-returned",
            "path=\(path) navigation=\(navigationID) state={\(after)}")
        try await wait(for: "continuation document \(path) to finish loading", diagnostics: {
            #if DEBUG
            NativeFixtureDiagnostics.emit("continuation callback stages: " + stages.snapshot(expected: navigationID))
            NativeFixtureDiagnostics.emit("continuation observer ownership: delegateIsTab=\(web.navigationDelegate === tab), currentView=\(tab.existingWeb === web), observerInstalled=\(tab.navigationStageObserver != nil)")
            #endif
            let state = "before={\(before)}; returnedNavigation=\(navigationID); after={\(after)}; " +
                "timeout={\(continuationLoadState(tab, web: web, requestedURL: url))}"
            NativeFixtureDiagnostics.emit("continuation document \(path) cached state before sampling: " + state)
            return state + "; " + (await NativeFixtureDiagnostics.failureReport(for: web))
        }) {
            return !web.isLoading
        }
        if Date.now.timeIntervalSince(started) >= 0.5 {
            print("Continuation fixture \(path) loaded in \(Date.now.timeIntervalSince(started))s")
        }
    }

    private func submitUsername(_ tab: Tab, origin: PasswordOrigin,
                                script: String = "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()") async throws -> @MainActor () throws -> Void {
        #if DEBUG
        return try await awaitSubmittedUsernameProcessing(tab, origin: origin, script: script)
        #else
        // Release product builds expose no fixture boundary. Preserve this existing,
        // unqualified release-test setup; the processed-ACK repair is for DEBUG CI.
        _ = try await js(tab.web, script)
        try await Task.sleep(for: .milliseconds(100))
        return {}
        #endif
    }

    private func submitUsernameAndLoadPassword(_ tab: Tab, origin: PasswordOrigin, identity: String = "",
                                               beforeNavigation: (() -> Void)? = nil) async throws {
        let admitRequest = try await submitUsername(tab, origin: origin)
        try await loadContinuationPage(tab, origin: origin, path: "password",
            html: "<form>" + identity + "<input id=password type=password autocomplete=current-password></form>",
            beforeRequest: {
                try admitRequest()
                beforeNavigation?()
            })
    }

    #if DEBUG
    @MainActor private final class UsernameSubmissionReceipt {
        let scope: Tab.UsernameStepScope
        var request: UUID?
        var processed: Bool?
        var discarded = false
        var duplicate = false
        var evaluation: Result<Void, Error>?

        init(scope: Tab.UsernameStepScope) { self.scope = scope }

        func observe(_ event: Tab.UsernameStepEvent) {
            guard event.scope == scope else { return }
            switch event.phase {
            case .received:
                if request == nil { request = event.request }
                else if request != event.request { duplicate = true }
            case .processed(let allowed):
                if event.request == request { processed = allowed }
            case .discarded:
                if event.request == request { discarded = true }
            }
        }

        var diagnostics: String {
            "received=\(request != nil), processed=\(processed.map(String.init) ?? "absent"), " +
                "discarded=\(discarded), duplicate=\(duplicate), evaluationReturned=\(evaluation != nil)"
        }
    }

    private func awaitSubmittedUsernameProcessing(_ tab: Tab, origin: PasswordOrigin, script: String) async throws -> @MainActor () throws -> Void {
        // One prerequisite budget includes foreground admission, DOM submission,
        // JavaScript completion and actual native processing. A late true is rejected.
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(5))
        let web = tab.web, window = try XCTUnwrap(web.window)
        let outgoingURL = try XCTUnwrap(web.url)
        let scope = Tab.UsernameStepScope(tab: tab, web: web)
        let receipt = UsernameSubmissionReceipt(scope: scope)
        func currentDocument() -> Bool {
            tab.existingWeb === web && Tab.UsernameStepScope(tab: tab, web: web) == scope &&
                web.url == outgoingURL && tab.currentURL == outgoingURL &&
                PasswordOrigin(url: outgoingURL) == origin && !web.isLoading
        }
        func checkDeadline() throws {
            try Task.checkCancellation()
            guard clock.now < deadline else {
                bufferContinuationDiagnostic(phase: "username-processing-timeout", receipt.diagnostics)
                emitNativeContinuationReadiness(window, document: web, stage: "username-processing-timeout")
                throw FixtureTimeout(stage: "submitted username native processing: " + receipt.diagnostics)
            }
            guard currentDocument() else {
                throw FixtureTimeout(stage: "submitted username outgoing document changed: " + receipt.diagnostics)
            }
        }
        try checkDeadline()
        // Foreground ownership can change after account selection. Re-admit only
        // this still-attached document before its action, within the same budget.
        if !nativeContinuationReady(window, document: web),
           window.contentView === web, web.window === window {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        while true {
            try checkDeadline()
            if nativeContinuationReady(window, document: web) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let previous = tab.usernameStepBoundary
        tab.usernameStepBoundary = { [weak receipt] event, delivery in
            receipt?.observe(event)
            if let previous { previous(event, delivery) }
            else { delivery?() }
        }
        defer { tab.usernameStepBoundary = previous }
        try checkDeadline()
        emitNativeContinuationReadiness(window, document: web, stage: "username-submit")
        // A callback result acknowledges evaluation, not native message processing.
        // Keep it independently bounded and require both before requesting navigation.
        web.evaluateJavaScript("""
            (function () {
                if (document.readyState !== 'complete') throw new Error('Username document is not ready');
                \(script)
            })()
            """, in: nil, in: .page) { [weak receipt] result in
                receipt?.evaluation = result.map { _ in () }
            }
        var requestedProcessingReadmission = false
        while true {
            try checkDeadline()
            if let evaluation = receipt.evaluation { try evaluation.get() }
            if receipt.discarded || receipt.duplicate {
                throw FixtureTimeout(stage: "submitted username receipt rejected: " + receipt.diagnostics)
            }
            // `false` is a genuine processed denial, never the initial absent ACK.
            if receipt.evaluation != nil, receipt.processed != nil {
                if !nativeContinuationReady(window, document: web), !requestedProcessingReadmission,
                   window.contentView === web, web.window === window {
                    requestedProcessingReadmission = true
                    window.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                guard nativeContinuationReady(window, document: web) else {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                bufferContinuationDiagnostic(phase: "username-processing-admitted",
                    "tab=\(tab.id) web=\(ObjectIdentifier(web)) documentScope=\(scope.document) " +
                        receipt.diagnostics)
                // Recheck at the actual SDK request, across the async return and
                // failure-state getters, without starting another prerequisite budget.
                return {
                    try checkDeadline()
                    guard self.nativeContinuationReady(window, document: web) else {
                        throw FixtureTimeout(stage: "submitted username presentation owner changed")
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    #endif

    func testSelectedAccountCannotContinueIntoDifferentHiddenOrReadOnlyIdentity() async throws {
        for identity in ["<input type=hidden autocomplete=username value=ada>",
                         "<input readonly autocomplete=username value=ada>"] {
            try await withNativeContinuationFixture { tab, origin in
                try await loadContinuationPage(tab, origin: origin, path: "username",
                    html: "<form><input id=user autocomplete=username></form>")
                tab.fillChosen(host: origin.host, account: "bob")
                try await wait { try await js(tab.web, "user.value") as? String == "bob" }
                try await submitUsernameAndLoadPassword(tab, origin: origin, identity: identity)
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "password.value") as? String, "")
            }
        }
    }

    func testFullFormSelectionCannotAuthorizeUnrelatedUsernameStep() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "login",
                html: "<form><input id=user autocomplete=username><input id=password type=password></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await js(tab.web, "password.value") as? String == "bob-secret" }
            _ = try await js(tab.web, "document.body.innerHTML='<form><input autocomplete=username value=bob></form>'")
            try await submitUsernameAndLoadPassword(tab, origin: origin)
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await js(tab.web, "password.value") as? String, "")
        }
    }

    func testEmbeddedSelectionCannotAuthorizeMainDocumentUsernameStep() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "login", html:
                "<iframe id=embedded srcdoc='<form><input id=user autocomplete=username></form>'></iframe>")
            try await wait(for: "embedded username DOM") {
                try await js(tab.web, "!!embedded.contentDocument.getElementById('user')") as? Bool == true
            }
            _ = try await js(tab.web, "embedded.contentDocument.getElementById('user').focus()")
            // The child DOM can exist before discovery installs its isolated-world context.
            // A native row cannot be picked until the bridge and its account list are ready.
            var embeddedTarget = ""
            try await wait(for: "isolated-world embedded username target") {
                embeddedTarget = try await js(tab.web, """
                    (function () {
                        var raw = window.__vaneAnchor && window.__vaneAnchor();
                        var anchor = raw && JSON.parse(raw);
                        return anchor && anchor.target || '';
                    })()
                    """, world: Autofill.world) as? String ?? ""
                return !embeddedTarget.isEmpty
            }
            // Request a fresh chooser after discovery, including when the original focus
            // happened before its listener existed. Await metadata before choosing the row.
            tab.closeChooser(.escape)
            _ = try await js(tab.web, "var field=embedded.contentDocument.getElementById('user'); field.blur(); field.focus()")
            try await wait(for: "native embedded-account chooser") {
                tab.passwordChoice?.target == embeddedTarget && tab.passwordChoice?.accounts.contains("bob") == true
            }
            let choice = try XCTUnwrap(tab.passwordChoice)
            let target = try XCTUnwrap(choice.target)
            let web = tab.web, profile = tab.profileID, outgoingURL = web.url
            #if DEBUG
            let scope = Tab.UsernameStepScope(tab: tab, web: web)
            #endif
            let useKey = origin.key(account: "bob")
            XCTAssertNil(Passwords.lastUsed(profileID: profile)[useKey],
                         "A fresh profile must have no receipt before its only explicit fill")
            tab.fillChosen(host: choice.host, account: "bob", port: choice.port, target: target)
            try await wait(for: "explicitly chosen account to fill the embedded username") {
                let snapshot = try await js(web, """
                    (() => {
                        const frame = document.getElementById('embedded');
                        const child = frame && frame.contentDocument;
                        const user = child && child.getElementById('user');
                        const raw = window.__vaneAnchor && window.__vaneAnchor();
                        const anchor = raw && JSON.parse(raw);
                        return {filled: !!(frame && frame.isConnected && user && user.isConnected &&
                            user.ownerDocument === child && user.value === 'bob'),
                            target: anchor && anchor.target || ''};
                    })()
                    """, world: Autofill.world) as? [String: Any]
                var sameDocument = tab.existingWeb === web && tab.profileID == profile &&
                    web.url == outgoingURL && tab.currentURL == outgoingURL
                #if DEBUG
                sameDocument = sameDocument && Tab.UsernameStepScope(tab: tab, web: web) == scope
                #endif
                guard sameDocument else { throw FixtureTimeout(stage: "explicit fill outgoing scope changed") }
                let domAndTarget = snapshot?["filled"] as? Bool == true && snapshot?["target"] as? String == target
                let receipt = Passwords.lastUsed(profileID: profile)[useKey] != nil
                let ready = domAndTarget && receipt
                return ready
            }
            _ = try await js(tab.web, "document.body.innerHTML='<form><input autocomplete=username value=bob></form>'")
            try await submitUsernameAndLoadPassword(tab, origin: origin)
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await js(tab.web, "password.value") as? String, "")
        }
    }

    func testReplacementUsernameFormCannotReuseExplicitSelection() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await js(tab.web, "user.value") as? String == "bob" }
            _ = try await js(tab.web, "document.body.innerHTML='<form><input autocomplete=username value=bob></form>'")
            try await submitUsernameAndLoadPassword(tab, origin: origin)
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await js(tab.web, "password.value") as? String, "")
        }
    }

    func testRevokedContinuationCannotReadOrFillAfterDelayedPasswordService() async throws {
        for delaySecret in [false, true] {
            try await exerciseRevokedContinuation(delaySecret: delaySecret)
        }
    }

    private func finishOwnedPasswordRead(_ release: DispatchSemaphore, after primary: Error? = nil) async throws {
        release.signal()
        // Cancellation must not skip the actual service-lane barrier. This owned
        // unstructured task is deliberately uncancelled and always awaited/joined.
        let drain = Task { @MainActor in try await Passwords.flushPendingOperations() }
        do { try await drain.value }
        catch {
            if let primary {
                XCTFail("Owned password-read cleanup also failed: \(error)")
                throw primary
            }
            throw error
        }
        if let primary { throw primary }
        try Task.checkCancellation()
    }

    private func exerciseRevokedContinuation(delaySecret: Bool) async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await js(tab.web, "user.value") as? String == "bob" }
            let entered = expectation(description: delaySecret ? "secret read started" : "metadata read started")
            let release = DispatchSemaphore(value: 0)
            let readHold = PasswordFixtureReadHold()
            defer { release.signal() }
            var reader = tab.passwordReader
            let matches = reader.matches, password = reader.password
            if delaySecret {
                reader.password = { origin, account, profile in
                    entered.fulfill()
                    readHold.record(release.wait(timeout: .now() + 3))
                    return try password(origin, account, profile)
                }
            } else {
                reader.matches = { origin, profile in
                    entered.fulfill()
                    readHold.record(release.wait(timeout: .now() + 3))
                    return try matches(origin, profile)
                }
                reader.password = { origin, account, profile in
                    XCTFail("A replaced continuation must not read a secret after metadata returns")
                    return try password(origin, account, profile)
                }
            }
            tab.passwordReader = reader
            try await submitUsernameAndLoadPassword(tab, origin: origin)
            await fulfillment(of: [entered], timeout: 2)
            do {
                // The password target remains live, but another form submits a username
                // without a choice while its earlier continuation read is pending.
                let admitRelease = try await submitUsername(tab, origin: origin, script: """
                    document.body.insertAdjacentHTML('beforeend','<form id=other><input autocomplete=username value=bob></form>');
                    other.onsubmit=e=>e.preventDefault(); other.requestSubmit();
                    """)
                guard !readHold.completed else {
                    throw FixtureTimeout(stage: "password-service read no longer held at actual release")
                }
                try admitRelease()
                release.signal()
                try await Passwords.flushPendingOperations()
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "password.value") as? String, "")
            } catch {
                try await finishOwnedPasswordRead(release, after: error)
                throw error
            }
            // Join the held read even if an adversarial control stopped at its
            // unmet prerequisite; never leave it to race fixture/profile teardown.
            try await finishOwnedPasswordRead(release)
            XCTAssertTrue(readHold.released, "The controlled service wait must be signalled rather than expiring")
        }
    }

    func testUsernameInputHandlerCannotRedirectSecretIntoHiddenPassword() async throws {
        let (web, _) = try await fixture("""
            <form><input id=user autocomplete=username><input id=password type=password></form>
            <script>user.addEventListener('input',()=>{ password.style.visibility='hidden'; });</script>
            """)
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testOpacityHiddenLoginAndOTPDoNotReceiveCredentials() async throws {
        let (web, _) = try await fixture("""
            <form style='opacity:0'><input autocomplete=username><input id=hiddenPassword type=password></form>
            <form><input id=code autocomplete=one-time-code><input id=password type=password></form>
            """)
        _ = try await js(web, "password.focus()")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "[hiddenPassword.value,code.value,password.value].join('|')") as? String,
                    "||fixture-secret")
    }

    func testNavigationCannotReuseOldDocumentTarget() async throws {
        let (web, _) = try await fixture("<form><input type=password></form>")
        let raw = try await js(web, "window.__vaneAnchor()", world: Autofill.world) as? String
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(raw?.data(using: .utf8))) as? [String: Any])
        let target = try XCTUnwrap(body["target"] as? String)
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://login.example.test/next")!),
                                 responseHTML: "<form><input id=password type=password></form>")
        try await wait { !web.isLoading }
        expectFalse(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target), world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testNativeBridgeKeepsProfilesPrivateBrowsingAndOriginsIsolated() async throws {
        TestEnvironment.prepare()
        let httpsOnly = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        defer { HTTPSOnly.enabled = httpsOnly }
        let profile = UUID(), otherProfile = UUID()
        let origin = PasswordOrigin(host: "isolation.example.test")
        defer { Passwords.deleteAll(profileID: profile) }
        try TestEnvironment.requireKeychain()
        expectTrue(Passwords.save(origin: origin, account: "ada", password: "owned-secret", profileID: profile))
        let cases: [(UUID, Bool, String, String)] = [
            (profile, false, "https://isolation.example.test/", "owned-secret"),
            (otherProfile, false, "https://isolation.example.test/", ""),
            (profile, true, "https://isolation.example.test/", ""),
            (profile, false, "http://isolation.example.test/", ""),
            (profile, false, "https://isolation.example.test:8443/", "")
        ]
        for (scope, privateMode, address, expected) in cases {
            if !privateMode { nativeFixtureProfiles.insert(scope) }
            let tab = Tab(isPrivate: privateMode, profileID: scope)
            let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 800, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = tab.web
            window.orderFront(nil)
            defer { tab.tearDown(); window.close() }
            tab.web.loadSimulatedRequest(URLRequest(url: URL(string: address)!),
                responseHTML: "<form><input id=user autocomplete=username><input id=password type=password></form>")
            try await wait { !tab.web.isLoading }
            tab.fillPassword()
            // A requested fill reads the Keychain first; only a refusal can be judged by time.
            if expected.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            else { try await wait(timeout: .seconds(30)) { try await js(tab.web, "password.value") as? String == expected } }
            expectEqual(try await js(tab.web, "password.value") as? String, expected)
            _ = try await js(tab.web, "user.value='typed'; password.value='typed-secret'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
            if privateMode || address.hasPrefix("http:") {
                try await Task.sleep(for: .milliseconds(100))
                expectTrue(tab.pendingSave == nil)
            } else {
                try await wait { tab.pendingSave != nil }
                expectEqual(tab.pendingSave?.account, "typed")
                expectEqual(tab.pendingSave?.origin, PasswordOrigin(url: URL(string: address)!))
                expectEqual(tab.pendingSave?.update, false)
            }
            expectEqual(Passwords.password(origin: origin, account: "ada", profileID: profile), "owned-secret")
        }
    }

    func testUsernameReplacementCannotChangeIdentityBeforeSecretWrite() async throws {
        let (web, _) = try await fixture("""
            <form><input id=user autocomplete=username><input id=password type=password></form>
            <script>user.addEventListener('input',()=>{
              user.outerHTML='<input id=user autocomplete=username readonly value=bob>';
            });</script>
            """)
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "[user.value,password.value].join('|')") as? String, "bob|")
    }

    func testDetachedUsernameCannotChangeIdentityBeforeSecretWrite() async throws {
        let (web, _) = try await fixture("""
            <form><input id=user autocomplete=username><input id=password type=password></form>
            <script>user.addEventListener('input',()=>{
              user.value='bob'; user.remove();
            });</script>
            """)
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testDomainRelaxationCannotShareCredentialsAcrossPorts() async throws {
        // document.domain makes these ports DOM-accessible, but not the same origin.
        let listener = try NWListener(using: .tcp, on: .any)
        let html = "<script>document.domain='localhost'</script><form><input id=password type=password></form>"
        let response = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: " +
                             String(html.utf8.count) + "\r\nConnection: close\r\n\r\n" + html).utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await wait { (listener.port?.rawValue ?? 0) != 0 }
        let childPort = try XCTUnwrap(listener.port).rawValue
        let parentPort = childPort == 65535 ? childPort - 1 : childPort + 1
        let (web, capture) = try await fixture("""
            <script>document.domain='localhost'</script>
            <iframe id=embedded src='http://localhost:\(childPort)/'></iframe>
            """, url: URL(string: "http://localhost:\(parentPort)/")!)
        try await wait { try await self.js(web, "!!embedded.contentDocument?.getElementById('password')") as? Bool == true }
        _ = try await js(web, "embedded.contentDocument.getElementById('password').focus()")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "embedded.contentDocument.getElementById('password').value") as? String, "")
        expectFalse(capture.messages.contains { $0["focus"] as? Bool == true || $0["ready"] as? Bool == true })
    }

    func testPasswordTypedOneTimeCodeIsNotALoginPassword() async throws {
        let (web, capture) = try await fixture("<form><input id=code type=password autocomplete=one-time-code></form>")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "code.value") as? String, "")
        expectFalse(capture.messages.contains { $0["ready"] as? Bool == true })
    }

    func testTheVisibleOrPhoneFieldIsTheAccountName() async throws {
        for fields in ["<input class=name name=login><input name=email style='display:none'>",
                       "<input class=name type=tel name=mobile>", "<input class=name name=customerNumber>",
                       "<input class=name type=email name=mail autocomplete='email webauthn'>",
                       "<input class=name id=':r1:'>", "<input class=name name=kullanici><input type=checkbox>",
                       "<input type=hidden name=username autocomplete=username><input class=name type=tel name=mobile>"] {
            let (web, capture) = try await fixture("<form>\(fields)<input id=password type=password></form>")
            // WebKit sends no form whose email field holds anything else.
            let account = fields.contains("type=email") ? "ada@example.test" : "ada"
            expectTrue(try await fill(web, account: account), fields)
            expectEqual(try await js(web, "document.querySelector('.name').value") as? String, account, fields)
            _ = try await js(web, "document.forms[0].requestSubmit()")
            try await wait(for: "a sign-in from \(fields)") { capture.messages.contains { $0["password"] != nil } }
            expectEqual(capture.messages.last { $0["password"] != nil }?["account"] as? String, account, fields)
            expectEqual(capture.messages.last { $0["password"] != nil }?["signIn"] as? Bool, true, fields)
        }
    }

    /// Its page after "That password is incorrect". Anywhere else the same field is a new password.
    func testMicrosoftsPasswordFieldStillTakesTheSavedLoginAfterARefusal() async throws {
        for (address, fills) in [("https://login.live.com/ppsecure/post.srf", true), ("https://login.example.test/", false)] {
            let (web, _) = try await fixture("""
                <form method=post><input type=hidden name=login value=ada>
                <input id=passwordEntry name=passwd type=password autocomplete=new-password></form>
                """, url: URL(string: address)!)
            expectEqual(try await fill(web), fills, address)
            expectEqual(try await js(web, "passwordEntry.value") as? String, fills ? "fixture-secret" : "", address)
        }
    }

    func testAnEmailOnlyFirstStepIsRememberedForThePasswordStep() async throws {
        for (name, guess) in [("email", true), ("loginEmail", false)] {
            let (web, capture) = try await fixture("<form><input type=email name=\(name) value=ada@example.test></form>")
            _ = try await js(web, "document.forms[0].requestSubmit()")
            try await wait { capture.messages.contains { $0["usernameStep"] as? String == "ada@example.test" } }
            expectEqual(capture.messages.last { $0["usernameStep"] != nil }?["guess"] as? Bool, guess, name)
        }
    }

    /// SmartClass, a school system: the sign-in's own password is marked as a new one (to stop
    /// autofill), and its user name field has a name of its own.
    func testASignInFormThatMarksItsPasswordAsNewStillFills() async throws {
        let (web, capture) = try await fixture("""
            <form id=simsLoginForm action='index.php?op=makeLogin' method=post>
            <input type=hidden name=simsapp><input id=aid name=aid autocomplete=off placeholder=Kullanıcı>
            <input id=pwd name=pwd type=password autocomplete=new-password><button id=eye type=button aria-label=Şifre></button>
            <button type=submit>Giriş</button><input type=hidden name=op value=login></form>
            """)
        _ = try await js(web, "pwd.focus()")
        try await wait { capture.messages.contains { $0["focus"] as? Bool == true } }
        expectFalse(capture.messages.contains { $0["generate"] != nil }, "no new password is offered to sign in with")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "aid.value + ' ' + pwd.value") as? String, "ada fixture-secret")
        _ = try await js(web, "document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] != nil } }
        let sent = capture.messages.last { $0["password"] != nil }
        expectEqual(sent?["account"] as? String, "ada")
        expectTrue(sent?["guess"] == nil)
        expectEqual(sent?["lone"] as? Bool, true, "but a name asked for on the page before is a better one")
    }

    /// What tells the password asked for again from a masked code: all that names the field, its label too.
    func testAPasswordStepSaysWhetherItsFieldIsCalledAPassword() async throws {
        for (field, named) in [("<input class=pw type=password name=password>", true), ("<label>Password <input class=pw type=password></label>", true),
                               ("<input class=pw type=password placeholder=Password>", true), ("<input class=pw type=password placeholder='One-time password'>", false),
                               ("<input class=pw type=password name=code>", false), ("<input class=pw type=password>", false)] {
            let (web, capture) = try await fixture("<form>\(field)</form>")
            _ = try await js(web, "document.querySelector('.pw').value = 'typed'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
            try await wait { capture.messages.contains { $0["password"] != nil } }
            let sent = capture.messages.last { $0["password"] != nil }
            expectEqual(sent?["named"] as? Bool, named, field)
            expectEqual((sent?["field"] as? String)?.isEmpty, false, field)
        }
    }

    /// With another text field beside it, which one is the name is not guessed at.
    func testASignInFormWithSeveralTextFieldsFillsOnlyThePassword() async throws {
        for other in ["<input id=other name=school value=CORP readonly>", "<input id=other name=domain value=CORP>"] {
            let (web, _) = try await fixture("<form id=loginForm action='/login'><input id=aid name=aid>\(other)<input id=pwd name=pwd type=password></form>")
            expectTrue(try await fill(web), other)
            expectEqual(try await js(web, "[aid.value,other.value,pwd.value].join('|')") as? String, "|CORP|fixture-secret", other)
        }
    }

    /// After a wrong password the page puts the same form there anew: it asks for the name again.
    func testASignInFormPutThereAgainTakesAnotherName() async throws {
        let (web, _) = try await fixture("<div id=box><form id=loginForm action='/login'><input id=aid name=aid><input id=pwd name=pwd type=password></form></div>")
        expectTrue(try await fill(web))
        _ = try await js(web, "box.innerHTML = box.innerHTML")
        expectTrue(try await fill(web, account: "bob"))
        expectEqual(try await js(web, "aid.value + ' ' + pwd.value") as? String, "bob fixture-secret")
    }

    func testALoneFieldKnownOnlyAsAnEmailIsAGuess() async throws {
        let (web, capture) = try await fixture("<form id=loginForm action='/login'><input id=one name=':r1:' autocomplete=email><input id=pwd name=pwd type=password></form>")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "one.value + ' ' + pwd.value") as? String, "ada fixture-secret")
        _ = try await js(web, "document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] != nil } }
        expectEqual(capture.messages.last { $0["password"] != nil }?["guess"] as? Bool, true)
    }

    func testANewPasswordStaysNewUnlessItsFormOnlySignsIn() async throws {
        let field = "<input name=email><input class=pw name=pwd type=password autocomplete=new-password>"
        for form in ["<form>\(field)</form>", "<form id=signupForm action='/login'>\(field)</form>",
                     "<form action='/login/register'>\(field)</form>", "<form id=blogIndex>\(field)</form>",
                     "<form action='/users?return_to=/login'>\(field)</form>", "<form action='/login/update-password'>\(field)</form>",
                     "<form action='/login/set-password'>\(field)</form>",
                     "<form action='https://login.example.test/account/password'>\(field)</form>",
                     "<form id=loginForm><input name=email><input class=pw name=pwd_new type=password autocomplete=new-password></form>",
                     "<form id=loginForm>\(field)<input type=password autocomplete=new-password></form>",
                     "<form id=loginForm><input name=email><input class=pw name=newPassword type=password autocomplete=new-password></form>"] {
            let (web, capture) = try await fixture(form)
            _ = try await js(web, "document.querySelector('.pw').focus()")
            try await wait { capture.messages.contains { $0["generate"] as? Bool == true } }
            expectFalse(try await fill(web), form)
            expectEqual(try await js(web, "document.querySelector('.pw').value") as? String, "", form)
        }
    }

    /// "Change your mobile number", with the password to confirm it.
    func testAPhoneNumberAlreadyTypedStaysBesideAPickedLogin() async throws {
        let (web, capture) = try await fixture("<form><input id=phone type=tel name=mobile value=5550100><input id=password type=password></form>")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "phone.value + ' ' + password.value") as? String, "5550100 fixture-secret")
        _ = try await js(web, "document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] != nil } }
        let sent = capture.messages.last { $0["password"] != nil }
        expectEqual(sent?["account"] as? String, "5550100")
        expectEqual(sent?["guess"] as? Bool, true)
        // Nothing fills over it unasked.
        _ = try await js(web, "password.value = ''")
        expectFalse(try await fill(web, automatic: true))
    }

    func testALoginSavedWithoutANameFillsBesideATypedName() async throws {
        let (web, _) = try await fixture("<form><input id=user autocomplete=username value=ada><input id=password type=password></form>")
        expectTrue(try await fill(web, account: ""))
        expectEqual(try await js(web, "user.value + ' ' + password.value") as? String, "ada fixture-secret")
    }

    func testMaskedCodesAndCardSecurityCodesAreNotLoginPasswords() async throws {
        for field in ["name=otpCode", "id=cardCVV", "name=securityCode", "name=smsCode", "id=verification-code", "autocomplete=cc-csc", "maxlength=1"] {
            let (web, capture) = try await fixture("<form><input name=email value=ada@example.test><input class=code type=password \(field)></form>")
            _ = try await js(web, "document.querySelector('.code').focus()")
            expectFalse(try await fill(web), field)
            _ = try await js(web, "document.querySelector('.code').value='123'; document.forms[0].requestSubmit()")
            try await Task.sleep(for: .milliseconds(150))
            expectFalse(capture.messages.contains { $0["password"] != nil }, field)
        }
    }

    func testReusedUsernameNodeBecomesANewPasswordStep() async throws {
        try await withDocumentFixture("<form><input id=field autocomplete=username></form>") { web, capture in
            try await wait(for: "initial username ready notification") {
                capture.messages.contains { $0["ready"] as? Bool == true }
            }
            expectTrue(try await fill(web))
            let before = capture.messages.filter { $0["ready"] as? Bool == true }.count
            _ = try await js(web, "field.value=''; field.type='password'; field.autocomplete='current-password'")
            try await wait(for: "reused username node to report its password step", diagnostics: {
                let ready = capture.messages.filter { $0["ready"] as? Bool == true }.count
                let onScreen = web.window.map { window in
                    NSScreen.screens.contains { $0.visibleFrame.intersects(window.frame) }
                } ?? false
                return "readyBefore=\(before) readyNow=\(ready) appRunning=\(NSApp.isRunning) " +
                    "windowVisible=\(web.window?.isVisible ?? false) occlusion=\(web.window?.occlusionState.rawValue ?? 0) " +
                    "onScreen=\(onScreen) webHidden=\(web.isHiddenOrHasHiddenAncestor) loading=\(web.isLoading)"
            }) { capture.messages.filter { $0["ready"] as? Bool == true }.count > before }
            XCTAssertGreaterThan(capture.messages.filter { $0["ready"] as? Bool == true }.count, before)
            expectEqual(capture.messages.last { $0["ready"] as? Bool == true }?["accountHint"] as? String, "ada")
            expectFalse(try await fill(web, account: "bob", automatic: true))
        }
    }

    func testEditedAccountReplacesEarlierChoiceBeforeUsernameRemoval() async throws {
        let (web, _) = try await fixture("<form><input id=user autocomplete=username><input id=password type=password></form>")
        expectTrue(try await fill(web))
        _ = try await js(web, """
            user.value='bob'; user.dispatchEvent(new Event('input',{bubbles:true}));
            password.value=''; user.remove();
            """)
        expectFalse(try await fill(web, automatic: true))
        expectTrue(try await fill(web, account: "bob", automatic: true))
    }

    func testClearingUsernameCancelsItsAccountContinuity() async throws {
        let (web, _) = try await fixture("<form><input id=user autocomplete=username><input id=password type=password></form>")
        expectTrue(try await fill(web))
        _ = try await js(web, "user.value=''; user.dispatchEvent(new Event('input',{bubbles:true})); password.value=''; user.remove()")
        let raw = try await js(web, "window.__vaneAnchor()", world: Autofill.world) as? String
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(raw?.data(using: .utf8))) as? [String: Any])
        expectEqual(body["accountHint"] as? String, "")
    }

    func testReadOnlyIdentitySupersedesAnEarlierPasswordOnlyChoice() async throws {
        let (web, _) = try await fixture("<form id=login><input id=password type=password></form>")
        expectTrue(try await fill(web))
        _ = try await js(web, "password.value=''; login.insertAdjacentHTML('afterbegin','<input autocomplete=username readonly value=bob>')")
        expectFalse(try await fill(web, automatic: true))
        expectTrue(try await fill(web, account: "bob", automatic: true))
    }

    func testAmbiguousUnmarkedPasswordFieldsDoNotAutofill() async throws {
        let (web, _) = try await fixture("<form><input autocomplete=username><input id=first type=password><input id=second type=password></form>")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "first.value + second.value") as? String, "")
    }

    func testSemanticNonUsernameFieldIsNeverUsedAsAccount() async throws {
        let (web, _) = try await fixture("<form><input name=display_name><input id=name autocomplete=given-name><input id=password type=password></form>")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "document.getElementById('name').value + document.forms[0].display_name.value") as? String, "")
    }

    func testCurrentPasswordAutocompleteOnTextFieldDoesNotReceiveSecret() async throws {
        let (web, _) = try await fixture("<form><input id=field autocomplete=current-password></form>")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "field.value") as? String, "")
    }

    func testAbandoningFilledFormDoesNotOfferToSave() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input type=password value=typed-secret></form>")
        _ = try await js(web, "window.dispatchEvent(new Event('pagehide'))")
        try await Task.sleep(for: .milliseconds(150))
        expectFalse(capture.messages.contains { $0["password"] != nil })
    }

    func testSyntheticSubmitCannotOfferCredentials() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input type=password value=typed-secret></form>")
        _ = try await js(web, "document.forms[0].dispatchEvent(new Event('submit',{bubbles:true,cancelable:true}))")
        // A same-world round trip observes the synchronous listener before examining messages.
        _ = try await js(web, "true", world: Autofill.world)
        try await Task.sleep(for: .milliseconds(100))
        expectFalse(capture.messages.contains { $0["password"] != nil || $0["usernameStep"] != nil })
        _ = try await js(web, "document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] as? String == "typed-secret" } }
    }

    func testPasswordTheUserMadeVisibleIsStillOffered() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input id=password type=password value=fixture-secret></form>")
        _ = try await js(web, "password.type='text'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] as? String == "fixture-secret" && $0["account"] as? String == "ada" } }
    }

    func testAShownPasswordIsNeverTheAccountName() async throws {
        let (web, capture) = try await fixture("<form><input name='user[email]' value=ada@example.test><input id=a name='user[password]' type=password value=fixture-secret><input id=b name='user[password_confirmation]' type=password value=fixture-secret></form>")
        _ = try await js(web, "a.type=b.type='text'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] as? String == "fixture-secret" } }
        expectFalse(capture.messages.contains { $0["account"] as? String == "fixture-secret" })
        expectTrue(capture.messages.contains { $0["account"] as? String == "ada@example.test" })
        // Nor on a page whose fields say nothing about themselves.
        let (plain, sent) = try await fixture("<form><input id=a type=password value=old-secret><input id=b type=password value=fixture-secret></form>")
        _ = try await js(plain, "a.type='text'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await wait { sent.messages.contains { $0["password"] as? String == "fixture-secret" } }
        expectFalse(sent.messages.contains { $0["account"] as? String == "old-secret" })
    }

    /// The account was given on the page before: a field nothing is known about is not it.
    func testAFieldOnlyGuessedToBeTheAccountDoesNotStopThePasswordStep() async throws {
        let (web, capture) = try await fixture("<form><input id=':r1:' class=other><input id=password type=password></form>")
        let script = Autofill.fillJS(account: "ada", password: "fixture-secret", automatic: true, continuation: true)
        expectEqual(try await js(web, script, world: Autofill.world) as? Bool, true)
        expectEqual(try await js(web, "document.querySelector('.other').value + ' ' + password.value") as? String, " fixture-secret")
        _ = try await js(web, "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["password"] != nil } }
        expectEqual(capture.messages.last { $0["password"] != nil }?["account"] as? String, "ada")
    }

    func testMismatchedNewPasswordConfirmationDoesNotOffer() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input type=password autocomplete=new-password value=first><input type=password autocomplete=new-password value=second></form>")
        _ = try await js(web, "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await Task.sleep(for: .milliseconds(100))
        expectFalse(capture.messages.contains { $0["password"] != nil })
    }

    func testChooserTargetIncludesItsUsernameNode() async throws {
        let (web, _) = try await fixture("<form><input id=user autocomplete=username><input id=password type=password></form>")
        let raw = try await js(web, "window.__vaneAnchor()", world: Autofill.world) as? String
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(raw?.data(using: .utf8))) as? [String: Any])
        let target = try XCTUnwrap(body["target"] as? String)
        _ = try await js(web, "user.outerHTML='<input id=user autocomplete=username>'")
        expectFalse(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target), world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testGeneratorFillsOnlyNewPasswordsAndTheirConfirmation() async throws {
        let (web, capture) = try await fixture("<form><input id=old type=password autocomplete=current-password value=keep><input id=newPassword type=password autocomplete=new-password><input id=confirmation type=password autocomplete=new-password></form>")
        _ = try await js(web, "newPassword.focus()")
        try await wait { capture.messages.contains { $0["generate"] as? Bool == true && $0["target"] is String } }
        let target = capture.messages.last { $0["generate"] as? Bool == true }?["target"] as? String ?? "missing"
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["generated-fixture", target]), as: UTF8.self)
        expectTrue(try await js(web, "!!window.__vaneGenerate && window.__vaneGenerate.apply(null," + args + ")", world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "[old.value,newPassword.value,confirmation.value].join('|')") as? String, "keep|generated-fixture|generated-fixture")
    }

    func testGeneratedPasswordRevalidatesConfirmationAfterSiteEvents() async throws {
        let (web, capture) = try await fixture("<form><input id=newPassword type=password autocomplete=new-password><input id=confirmation type=password autocomplete=new-password></form><script>newPassword.addEventListener('input',()=>{confirmation.autocomplete='current-password'});</script>")
        _ = try await js(web, "newPassword.focus()")
        try await wait { capture.messages.contains { $0["generate"] as? Bool == true && $0["target"] is String } }
        let target = capture.messages.last { $0["generate"] as? Bool == true }?["target"] as? String ?? "missing"
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["generated-fixture", target]), as: UTF8.self)
        expectFalse(try await js(web, "!!window.__vaneGenerate && window.__vaneGenerate.apply(null," + args + ")", world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "confirmation.value") as? String, "")
    }

    func testOffscreenPasswordIsNotAVisibleLogin() async throws {
        let (web, _) = try await fixture("<form style='position:absolute;left:-9999px'><input autocomplete=username><input id=password type=password></form>")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testUnmarkedOldAndNewPasswordsDoNotOfferAmbiguousGeneration() async throws {
        let (web, capture) = try await fixture("<form><input id=first type=password><input id=second type=password></form>")
        _ = try await js(web, "second.focus()")
        try await Task.sleep(for: .milliseconds(100))
        expectFalse(capture.messages.contains { $0["generate"] as? Bool == true })
    }

    func testAutomaticFillRespectsAutocompleteOffButExplicitChoiceIsAllowed() async throws {
        let (web, _) = try await fixture("<form autocomplete=off><input id=user autocomplete=username><input id=password type=password autocomplete=current-password></form>")
        expectFalse(try await fill(web, automatic: true))
        expectEqual(try await js(web, "password.value") as? String, "")
        expectTrue(try await fill(web))
    }

    func testEmbeddedUsernameHandlerCannotMoveFocusBeforePasswordWrite() async throws {
        let (web, _) = try await fixture("<button id=outside>Outside</button><iframe id=embedded srcdoc='<form><input id=user autocomplete=username><input id=password type=password autocomplete=current-password></form>'></iframe>")
        try await wait { try await self.js(web, "!!embedded.contentDocument.getElementById('password')") as? Bool == true }
        _ = try await js(web, "embedded.contentDocument.getElementById('user').addEventListener('input',()=>outside.focus()); embedded.contentDocument.getElementById('password').focus()")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "embedded.contentDocument.getElementById('password').value") as? String, "")
    }

    func testHardeningClobberedFormTagNameCannotBypassActionCheck() async throws {
        for action in ["https://other.example.test/login", "http://login.example.test/login"] {
            let (web, _) = try await fixture("<form id=login action='\(action)'><input name=tagName><input id=password type=password></form>")
            // Prove this is the DOM clobbering case, not a harmless string attribute.
            expectEqual(try await js(web, "login.tagName === login.querySelector('[name=tagName]')") as? Bool, true)
            _ = try await js(web, "password.focus()")
            expectFalse(try await fill(web))
            expectEqual(try await js(web, "password.value") as? String, "")
        }
    }

    func testAFormItsScriptSendsStillFills() async throws {
        let (web, _) = try await fixture("<form action='javascript:void(0)'><input id=user autocomplete=username><input id=password type=password></form>")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "fixture-secret")
    }

    func testHardeningClobberedAncestryCannotSkipCrossOriginOuterForm() async throws {
        let (web, _) = try await fixture("""
            <form action="https://other.example.test/login"><div id="mount"></div></form>
            <input name="assignedSlot" form="inner">
            """)
        _ = try await js(web, """
            const f = document.createElement('form'); f.id = 'inner'; f.action = '/login';
            f.innerHTML = '<input id=password type=password>';
            document.getElementById('mount').append(f);
            """)
        expectEqual(try await js(web, "document.getElementById('inner').assignedSlot === document.querySelector('[name=assignedSlot]')") as? Bool, true)
        _ = try await js(web, "password.focus()")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testHardeningRenamedControlCannotKeepShadowingAncestry() async throws {
        let (web, _) = try await fixture("""
            <form action="https://other.example.test/login"><div id="mount"></div></form>
            <input id="bridge" name="assignedSlot" form="inner">
            """)
        _ = try await js(web, """
            const f = document.createElement('form'); f.id = 'inner'; f.action = '/login';
            f.innerHTML = '<input id=password type=password>';
            document.getElementById('mount').append(f);
            void f.assignedSlot;
            document.getElementById('bridge').name = 'ordinary';
            """)
        // WebKit's past-names map keeps the old lookup alive after the rename.
        expectEqual(try await js(web, "document.getElementById('inner').assignedSlot === document.getElementById('bridge')") as? Bool, true)
        _ = try await js(web, "password.focus()")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    func testHardeningShadowedFormMethodsFailClosed() async throws {
        for name in ["getAttribute", "querySelectorAll", "parentNode"] {
            let (web, _) = try await fixture("<form action='/login'><input name=\(name)><input id=password type=password></form>")
            _ = try await js(web, "password.focus()")
            expectFalse(try await fill(web))
            expectEqual(try await js(web, "password.value") as? String, "")
        }
    }

    func testHardeningOrdinaryShadowingNamesKeepActionAndExternalControls() async throws {
        let (web, _) = try await fixture("""
            <form id=login action='/login'><input name=action><input name=method><input id=password type=password></form>
            <button id=submit form=login formaction='https://other.example.test/login'>Go</button>
            """)
        _ = try await js(web, "password.focus()")
        expectFalse(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "")
        _ = try await js(web, "document.getElementById('submit').removeAttribute('formaction')")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "password.value") as? String, "fixture-secret")
    }

    func testEmbeddedGeneratorRechecksFrameFocusBetweenFields() async throws {
        let (web, capture) = try await fixture("<button id=outside>Outside</button><iframe id=embedded srcdoc='<form><input id=newPassword type=password autocomplete=new-password><input id=confirmation type=password autocomplete=new-password></form>'></iframe>")
        try await wait { try await self.js(web, "!!embedded.contentDocument.getElementById('newPassword')") as? Bool == true }
        _ = try await js(web, "embedded.contentDocument.getElementById('newPassword').addEventListener('input',()=>outside.focus()); embedded.contentDocument.getElementById('newPassword').focus()")
        try await wait { capture.messages.contains { $0["generate"] as? Bool == true } }
        let target = try XCTUnwrap(capture.messages.last { $0["generate"] as? Bool == true }?["target"] as? String)
        expectFalse(try await js(web, Autofill.generateJS(password: "generated-fixture", target: target), world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "embedded.contentDocument.getElementById('confirmation').value") as? String, "")
    }

    // MARK: Trusted focus and device-owner authentication

    func testScriptDispatchedFocusAndClickDoNotOpenTheChooser() async throws {
        let (web, capture) = try await fixture("<form><input id=user autocomplete=username><input id=password type=password></form>")
        let opened = { capture.messages.filter { $0["focus"] as? Bool == true }.count }
        _ = try await js(web, """
            password.dispatchEvent(new FocusEvent('focusin', {bubbles: true, composed: true}));
            password.dispatchEvent(new MouseEvent('click', {bubbles: true, composed: true}));
            password.click()
            """)
        // Messages arrive in order: a scripted event that opened a list would be counted
        // before the real focus that follows it.
        _ = try await js(web, "password.focus()")
        try await wait(for: "the browser's own focus event to open the list") { opened() > 0 }
        expectEqual(opened(), 1, "Only the real focus may open the list")
    }

    func testFocusOpenedFillNeedsTheFieldToStillHoldFocus() async throws {
        let (web, capture) = try await fixture("""
            <form><input id=user autocomplete=username><input id=password type=password></form>
            <button id=elsewhere>Elsewhere</button>
            """)
        _ = try await js(web, "password.focus()")
        try await wait { capture.messages.contains { $0["focus"] as? Bool == true } }
        let target = try XCTUnwrap(capture.messages.last { $0["focus"] as? Bool == true }?["target"] as? String)
        let values = "[user.value,password.value].join('|')"
        let focusedFill = Autofill.fillJS(account: "ada", password: "fixture-secret", target: target, focused: true)
        _ = try await js(web, "elsewhere.focus()")
        expectFalse(try await js(web, focusedFill, world: Autofill.world) as? Bool == true,
                    "A list opened by focus must not fill a login the focus has left")
        expectEqual(try await js(web, values) as? String, "|")
        // The menu command and a continued sign-in never depended on focus.
        expectTrue(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target),
                                world: Autofill.world) as? Bool == true)
        _ = try await js(web, "user.value=''; password.value=''; password.focus()")
        expectTrue(try await js(web, focusedFill, world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, values) as? String, "ada|fixture-secret")
        // The site's own username handler moving focus away ends it before the secret.
        _ = try await js(web, "user.value=''; password.value=''; user.addEventListener('input',()=>elsewhere.focus()); password.focus()")
        expectFalse(try await js(web, focusedFill, world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "password.value") as? String, "")
    }

    @MainActor private final class FillPrompt {
        var reasons: [String] = []
        /// Nil holds the reply, the way a system prompt waits for a finger.
        var answer: Bool? = true
        var held: [@MainActor (Bool) -> Void] = []
        /// Prompts taken off screen because nobody was waiting for them any more.
        var dismissed = 0
    }

    /// Says it is key without taking key from whatever the person running this is typing in.
    private final class KeyFixtureWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private final class SecretReads: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        func record() { lock.withLock { reads += 1 } }
        var count: Int { lock.withLock { reads } }
    }

    private static let gatedLogin = "<form><input id=user autocomplete=username><input id=password type=password></form><button id=elsewhere>Elsewhere</button>"

    /// A real tab, active in a store whose window is never ordered in but reports key, with
    /// the page first responder and a native text field beside it. The Keychain and the
    /// system prompt are both stubs, so no case here can raise a dialog or need a
    /// disposable Keychain item.
    private func withGatedTab(_ html: String = gatedLogin, accounts: [String] = ["ada"],
                              _ body: (Tab, PasswordFillGate, FillPrompt, SecretReads) async throws -> Void) async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        UserDefaults.vane.removeObject(forKey: PasswordFillGate.requiredKey)
        let profile = UUID(), prompt = FillPrompt(), reads = SecretReads()
        nativeFixtureProfiles.insert(profile)
        let gate = PasswordFillGate(workspace: NotificationCenter(), distributed: NotificationCenter())
        gate.authenticate = { reason, done in
            prompt.reasons.append(reason)
            if let answer = prompt.answer { done(answer) } else { prompt.held.append(done) }
            return { prompt.dismissed += 1 }
        }
        var reader = Passwords.Reader()
        reader.matches = { origin, _ in accounts.map { .init(origin: origin, account: $0) } }
        reader.password = { _, account, _ in reads.record(); return account + "-secret" }
        let store = TabStore(isPrivate: false, urls: [], profileID: profile, session: [])
        let tab = store.newBlankTab()
        tab.passwordReader = reader
        tab.passwordFillGate = gate
        let window = KeyFixtureWindow(contentRect: CGRect(x: -4000, y: -4000, width: 800, height: 600),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        tab.web.frame = CGRect(x: 0, y: 0, width: 800, height: 560)
        content.addSubview(tab.web)
        content.addSubview(NSTextField(frame: CGRect(x: 0, y: 568, width: 300, height: 24)))
        window.contentView = content
        store.window = window
        defer {
            store.everyTab.forEach { $0.tearDown() }
            store.window = nil
            TabStore.all.removeAll { $0 === store }
            window.close()
        }
        XCTAssertTrue(window.makeFirstResponder(tab.web))
        XCTAssertTrue(tab.pageHoldsKeyboard, "The fixture page must start with the keyboard")
        try await loadGatedPage(tab, html)
        try await body(tab, gate, prompt, reads)
    }

    /// Stands in for Find or the command bar: a native field in the page's own window.
    private func typeInNativeField(of tab: Tab) throws {
        let window = try XCTUnwrap(tab.web.window)
        let field = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(tab.pageHoldsKeyboard)
    }

    /// A key through the app-wide monitor's handler, the way the real one arrives.
    private func press(_ keyCode: UInt16, in tab: Tab, repeat isARepeat: Bool = false) throws -> Bool {
        let window = try XCTUnwrap(tab.web.window)
        return PasswordChooser.handleKey(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: isARepeat, keyCode: keyCode)))
    }

    private func loadGatedPage(_ tab: Tab, _ html: String) async throws {
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://gate.example.test/signin")!), responseHTML: html)
        try await wait(for: "gated login document") {
            guard !tab.web.isLoading else { return false }
            return try await self.js(tab.web, "typeof window.__vaneFill === 'function' && !!window.__vaneAnchor()",
                                     world: Autofill.world) as? Bool == true
        }
    }

    private func gatedValues(_ tab: Tab) async throws -> String? {
        try await js(tab.web, "[user.value,password.value].join('|')") as? String
    }

    func testPasswordFillAsksTheDeviceOwnerAndARefusalFillsNothing() async throws {
        try await withGatedTab { tab, _, prompt, reads in
            prompt.answer = false
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the fill to ask first") { prompt.reasons.count == 1 }
            try await Task.sleep(for: .milliseconds(200))
            expectEqual(try await gatedValues(tab), "|")
            expectEqual(reads.count, 0, "A refused prompt must not reach the Keychain")
            XCTAssertNil(tab.passwordChoice, "A refused prompt leaves no list behind")
            prompt.answer = true
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the approved fill") { try await gatedValues(tab) == "ada|ada-secret" }
            expectEqual(prompt.reasons.count, 2)
            expectTrue(prompt.reasons.allSatisfy { $0.contains("gate.example.test") })
        }
    }

    func testUsernameOnlyFillReadsNoSecretAndAsksNobody() async throws {
        try await withGatedTab("<form><input id=user autocomplete=username></form>") { tab, _, prompt, reads in
            prompt.answer = false
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the username") { try await js(tab.web, "user.value") as? String == "ada" }
            expectEqual(prompt.reasons.count, 0)
            expectEqual(reads.count, 0, "A username step must not take the secret out of the Keychain")
        }
    }

    func testNavigationDuringThePromptAbortsTheFill() async throws {
        try await withGatedTab { tab, _, prompt, reads in
            prompt.answer = nil
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the prompt") { prompt.held.count == 1 }
            let before = tab.readingDocumentGeneration
            // The same address again: only the document changed underneath the prompt.
            try await loadGatedPage(tab, Self.gatedLogin)
            XCTAssertNotEqual(tab.readingDocumentGeneration, before)
            try await wait(for: "the abandoned prompt to leave the screen") { prompt.dismissed == 1 }
            // Whatever the system still reports for it opens nothing and fills nothing.
            prompt.held.removeFirst()(true)
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await gatedValues(tab), "|")
            expectEqual(reads.count, 0, "A fill whose document left must not read its secret")
            // A page that only rewrites its address keeps its prompt, and the fill is
            // checked again once that is answered.
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "a second prompt") { prompt.held.count == 1 }
            _ = try await js(tab.web, "history.pushState({}, '', '/elsewhere')")
            try await wait(for: "the rewritten address") { tab.web.url?.path == "/elsewhere" }
            prompt.held.removeFirst()(true)
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await gatedValues(tab), "|")
            expectEqual(reads.count, 0, "A fill whose address changed must not read its secret")
            expectEqual(prompt.dismissed, 1)
            // That answered prompt was still a real authentication; the next fill rides on it.
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "a fill at the new address") { try await gatedValues(tab) == "ada|ada-secret" }
            expectEqual(prompt.reasons.count, 2)
        }
    }

    func testReturnDoesNotFillAfterThePageMovedFocusBehindTheList() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, _, _ in
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list from a focus in the page") { tab.passwordChoice != nil }
            // Capture on window runs before these listeners: the blur never reaches them.
            _ = try await js(tab.web, "window.addEventListener('focusout', e => e.stopImmediatePropagation(), true); elsewhere.focus()")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNotNil(tab.passwordChoice, "The fixture page must have kept the list up")
            // The keyboard is still in the page, so the key is the list's; the fill is not.
            expectTrue(try press(36, in: tab))
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await gatedValues(tab), "|", "Return must not fill a login nobody is in")
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list again") { tab.passwordChoice != nil }
            try await Task.sleep(for: SitePermissionPrompt.armDelay + .milliseconds(100))
            expectTrue(try press(36, in: tab))
            try await wait(for: "Return in the focused field") { try await gatedValues(tab) == "ada|ada-secret" }
        }
    }

    func testKeysTypedInNativeUIDoNotReachAListThePageKeptUp() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, prompt, reads in
            let window = try XCTUnwrap(tab.web.window)
            _ = try await js(tab.web, "window.addEventListener('focusout', e => e.stopImmediatePropagation(), true)")
            // Down, Up, Return, Enter.
            for key: UInt16 in [125, 126, 36, 76] {
                XCTAssertTrue(window.makeFirstResponder(tab.web))
                _ = try await js(tab.web, "elsewhere.focus(); password.focus()")
                try await wait(for: "the list from a focus in the page") { tab.passwordChoice != nil }
                try typeInNativeField(of: tab)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNotNil(tab.passwordChoice, "The fixture page must have kept the list up")
                expectFalse(try press(key, in: tab), "Key \(key) typed in native UI must reach it")
                XCTAssertNil(tab.passwordChoice, "Key \(key) typed elsewhere closes the list")
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await gatedValues(tab), "|", "Key \(key) must fill nothing")
            }
            expectEqual(prompt.reasons.count, 0)
            expectEqual(reads.count, 0)
        }
    }

    func testReturnTheInstantAScriptFocusesTheLoginFillsNothing() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, prompt, reads in
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list from a focus in the page") { tab.passwordChoice != nil }
            expectTrue(try press(36, in: tab), "Swallowed, not passed to the page")
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNotNil(tab.passwordChoice, "The list stays up for a deliberate press")
            expectEqual(try await gatedValues(tab), "|", "A Return the instant the list opens must fill nothing")
            expectEqual(prompt.reasons.count, 0)
            expectEqual(reads.count, 0)
        }
    }

    func testHeldReturnDoesNotChooseFromAListThatOpenedOnItsOwn() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, prompt, reads in
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list from a focus in the page") { tab.passwordChoice != nil }
            expectTrue(try press(36, in: tab, repeat: true), "A repeat is swallowed, not passed to the page")
            expectTrue(try press(76, in: tab, repeat: true))
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNotNil(tab.passwordChoice, "The list stays up for a fresh press")
            expectEqual(try await gatedValues(tab), "|", "A held Return must fill nothing")
            expectEqual(prompt.reasons.count, 0)
            expectEqual(reads.count, 0)
        }
    }
}
