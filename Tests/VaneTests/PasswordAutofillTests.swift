import AppKit
import CoreGraphics
import WebKit
import Network
import XCTest
@testable import vane

private final class PasswordFixtureReadHold: @unchecked Sendable {
    private let lock = NSLock()
    private var result: DispatchTimeoutResult?
    private var operationEntered = false
    private var operationFinished = false
    private var entryCount = 0
    private var firstEntry: ContinuousClock.Instant?

    func record(_ result: DispatchTimeoutResult) { lock.withLock { self.result = result } }
    var completed: Bool { lock.withLock { result != nil } }
    var released: Bool { lock.withLock { result == .success } }
    func enterOperation() { lock.withLock {
        if firstEntry == nil { firstEntry = .now }
        operationEntered = true; entryCount += 1
    } }
    var entered: Bool { lock.withLock { operationEntered } }
    var entries: Int { lock.withLock { entryCount } }
    func finishOperation() { lock.withLock { operationFinished = true } }
    var finished: Bool { lock.withLock { operationFinished } }
    var holdDeadline: ContinuousClock.Instant? { lock.withLock { firstEntry?.advanced(by: .seconds(3)) } }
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

    func testNativeContinuationCleanupReleasesExtensionControllerAndStore() async throws {
        weak var host: ExtensionHost?
        weak var controller: WKWebExtensionController?
        weak var store: WKWebsiteDataStore?
        try await withNativeContinuationFixture { tab, _ in
            host = tab.extensions
            controller = tab.web.configuration.webExtensionController
            store = controller?.configuration.defaultWebsiteDataStore
            XCTAssertTrue(store === ProfileManager.dataStore(for: tab.profileID))
        }
        XCTAssertNotNil(host, "The fixture must exercise the normal profile's cached extension host")
        try await releaseNativeFixtureProfiles()
        try await wait(for: "disposed native fixture's extension host, controller and store to be released", diagnostics: {
            "hostRetained=\(host != nil), controllerRetained=\(controller != nil), storeRetained=\(store != nil)"
        }) {
            host == nil && controller == nil && store == nil
        }
    }

    func testNativeContinuationFixturePresentsAnActiveUserDocumentAcrossIdle() async throws {
        try await withNativeContinuationFixture { tab, _ in
            let web = tab.web
            let window = try XCTUnwrap(web.window)
            @MainActor func assertReady(file: StaticString = #filePath, line: UInt = #line) {
                XCTAssertEqual(NSApplication.shared.activationPolicy(), .accessory, file: file, line: line)
                XCTAssertTrue(NSRunningApplication.current.isFinishedLaunching, "The native fixture host must complete AppKit launch", file: file, line: line)
                XCTAssertTrue(NSApplication.shared.isRunning, "The native fixture must retain its real AppKit loop", file: file, line: line)
                XCTAssertTrue(NSApplication.shared.isActive, "The native account-selection fixture needs an active test host", file: file, line: line)
                XCTAssertTrue(window.isKeyWindow, "The owned document window must receive user interaction", file: file, line: line)
                XCTAssertTrue(window.isVisible, file: file, line: line)
                XCTAssertFalse(NSApplication.shared.isHidden, file: file, line: line)
                XCTAssertFalse(NSRunningApplication.current.isHidden, file: file, line: line)
                XCTAssertTrue(NSApplication.shared.keyWindow === window, file: file, line: line)
                XCTAssertFalse(window.isMiniaturized, file: file, line: line)
                XCTAssertTrue(window.isOnActiveSpace, file: file, line: line)
                XCTAssertGreaterThan(window.alphaValue, 0, file: file, line: line)
                XCTAssertTrue(NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) },
                              "The owned document window must fit on a real screen", file: file, line: line)
                XCTAssertTrue(window.contentView === web && web.window === window, file: file, line: line)
                XCTAssertFalse(web.isHiddenOrHasHiddenAncestor, file: file, line: line)
                XCTAssertGreaterThan(web.bounds.width, 0, file: file, line: line)
                XCTAssertGreaterThan(web.bounds.height, 0, file: file, line: line)
                XCTAssertTrue(nativeContinuationReady(window, document: web), file: file, line: line)
            }
            assertReady()
            emitNativeContinuationReadiness(window, document: web, stage: "idle-before")
            try await Task.sleep(for: .milliseconds(100))
            assertReady()
            emitNativeContinuationReadiness(window, document: web, stage: "idle-after")
        }
        XCTAssertFalse(NSApplication.shared.isRunning, "The native fixture must join its AppKit loop before returning")
    }

    func testNativeContinuationFixturePreservesHistoryWithoutSwipeSnapshots() async throws {
        try await withNativeContinuationFixture { tab, origin in
            let web = tab.web
            XCTAssertFalse(web.allowsBackForwardNavigationGestures,
                           "Password fixtures must not synchronously capture WindowServer swipe-history images")
            try await loadContinuationPage(tab, origin: origin, path: "first",
                                           html: "<p id=fixture>First document</p>")
            try await loadContinuationPage(tab, origin: origin, path: "second",
                                           html: "<p id=fixture>Second document</p>")
            XCTAssertEqual(web.backForwardList.backItem?.url, origin.url.appendingPathComponent("first"))
            XCTAssertEqual(web.backForwardList.currentItem?.url, origin.url.appendingPathComponent("second"))
            expectEqual(try await js(web, "fixture.textContent") as? String, "Second document")
        }
    }

    func testNativeContinuationFixtureReadmitsLaunchAfterWindowPresentation() async throws {
        @MainActor final class PresentationReadiness {
            var presented = false
            var withdrew = false
            var recovered = false
            func observe() -> Bool {
                guard presented else { return true }
                if !withdrew { withdrew = true; return false }
                recovered = true
                return true
            }
        }
        let readiness = PresentationReadiness()
        try await withNativeContinuationFixture(launchReadiness: { readiness.observe() },
                                                 afterPresentation: { readiness.presented = true }) { tab, _ in
            XCTAssertTrue(readiness.withdrew, "Window presentation must withdraw the controlled launch prerequisite")
            XCTAssertTrue(readiness.recovered, "The fixture must observe recovery before admitting its body")
            let window = try XCTUnwrap(tab.web.window)
            XCTAssertTrue(nativeContinuationReady(window, document: tab.web))
        }
        XCTAssertFalse(NSApplication.shared.isRunning)
    }

    func testNativeContinuationFixtureReadmitsReadinessAtInteractionHandoff() async throws {
        @MainActor final class HandoffReadiness {
            var pending = false
            var withdrew = false
            var recovered = false
            func observe() -> Bool {
                guard pending else { return true }
                if !withdrew { withdrew = true; return false }
                recovered = true
                return true
            }
        }
        let readiness = HandoffReadiness()
        try await withNativeContinuationFixture(launchReadiness: { readiness.observe() },
                                                 afterLoopAdmission: { readiness.pending = true }) { _, _ in
            XCTAssertTrue(readiness.withdrew)
            XCTAssertTrue(readiness.recovered, "Interaction must observe actual recovery before starting the body")
        }
        XCTAssertFalse(NSApplication.shared.isRunning)
    }

    func testNativeContinuationFixtureRejectsPermanentInteractionWithdrawal() async throws {
        @MainActor final class HandoffReadiness { var ready = true }
        let readiness = HandoffReadiness()
        var enteredBody = false
        do {
            try await withNativeContinuationFixture(launchReadiness: { readiness.ready },
                                                     afterLoopAdmission: { readiness.ready = false }) { _, _ in
                enteredBody = true
            }
            XCTFail("A permanently withdrawn prerequisite must not admit interaction")
        } catch {
            let failure = try XCTUnwrap(error as? FixtureFailure)
            XCTAssertEqual(failure.stage, "native continuation fixture to receive user interaction")
            XCTAssertTrue(failure.cause is FixtureTimeout, "The existing bounded prerequisite must expire")
        }
        XCTAssertFalse(enteredBody)
        XCTAssertFalse(NSApplication.shared.isRunning, "Failed admission must join its owned loop")
    }

    func testNativeContinuationReadinessRejectsHiddenAndDetachedOwnedDocument() async throws {
        try await withNativeContinuationFixture { tab, origin in
            let web = tab.web
            let window = try XCTUnwrap(web.window)
            // Detach only a loaded root: removing a never-loaded WKWebView can
            // trigger a separate framework removedFromContainer failure.
            try await loadContinuationPage(tab, origin: origin, path: "readiness",
                html: "<p id=fixture>Readiness</p>")
            expectEqual(try await js(web, "document.getElementById('fixture').textContent") as? String, "Readiness")
            let originalHidden = web.isHidden
            defer {
                web.isHidden = originalHidden
                window.contentView = web
            }
            XCTAssertTrue(nativeContinuationReady(window, document: web))
            web.isHidden = true
            XCTAssertFalse(nativeContinuationReady(window, document: web),
                           "A hidden document cannot receive an account-selection interaction")
            web.isHidden = originalHidden
            XCTAssertTrue(nativeContinuationReady(window, document: web))
            window.contentView = NSView(frame: web.frame)
            XCTAssertNil(web.window, "The negative case must detach the original document")
            XCTAssertFalse(nativeContinuationReady(window, document: web),
                           "A replacement content view cannot admit the detached original document")
            window.contentView = web
            XCTAssertTrue(nativeContinuationReady(window, document: web))
        }
    }

    func testNativeContinuationReadinessRejectsUnownedAndOffscreenDocument() async throws {
        try await withNativeContinuationFixture { tab, _ in
            let web = tab.web
            let window = try XCTUnwrap(web.window)
            let originalFrame = window.frame
            defer { window.setFrame(originalFrame, display: false) }
            XCTAssertTrue(nativeContinuationReady(window, document: web))
            XCTAssertFalse(nativeContinuationReady(window, document: NSView(frame: web.frame)),
                           "An unrelated view cannot borrow the owned window's interaction state")
            let leftmostDisplay = try XCTUnwrap(NSScreen.screens.map { $0.frame.minX }.min())
            window.setFrameOrigin(CGPoint(x: leftmostDisplay - window.frame.width - 100, y: originalFrame.minY))
            XCTAssertFalse(NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) },
                           "The negative case must place the complete window outside every display")
            XCTAssertFalse(nativeContinuationReady(window, document: web),
                           "An offscreen document cannot receive an account-selection interaction")
            window.setFrame(originalFrame, display: false)
            XCTAssertTrue(nativeContinuationReady(window, document: web))
        }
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

    func testFixtureConditionFailureKeepsOriginalContextWithoutRecordingTwice() async throws {
        enum ConditionFailure: Error { case rejected }
        do {
            try await wait(for: "injected fixture condition", file: "fixture.swift", line: 17,
                           diagnostics: { "native diagnostic" }) {
                throw ConditionFailure.rejected
            }
            XCTFail("The failing condition must abort the fixture")
        } catch {
            let failure = try XCTUnwrap(error as? FixtureFailure)
            XCTAssertEqual(failure.stage, "injected fixture condition")
            XCTAssertTrue(failure.cause is ConditionFailure)
            XCTAssertEqual(failure.diagnostics, "native diagnostic")
            XCTAssertEqual(String(describing: failure.file), "fixture.swift")
            XCTAssertEqual(failure.line, 17)
        }
    }

    @MainActor private final class SupervisedFixtureWait {
        var result: Result<Void, Error>?
        var overran = false
    }

    /// The controlled predicates yield or finish within six seconds. This seven-
    /// second supervisor cancels and joins a cooperative overrun; it does not
    /// claim to interrupt a predicate that blocks the executor indefinitely.
    private func supervisedFixtureWait(for stage: String,
                                       _ condition: @escaping @MainActor () async throws -> Bool) async -> SupervisedFixtureWait {
        let attempt = SupervisedFixtureWait(), clock = ContinuousClock()
        let supervisorDeadline = clock.now.advanced(by: .seconds(7))
        let worker = Task { @MainActor in
            do {
                try await self.wait(for: stage, condition)
                attempt.result = .success(())
            } catch { attempt.result = .failure(error) }
        }
        let supervisor = Task { @MainActor in
            do { try await clock.sleep(until: supervisorDeadline) }
            catch { return }
            guard attempt.result == nil else { return }
            attempt.overran = true
            worker.cancel()
        }
        await worker.value
        supervisor.cancel()
        await supervisor.value
        return attempt
    }

    func testFixtureWaitBackwardWallStepStillExpires() async throws {
        var offset: TimeInterval = 0
        let previous = fixtureWallNow
        fixtureWallNow = { Date.now.addingTimeInterval(offset) }
        defer { fixtureWallNow = previous }
        let attempt = await supervisedFixtureWait(for: "backward wall step") {
            offset = -60
            return false
        }
        XCTAssertFalse(attempt.overran, "A wall-clock rollback must not extend the five-second wait")
        guard !attempt.overran else { return }
        guard case .failure(let error) = attempt.result else {
            return XCTFail("A false predicate must time out")
        }
        let failure = try XCTUnwrap(error as? FixtureFailure)
        XCTAssertTrue(failure.cause is FixtureTimeout)
    }

    func testFixtureWaitRejectsLateTrue() async throws {
        let attempt = await supervisedFixtureWait(for: "late true predicate") {
            try await Task.sleep(for: .seconds(6))
            return true
        }
        XCTAssertFalse(attempt.overran, "The finite predicate must return before the independent supervisor")
        guard !attempt.overran else { return }
        guard case .failure(let error) = attempt.result else {
            return XCTFail("A predicate returning true after six seconds must not pass a five-second wait")
        }
        let failure = try XCTUnwrap(error as? FixtureFailure)
        XCTAssertTrue(failure.cause is FixtureTimeout)
    }

    #if DEBUG
    func testFixtureWaitForwardWallStepAwaitsActualUsernameProcessing() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input autocomplete=username value=bob></form>")
            let web = tab.web, window = try XCTUnwrap(web.window)
            XCTAssertTrue(nativeContinuationReady(window, document: web))
            XCTAssertFalse(web.isLoading)
            let held = HeldUsernameStep(tab: tab)
            let receipt = UsernameSubmissionReceipt(scope: held.scope)
            let previousBoundary = tab.usernameStepBoundary, previousWall = fixtureWallNow
            var offset: TimeInterval = 0
            var steppedWhilePending = false
            fixtureWallNow = { Date.now.addingTimeInterval(offset) }
            tab.usernameStepBoundary = { [weak held, weak receipt] event, delivery in
                receipt?.observe(event)
                held?.receive(event, delivery: delivery)
            }
            web.evaluateJavaScript("document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()",
                                   in: nil, in: .page) { [weak receipt] result in
                receipt?.evaluation = result.map { _ in () }
            }
            let attempt = await supervisedFixtureWait(for: "forward wall step with real held username message") {
                if !steppedWhilePending, receipt.request != nil, receipt.processed == nil,
                   !receipt.discarded, !receipt.duplicate {
                    steppedWhilePending = true
                    offset = 60
                }
                if let evaluation = receipt.evaluation { try evaluation.get() }
                return receipt.evaluation != nil && receipt.processed != nil
            }
            await held.join()
            tab.usernameStepBoundary = previousBoundary
            fixtureWallNow = previousWall
            XCTAssertEqual(held.events.filter { $0.phase == .received }.count, 1)
            XCTAssertEqual(held.events.last?.phase, .processed(continuationAllowed: false))
            XCTAssertTrue(steppedWhilePending, "The wall step must occur while the matching real native receipt is pending")
            print("Fixture wall-step control: steppedWhilePending=\(steppedWhilePending), " + receipt.diagnostics)
            XCTAssertFalse(attempt.overran)
            guard !attempt.overran else { return }
            if case .failure(let error) = attempt.result {
                XCTFail("A forward wall-clock step must not expire the pending native ACK: \(error)")
            }
        }
    }
    #endif

    private func wait(for stage: String = "fixture condition", file: StaticString = #filePath, line: UInt = #line,
                      diagnostics: () async -> String = { "" },
                      _ condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock(), started = clock.now
        let deadline = started.advanced(by: .seconds(5))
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

    func testDocumentNotificationFixtureOwnsAnActiveAppKitContext() async throws {
        try await withDocumentFixture("<form><input autocomplete=username></form>") { web, _ in
            XCTAssertEqual(NSApplication.shared.activationPolicy(), .accessory)
            let window = try XCTUnwrap(web.window)
            XCTAssertTrue(NSApplication.shared.isRunning, "Live WebKit notifications require an owned AppKit loop")
            XCTAssertTrue(nativeContinuationReady(window, document: web),
                          "The document must be attached to its active, on-screen window before mutations")
        }
        XCTAssertFalse(NSApplication.shared.isRunning, "The document fixture must join its loop before returning")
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
        try await Task.sleep(for: .milliseconds(100))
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
    func testStaleChooserTargetDoesNotFillReplacementLogin() async throws {
        let (web, _) = try await fixture("<form><input autocomplete=username><input type=password></form>")
        let raw = try await js(web, "window.__vaneAnchor()", world: Autofill.world) as? String
        let data = try XCTUnwrap(raw?.data(using: .utf8))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let target = try XCTUnwrap(body["target"] as? String)
        _ = try await js(web, "document.body.innerHTML='<form><input autocomplete=username><input id=replacement type=password></form>'")
        expectFalse(try await js(web, Autofill.fillJS(account: "ada", password: "fixture-secret", target: target), world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "replacement.value") as? String, "")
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

    func testSelectedAccountContinuesAcrossUsernameNavigation() async throws {
        try await exerciseSelectedAccountContinuation(holdSubmission: false)
    }

    private func exerciseSelectedAccountContinuation(holdSubmission: Bool) async throws {
        try await withNativeContinuationFixture(origin: PasswordOrigin(host: "login.example.test")) { tab, origin in
            tab.web.loadSimulatedRequest(URLRequest(url: origin.url.appendingPathComponent("username")),
                responseHTML: "<form><input id=user autocomplete=username></form>")
            try await wait { !tab.web.isLoading }
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await self.js(tab.web, "user.value") as? String == "bob" }
            try await withInlineUsernameSubmissionControl(tab, enabled: holdSubmission, allowed: true) { action in
                let admitRequest = try await submitUsername(tab, origin: origin)
                try admitRequest()
                try action.admit()
                tab.web.loadSimulatedRequest(URLRequest(url: origin.url.appendingPathComponent("password")),
                    responseHTML: "<form><input id=password type=password autocomplete=current-password></form>")
                try await wait { !tab.web.isLoading }
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "password.value") as? String, "bob-secret")
                _ = try await js(tab.web, "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
                try await Task.sleep(for: .milliseconds(100))
                expectTrue(tab.pendingSave == nil, "An unchanged saved password must not create a save prompt")
            }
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
        guard Passwords.save(origin: origin, account: "bob", password: "bob-secret", profileID: profile),
              Passwords.save(origin: origin, account: "ada", password: "ada-secret", profileID: profile)
        else { throw XCTSkip("Disposable Keychain fixtures unavailable") }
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

    private struct UsernameFollowingAction {
        let admit: @MainActor () throws -> Void
    }

    private enum InlineUsernameControlFailure: Error { case processingPending }

    private func withInlineUsernameSubmissionControl(_ tab: Tab, enabled: Bool, allowed: Bool,
                                                     _ body: (UsernameFollowingAction) async throws -> Void) async throws {
        #if DEBUG
        if enabled {
            let web = tab.web, window = try XCTUnwrap(web.window)
            XCTAssertTrue(nativeContinuationReady(window, document: web))
            XCTAssertFalse(web.isLoading)
            let held = HeldUsernameStep(tab: tab), previous = tab.usernameStepBoundary
            tab.usernameStepBoundary = { [weak held] event, delivery in
                held?.receive(event, delivery: delivery)
            }
            var operationError: Error?
            do {
                try await body(UsernameFollowingAction(admit: {
                    guard held.events.contains(where: { $0.phase == .received }) else {
                        throw FixtureTimeout(stage: "inline400ms fault missing a genuine received message before following action")
                    }
                    held.willPerformAction()
                    if held.actionBeforeProcessed { throw InlineUsernameControlFailure.processingPending }
                }))
            } catch { operationError = error }
            let premature = operationError is InlineUsernameControlFailure
            await held.join(cancel: operationError != nil && !premature)
            tab.usernameStepBoundary = previous
            if let operationError, !premature { throw operationError }
            let received = held.events.filter { $0.phase == .received }
            XCTAssertEqual(received.count, 1)
            XCTAssertTrue(held.events.allSatisfy { $0.scope == held.scope && $0.request == received.first?.request })
            XCTAssertEqual(held.events.last?.phase, .processed(continuationAllowed: allowed))
            print("Inline username control: faultReceived=\(received.count == 1), " +
                  "followingActionBeforeProcessed=\(held.actionBeforeProcessed), phases=\(held.events.map { String(describing: $0.phase) })")
            XCTAssertFalse(held.actionBeforeProcessed,
                           "Actual following-action boundary must await matching native username processing")
            return
        }
        #endif
        try await body(UsernameFollowingAction(admit: {}))
    }

    #if DEBUG
    func testInlineSelectedAccountAwaitsProcessedUsernameBeforeNavigation() async throws {
        try await exerciseSelectedAccountContinuation(holdSubmission: true)
    }

    func testInlineConsumedContinuationAwaitsProcessedUsernameBeforeNavigation() async throws {
        try await exerciseConsumedContinuation(holdSubmission: true)
    }

    func testInlineRevocationMetadataAwaitsProcessedUsernameBeforeRelease() async throws {
        try await exerciseRevokedContinuation(delaySecret: false, holdSubmission: true)
    }

    func testInlineRevocationSecretAwaitsProcessedUsernameBeforeRelease() async throws {
        try await exerciseRevokedContinuation(delaySecret: true, holdSubmission: true)
    }
    #endif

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

    /// Hold a real, already validated SDK message rather than fabricating a native
    /// username step. The delay is an adversarial delivery condition, not readiness.
    @MainActor private final class HeldUsernameStep {
        let scope: Tab.UsernameStepScope
        var events: [Tab.UsernameStepEvent] = []
        var actionBeforeProcessed = false
        private var releaseTask: Task<Void, Never>?

        init(tab: Tab) { scope = Tab.UsernameStepScope(tab: tab, web: tab.web) }

        func receive(_ event: Tab.UsernameStepEvent, delivery: (@MainActor () -> Void)?) {
            guard event.scope == scope else { delivery?(); return }
            events.append(event)
            guard let delivery else { return }
            guard releaseTask == nil else { delivery(); return }
            releaseTask = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch { return }
                delivery()
            }
        }

        func willPerformAction() {
            actionBeforeProcessed = !events.contains { event in
                if case .processed = event.phase { return true }
                return false
            }
        }

        func join(cancel: Bool = false) async {
            if cancel { releaseTask?.cancel() }
            await releaseTask?.value
            releaseTask = nil
        }
    }

    private func assertHeldUsernameStep(_ tab: Tab, origin: PasswordOrigin,
                                        continuationAllowed: Bool) async throws {
        let web = tab.web, window = try XCTUnwrap(web.window)
        XCTAssertTrue(nativeContinuationReady(window, document: web))
        XCTAssertFalse(web.isLoading)
        let held = HeldUsernameStep(tab: tab)
        let previous = tab.usernameStepBoundary
        tab.usernameStepBoundary = { [weak held] event, delivery in
            held?.receive(event, delivery: delivery)
        }
        var operationError: Error?
        do {
            try await submitUsernameAndLoadPassword(tab, origin: origin,
                beforeNavigation: { held.willPerformAction() })
        } catch { operationError = error }
        await held.join(cancel: operationError != nil)
        tab.usernameStepBoundary = previous
        if let operationError { throw operationError }
        let received = held.events.filter { $0.phase == .received }
        XCTAssertEqual(received.count, 1, "The control must hold one genuine main-document username message")
        print("Held username step: requestedBeforeProcessed=\(held.actionBeforeProcessed), " +
              "phases=\(held.events.map { String(describing: $0.phase) })")
        XCTAssertFalse(held.actionBeforeProcessed,
                       "A password navigation must follow actual native processing, including denied authorization")
        if held.actionBeforeProcessed {
            // The RED control navigated first: the old document's held delivery
            // must be discarded, rather than acknowledged against its replacement.
            XCTAssertEqual(held.events.last?.phase, .discarded)
            return
        }
        XCTAssertEqual(held.events.last?.phase, .processed(continuationAllowed: continuationAllowed))
        XCTAssertTrue(held.events.allSatisfy { $0.scope == held.scope && $0.request == received.first?.request })
        if continuationAllowed {
            try await wait { try await js(web, "password.value") as? String == "bob-secret" }
            expectEqual(try await js(web, "password.value") as? String, "bob-secret")
        } else {
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await js(web, "password.value") as? String, "")
        }
    }

    func testSubmittedMainUsernameAwaitsProcessedAuthorizationBeforeNavigation() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await js(tab.web, "user.value") as? String == "bob" }
            try await assertHeldUsernameStep(tab, origin: origin, continuationAllowed: true)
        }
    }

    func testSubmittedUsernameReadmitsItsExactPresentationOwner() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait(for: "explicit selection native completion") {
                Passwords.lastUsed(profileID: tab.profileID)[origin.key(account: "bob")] != nil
            }
            let window = try XCTUnwrap(tab.web.window)
            window.orderOut(nil)
            XCTAssertFalse(nativeContinuationReady(window, document: tab.web))
            let admitRequest = try await submitUsername(tab, origin: origin)
            try admitRequest()
            XCTAssertTrue(nativeContinuationReady(window, document: tab.web))
        }
    }

    func testSubmittedMainUsernameAwaitsProcessedDenialBeforeNavigation() async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "login", html:
                "<iframe id=embedded srcdoc='<form><input id=user autocomplete=username></form>'></iframe>")
            try await wait(for: "embedded username DOM") {
                try await js(tab.web, "!!embedded.contentDocument.getElementById('user')") as? Bool == true
            }
            _ = try await js(tab.web, "embedded.contentDocument.getElementById('user').focus()")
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
            tab.closeChooser(.escape)
            _ = try await js(tab.web, "var field=embedded.contentDocument.getElementById('user'); field.blur(); field.focus()")
            try await wait(for: "native embedded-account chooser") {
                tab.passwordChoice?.target == embeddedTarget && tab.passwordChoice?.accounts.contains("bob") == true
            }
            let choice = try XCTUnwrap(tab.passwordChoice)
            let target = try XCTUnwrap(choice.target)
            tab.fillChosen(host: choice.host, account: "bob", port: choice.port, target: target)
            try await wait(for: "explicitly chosen account to fill the embedded username") {
                try await js(tab.web, "embedded.contentDocument.getElementById('user').value") as? String == "bob"
            }
            _ = try await js(tab.web, "document.body.innerHTML='<form><input autocomplete=username value=bob></form>'")
            try await assertHeldUsernameStep(tab, origin: origin, continuationAllowed: false)
        }
    }
    #endif

    func testSelectedAccountContinuesWithHiddenOrReadOnlyIdentity() async throws {
        for identity in ["<input type=hidden autocomplete=username value=bob>",
                         "<input readonly autocomplete=username value=bob>"] {
            try await withNativeContinuationFixture { tab, origin in
                try await loadContinuationPage(tab, origin: origin, path: "username",
                    html: "<form><input id=user autocomplete=username></form>")
                tab.fillChosen(host: origin.host, account: "bob")
                try await wait { try await js(tab.web, "user.value") as? String == "bob" }
                try await submitUsernameAndLoadPassword(tab, origin: origin, identity: identity)
                // Wait for the actual fill rather than judging an async Keychain read by time.
                try await wait { try await js(tab.web, "password.value") as? String == "bob-secret" }
                expectEqual(try await js(tab.web, "password.value") as? String, "bob-secret")
            }
        }
    }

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
        try await exerciseEmbeddedSelection(control: .none)
    }

    func testEmbeddedSelectionAwaitsRealNativeFillCompletion() async throws {
        try await exerciseEmbeddedSelection(control: .heldReply)
    }

    func testEmbeddedDOMOnlyAdmissionFailsWithRealFillReplyHeld() async throws {
        do {
            try await exerciseEmbeddedSelection(control: .domOnlyMutation)
            XCTFail("DOM-only admission must fail while the real native completion is held")
        } catch let failure as FixtureFailure {
            XCTAssertTrue(failure.cause is PrematureFillAdmission)
        }
    }

    func testDiscoveryFocusEchoCannotCancelHeldExplicitFill() async throws {
        try await exerciseEmbeddedSelection(control: .focusEcho)
    }

    private enum EmbeddedFillControl { case none, heldReply, domOnlyMutation, focusEcho }
    private struct PrematureFillAdmission: Error {}

    @MainActor private final class FillHoldFrame: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if !message.frameInfo.isMainFrame { frame = message.frameInfo }
        }
    }

    func testFillReplyHoldForwardsOtherReceiversScriptsFramesWorldsAndNilCompletion() async throws {
        try await withDocumentFixture("<iframe id=embedded srcdoc='<p>child</p>'></iframe>") { web, _ in
            let capture = FillHoldFrame(), controller = web.configuration.userContentController
            controller.add(capture, contentWorld: .page, name: "fillHoldFrame")
            defer { controller.removeScriptMessageHandler(forName: "fillHoldFrame", contentWorld: .page) }
            try await wait {
                try await js(web, "embedded.contentDocument.URL === 'about:srcdoc' && embedded.contentDocument.readyState === 'complete'") as? Bool == true
            }
            _ = try await js(web, "embedded.contentWindow.eval('webkit.messageHandlers.fillHoldFrame.postMessage(1)'); true")
            try await wait { capture.frame != nil }
            let frame = try XCTUnwrap(capture.frame)
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let other = WKWebView(frame: CGRect(x: 0, y: 0, width: 120, height: 120), configuration: config)
            let window = NSWindow(contentRect: try XCTUnwrap(web.window).frame,
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = other
            window.orderFront(nil)
            defer { other.stopLoading(); window.contentView = nil; window.close() }
            other.loadSimulatedRequest(URLRequest(url: URL(string: "https://login.example.test/other")!),
                                       responseHTML: "<p>other</p>")
            try await wait { !other.isLoading }
            let script = "globalThis.__fillHoldProbe = (globalThis.__fillHoldProbe || 0) + 1; true"
            let hold = try PasswordFillCompletionHold(web: web, script: script)
            defer {
                do { try hold.close(); try hold.dispose() }
                catch { XCTFail("Pass-through gate cleanup failed: \(error)") }
            }
            var replies = 0
            let reply: @MainActor @Sendable (Result<Any, Error>) -> Void = { result in
                if case .failure(let error) = result { XCTFail("Real pass-through SDK evaluation failed: \(error)") }
                replies += 1
            }
            other.evaluateJavaScript(script, in: nil, in: Autofill.world, completionHandler: reply)
            web.evaluateJavaScript("true", in: nil, in: Autofill.world, completionHandler: reply)
            web.evaluateJavaScript(script, in: nil, in: .page, completionHandler: reply)
            web.evaluateJavaScript(script, in: frame, in: Autofill.world, completionHandler: reply)
            web.__evaluateJavaScript(script, inFrame: nil, in: Autofill.world, completionHandler: nil)
            try await wait { replies == 4 }
            XCTAssertEqual(hold.matchedCalls, 0, "No nonmatching or nullable consumer may be held")
            expectEqual(try await js(web, "globalThis.__fillHoldProbe", world: Autofill.world) as? Int, 1)
            expectEqual(try await js(web, "globalThis.__fillHoldProbe", world: .page) as? Int, 1)
            expectEqual(try await js(other, "globalThis.__fillHoldProbe", world: Autofill.world) as? Int, 1)
            var childValue: Int?
            web.evaluateJavaScript("globalThis.__fillHoldProbe", in: frame, in: Autofill.world) { result in
                childValue = try? result.get() as? Int
            }
            try await wait { childValue != nil }
            XCTAssertEqual(childValue, 1)
        }
    }

    func testFillReplyHoldForwardsRealSDKError() async throws {
        try await withDocumentFixture("<p>error control</p>") { web, _ in
            let script = "throw new Error('explicit-fill control')"
            let hold = try PasswordFillCompletionHold(web: web, script: script)
            defer {
                do { try hold.close(); try hold.dispose() }
                catch { XCTFail("Error gate cleanup failed: \(error)") }
            }
            var actualError: Error?
            web.evaluateJavaScript(script, in: nil, in: Autofill.world) { result in
                if case .failure(let error) = result { actualError = error }
            }
            try await wait { actualError != nil }
            XCTAssertEqual((actualError as? WKError)?.code, .javaScriptExceptionOccurred)
            XCTAssertEqual(hold.capturedReplies, 0)
            XCTAssertEqual(hold.deliveredReplies, 1)
            XCTAssertThrowsError(try hold.check())
        }
    }

    func testFillReplyHoldRestoresAndReleasesOnEarlyThrow() async throws {
        enum EarlyExit: Error { case injected }
        try await withDocumentFixture("<p>throw control</p>") { web, _ in
            let hold = try PasswordFillCompletionHold(web: web, script: "true")
            defer {
                do { try hold.close(); try hold.dispose() }
                catch { XCTFail("Throw gate cleanup failed: \(error)") }
            }
            var replies = 0
            @MainActor func throwingBody() async throws {
                defer {
                    do { try hold.close() }
                    catch { XCTFail("Early throw failed to restore its owned IMP: \(error)") }
                }
                web.evaluateJavaScript("true", in: nil, in: Autofill.world) { result in
                    self.expectTrue((try? result.get() as? Bool) == true)
                    replies += 1
                    hold.release()
                    do { try hold.close() }
                    catch { XCTFail("Reentrant close failed: \(error)") }
                }
                try await wait { hold.isHoldingReply }
                throw EarlyExit.injected
            }
            do { try await throwingBody(); XCTFail("Expected early throw") }
            catch EarlyExit.injected {}
            XCTAssertTrue(hold.restored)
            XCTAssertEqual(replies, 1)
            XCTAssertEqual(hold.deliveredReplies, 1)
            hold.release()
            XCTAssertEqual(replies, 1, "Reentrant and repeated release must not redeliver")
        }
    }

    func testFillReplyHoldCancellationRestoresBeforeLateSDKReply() async throws {
        try await withDocumentFixture("<p>cancellation control</p>") { web, _ in
            let hold = try PasswordFillCompletionHold(web: web, script: "true")
            defer {
                do { try hold.close(); try hold.dispose() }
                catch { XCTFail("Cancellation gate cleanup failed: \(error)") }
            }
            var replies = 0, pendingAtCancellation = 0
            let worker = Task { @MainActor in
                defer {
                    do { try hold.close() }
                    catch { XCTFail("Cancellation failed to restore its owned IMP: \(error)") }
                }
                web.evaluateJavaScript("true", in: nil, in: Autofill.world) { result in
                    self.expectTrue((try? result.get() as? Bool) == true)
                    replies += 1
                }
                pendingAtCancellation = hold.pendingReplies
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
            do { try await worker.value; XCTFail("Expected cancellation") }
            catch is CancellationError {}
            XCTAssertEqual(pendingAtCancellation, 1, "Cancel before WebKit delivers its real reply")
            XCTAssertTrue(hold.restored)
            try await wait { replies == 1 }
            XCTAssertEqual(hold.capturedReplies, 0, "A reply arriving after close must pass through")
            XCTAssertEqual(hold.deliveredReplies, 1)
            XCTAssertEqual(hold.pendingReplies, 0)
        }
    }

    private func exerciseEmbeddedSelection(control: EmbeddedFillControl) async throws {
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
            let hold = control == .none ? nil : try PasswordFillCompletionHold(web: web,
                script: Autofill.fillJS(account: "bob", password: "", automatic: false,
                                       target: target, continuation: false, focused: true, origin: origin))
            defer {
                do { try hold?.close(); try hold?.dispose() }
                catch { XCTFail("Explicit-fill callback cleanup failed: \(error)") }
            }
            var observedHeldBoundary = false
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
                try hold?.check()
                let domAndTarget = snapshot?["filled"] as? Bool == true && snapshot?["target"] as? String == target
                let receipt = Passwords.lastUsed(profileID: profile)[useKey] != nil
                // This is the actual shared admission predicate. The mutation case
                // removes only its native receipt requirement, not the held check.
                let ready = domAndTarget && (control == .domOnlyMutation || receipt)
                if let hold, hold.isHoldingReply, domAndTarget {
                    observedHeldBoundary = true
                    guard !ready else { throw PrematureFillAdmission() }
                    if control == .focusEcho {
                        // The frame's paced discovery reports the still-focused field
                        // again. The trailing round trip orders it before the reply.
                        _ = try await js(web, """
                            (() => {
                                const anchor = JSON.parse(window.__vaneAnchor());
                                anchor.focus = true;
                                anchor.mainDocument = false;
                                webkit.messageHandlers.vanepw.postMessage(anchor);
                                return true;
                            })()
                            """, world: Autofill.world)
                        _ = try await js(web, "true", world: Autofill.world)
                    }
                    hold.release()
                    // Return the sampled predicate, not a forced false. A later
                    // sample must observe the actual native completion receipt.
                }
                return ready
            }
            if let hold {
                XCTAssertTrue(observedHeldBoundary)
                XCTAssertEqual(hold.matchedCalls, 1)
                XCTAssertEqual(hold.capturedReplies, 1)
                XCTAssertEqual(hold.deliveredReplies, 1)
                try hold.close()
                try hold.dispose()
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

    func testSuccessfulContinuationIsConsumedEvenWhenSiteFocusStartsAnotherRead() async throws {
        try await exerciseConsumedContinuation(holdSubmission: false)
    }

    func testContinuationCannotRefillReplacementWhileSuccessfulReplyIsHeld() async throws {
        try await exerciseHeldContinuationReply(releaseBeforeMetadata: false)
    }

    func testSuccessfulContinuationReceiptSurvivesNewerFocusMetadataRequest() async throws {
        try await exerciseHeldContinuationReply(releaseBeforeMetadata: true)
    }

    func testRejectedContinuationFillRetriesQueuedEligibleReplacement() async throws {
        try await exerciseHeldContinuationReply(releaseBeforeMetadata: false, firstReplyValue: false)
    }

    func testHeldContinuationReadmitsItsExactOwnerDuringReadHolds() async throws {
        try await exerciseHeldContinuationReply(releaseBeforeMetadata: false, withdrawPresentation: true)
    }

    private func exerciseHeldContinuationReply(releaseBeforeMetadata: Bool, firstReplyValue: Bool = true,
                                               withdrawPresentation: Bool = false) async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait(for: "explicit selection native completion") {
                Passwords.lastUsed(profileID: tab.profileID)[origin.key(account: "bob")] != nil
            }
            let admitRequest = try await submitUsername(tab, origin: origin)
            let secretEntered = expectation(description: "continuation secret worker entered")
            let metadataEntered = expectation(description: "replacement focus metadata worker entered")
            let secretRelease = DispatchSemaphore(value: 0), metadataRelease = DispatchSemaphore(value: 0)
            let secretState = PasswordFixtureReadHold(), metadataState = PasswordFixtureReadHold()
            let originalReader = tab.passwordReader
            var reader = originalReader
            reader.password = { origin, account, profile in
                let first = !secretState.entered
                secretState.enterOperation()
                if first {
                    secretEntered.fulfill()
                    secretState.record(secretRelease.wait(timeout: .now() + 3))
                }
                return try originalReader.password(origin, account, profile)
            }
            reader.matches = { origin, profile in
                if secretState.entered && !metadataState.entered {
                    metadataState.enterOperation()
                    metadataEntered.fulfill()
                    metadataState.record(metadataRelease.wait(timeout: .now() + 3))
                }
                return try originalReader.matches(origin, profile)
            }
            tab.passwordReader = reader
            defer {
                secretRelease.signal(); metadataRelease.signal()
                tab.passwordReader = originalReader
            }
            var heldReply: PasswordFillCompletionHold?
            var operationError: Error?
            do {
                let autocomplete = firstReplyValue ? "current-password" : "off"
                try await loadContinuationPage(tab, origin: origin, path: "password", html: """
                    <form id=login><input id=password type=password autocomplete=\(autocomplete)></form>
                    <script>
                    password.addEventListener('input', function () {
                        window.firstFilled = password.value;
                        login.innerHTML = '<input id=replacement type=password autocomplete=current-password>';
                        replacement.focus();
                    });
                    </script>
                    """, beforeRequest: admitRequest)
                await fulfillment(of: [secretEntered], timeout: 2)
                guard secretState.entered, !secretState.completed else {
                    throw FixtureTimeout(stage: "continuation secret must remain held before installing SDK reply control")
                }
                let web = tab.web, document = tab.readingDocumentGeneration, profile = tab.profileID
                let window = try XCTUnwrap(web.window), pageURL = web.url
                @MainActor func admitPasswordDocument(holding state: PasswordFixtureReadHold) async throws {
                    func sameDocument() -> Bool {
                        !web.isLoading && tab.existingWeb === web && tab.profileID == profile &&
                            web.url == pageURL && tab.readingDocumentGeneration == document &&
                            window.contentView === web && web.window === window
                    }
                    guard sameDocument(), let deadline = state.holdDeadline,
                          ContinuousClock.now < deadline, !state.completed else {
                        throw FixtureTimeout(stage: "held fill reply lost its exact foreground password document")
                    }
                    if !nativeContinuationReady(window, document: web) {
                        window.makeKeyAndOrderFront(nil)
                        NSApplication.shared.activate(ignoringOtherApps: true)
                    }
                    while true {
                        try Task.checkCancellation()
                        guard sameDocument(), ContinuousClock.now < deadline, !state.completed else {
                            throw FixtureTimeout(stage: "held fill reply foreground admission exceeded its existing read hold")
                        }
                        if nativeContinuationReady(window, document: web) { return }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                if withdrawPresentation {
                    window.orderOut(nil)
                    XCTAssertFalse(nativeContinuationReady(window, document: web))
                }
                try await admitPasswordDocument(holding: secretState)
                let raw = try await js(tab.web, "window.__vaneAnchor && window.__vaneAnchor()", world: Autofill.world) as? String
                let anchor = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any]
                let target = try XCTUnwrap(anchor?["target"] as? String)
                let hold = try PasswordFillCompletionHold(web: tab.web,
                    script: Autofill.fillJS(account: "bob", password: "bob-secret", automatic: true,
                                           target: target, continuation: true, origin: origin), expectedReply: firstReplyValue)
                heldReply = hold
                secretRelease.signal()
                try await wait(for: "real continuation reply to be held") {
                    try hold.check()
                    return hold.isHoldingReply
                }
                if firstReplyValue {
                    expectEqual(try await js(tab.web, "window.firstFilled") as? String, "bob-secret")
                } else {
                    expectEqual(try await js(tab.web, "password.value") as? String, "")
                    _ = try await js(tab.web, "password.focus()")
                }
                await fulfillment(of: [metadataEntered], timeout: 2)
                guard metadataState.entered, !metadataState.completed else {
                    throw FixtureTimeout(stage: "newer focus metadata must remain held at successful fill receipt")
                }
                if withdrawPresentation {
                    window.orderOut(nil)
                    XCTAssertFalse(nativeContinuationReady(window, document: web))
                }
                try await admitPasswordDocument(holding: metadataState)
                // Keep the real focus read above, then mount an unfocused target.
                // ready() also re-reports a focused field; that extra focus read
                // can cancel the automatic request and conceal a reusable step.
                _ = try await js(tab.web, "login.innerHTML = '<input id=replacement type=password autocomplete=current-password>'")
                if releaseBeforeMetadata { hold.release() }
                metadataRelease.signal()
                try await Passwords.flushPendingOperations()
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "replacement.value") as? String, "")
                XCTAssertEqual(secretState.entries, 1, "An in-flight or consumed continuation must not read another secret")
                if !releaseBeforeMetadata { hold.release() }
                if !firstReplyValue {
                    try await wait(for: "eligible replacement after a rejected automatic fill") {
                        try await js(tab.web, "replacement.value") as? String == "bob-secret"
                    }
                }
                let expectedReads = firstReplyValue ? 1 : 2
                _ = try await js(tab.web, """
                    login.innerHTML = '<input id=afterReply type=password autocomplete=current-password>';
                    """)
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "afterReply.value") as? String, "")
                XCTAssertEqual(secretState.entries, expectedReads, "A newer metadata request must not discard the successful consumption receipt")
                XCTAssertEqual(hold.capturedReplies, 1)
                XCTAssertEqual(hold.deliveredReplies, 1)
                try hold.check()
            } catch {
                operationError = error
                bufferContinuationDiagnostic(phase: "held-fill-failure",
                    "error=\(error) secretEntered=\(secretState.entered) secretCompleted=\(secretState.completed) " +
                        "metadataEntered=\(metadataState.entered) metadataCompleted=\(metadataState.completed)")
                if let window = tab.existingWeb?.window {
                    emitNativeContinuationReadiness(window, document: tab.web, stage: "held-fill-failure")
                }
            }
            secretRelease.signal(); metadataRelease.signal()
            do { try heldReply?.close() } catch {
                if operationError == nil { operationError = error } else { XCTFail("SDK reply cleanup also failed: \(error)") }
            }
            do { try await finishOwnedPasswordRead(secretRelease) } catch {
                if operationError == nil { operationError = error } else { XCTFail("Service worker cleanup also failed: \(error)") }
            }
            do {
                try await wait(for: "owned SDK evaluation cleanup") { heldReply?.pendingReplies == 0 || heldReply == nil }
                try heldReply?.dispose()
            } catch {
                if operationError == nil { operationError = error } else { XCTFail("SDK trampoline cleanup also failed: \(error)") }
            }
            XCTAssertTrue(secretState.released, "The owned secret worker must be signalled, never expire")
            if metadataState.entered {
                XCTAssertTrue(metadataState.released, "The owned metadata worker must be signalled, never expire")
            }
            if let operationError { throw operationError }
        }
    }

    private func exerciseConsumedContinuation(holdSubmission: Bool) async throws {
        try await withNativeContinuationFixture { tab, origin in
            try await loadContinuationPage(tab, origin: origin, path: "username",
                html: "<form><input id=user autocomplete=username></form>")
            tab.fillChosen(host: origin.host, account: "bob")
            try await wait { try await js(tab.web, "user.value") as? String == "bob" }
            try await withInlineUsernameSubmissionControl(tab, enabled: holdSubmission, allowed: true) { action in
                let admitRequest = try await submitUsername(tab, origin: origin)
                try await loadContinuationPage(tab, origin: origin, path: "password", html: """
                    <form id=login><input id=password type=password autocomplete=current-password></form>
                    <script>
                    password.addEventListener('input', function () {
                        window.firstFilled = password.value;
                        login.innerHTML = '<input id=replacement type=password autocomplete=current-password>';
                        replacement.focus();
                    });
                    </script>
                    """, beforeRequest: {
                        try admitRequest()
                        try action.admit()
                    })
                try await wait { try await js(tab.web, "window.firstFilled || ''") as? String == "bob-secret" }
                try await Task.sleep(for: .milliseconds(250))
                expectEqual(try await js(tab.web, "replacement.value") as? String, "")
            }
        }
    }

    func testRevokedContinuationCannotReadOrFillAfterDelayedPasswordService() async throws {
        for delaySecret in [false, true] {
            try await exerciseRevokedContinuation(delaySecret: delaySecret, holdSubmission: false)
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

    func testPasswordReadCleanupJoinsAndPreservesPrimaryAfterCancellation() async throws {
        enum PrimaryFailure: Error { case original }
        let entered = expectation(description: "real password service lane entered")
        let release = DispatchSemaphore(value: 0), state = PasswordFixtureReadHold()
        let read = Task {
            try await Passwords.perform {
                state.enterOperation()
                entered.fulfill()
                state.record(release.wait(timeout: .now() + 3))
                // Deliberate bounded worker completion latency, after observable
                // admission. It is not a guessed readiness delay on the UI actor.
                Thread.sleep(forTimeInterval: 0.4)
                state.finishOperation()
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let cleanup = Task { @MainActor in
            let pending = state.entered && !state.completed
            guard pending else {
                release.signal()
                return (false, FixtureTimeout(stage: "cleanup control missing real entered/pending service read") as Error?, state.finished)
            }
            withUnsafeCurrentTask { $0?.cancel() }
            var failure: Error?
            do { try await finishOwnedPasswordRead(release, after: PrimaryFailure.original) }
            catch { failure = error }
            return (pending, failure, state.finished)
        }
        let (pendingBeforeCancellation, failure, joinedAtReturn) = await cleanup.value
        // Join explicitly even against the broken cleanup, before any assertion
        // can leave this control with outstanding owned service work.
        try await read.value
        XCTAssertTrue(pendingBeforeCancellation, "A real entered service read must still be held before cancellation")
        XCTAssertTrue(state.released, "The actual worker must receive a signal rather than time out")
        print("Owned read cancellation control: pendingBeforeCancellation=\(pendingBeforeCancellation), " +
              "joinedAtCleanupReturn=\(joinedAtReturn), primaryPreserved=\(failure is PrimaryFailure)")
        XCTAssertTrue(failure is PrimaryFailure, "Owned read cleanup must preserve the original primary error")
        XCTAssertTrue(joinedAtReturn, "Owned read cleanup must join the real service lane before returning")
    }

    private func exerciseRevokedContinuation(delaySecret: Bool, holdSubmission: Bool) async throws {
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
                try await withInlineUsernameSubmissionControl(tab, enabled: holdSubmission, allowed: false) { action in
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
                    try action.admit()
                    release.signal()
                    try await Passwords.flushPendingOperations()
                    try await Task.sleep(for: .milliseconds(250))
                    expectEqual(try await js(tab.web, "password.value") as? String, "")
                }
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
        guard Passwords.save(origin: origin, account: "ada", password: "owned-secret", profileID: profile)
        else { throw XCTSkip("Disposable Keychain fixtures unavailable") }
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
            else { try await wait { try await js(tab.web, "password.value") as? String == expected } }
            expectEqual(try await js(tab.web, "password.value") as? String, expected)
            _ = try await js(tab.web, "user.value='typed'; password.value='typed-secret'; document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
            try await Task.sleep(for: .milliseconds(100))
            if privateMode || address.hasPrefix("http:") { expectTrue(tab.pendingSave == nil) }
            else {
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
        let (web, _) = try await fixture("<form><input id=name autocomplete=given-name><input id=password type=password></form>")
        expectTrue(try await fill(web))
        expectEqual(try await js(web, "document.getElementById('name').value") as? String, "")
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
        try await Task.sleep(for: .milliseconds(100))
        let target = capture.messages.last { $0["generate"] as? Bool == true }?["target"] as? String ?? "missing"
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["generated-fixture", target]), as: UTF8.self)
        expectTrue(try await js(web, "!!window.__vaneGenerate && window.__vaneGenerate.apply(null," + args + ")", world: Autofill.world) as? Bool == true)
        expectEqual(try await js(web, "[old.value,newPassword.value,confirmation.value].join('|')") as? String, "keep|generated-fixture|generated-fixture")
    }

    func testGeneratedPasswordRevalidatesConfirmationAfterSiteEvents() async throws {
        let (web, capture) = try await fixture("<form><input id=newPassword type=password autocomplete=new-password><input id=confirmation type=password autocomplete=new-password></form><script>newPassword.addEventListener('input',()=>{confirmation.autocomplete='current-password'});</script>")
        _ = try await js(web, "newPassword.focus()")
        try await Task.sleep(for: .milliseconds(100))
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

    func testCrossOriginAndDowngradedFormActionsDoNotReceiveCredentials() async throws {
        for action in ["https://other.example.test/login", "http://login.example.test/login"] {
            let (web, _) = try await fixture("<form action='\(action)'><input autocomplete=username><input id=password type=password></form>")
            expectFalse(try await fill(web))
            expectEqual(try await js(web, "password.value") as? String, "")
        }
    }

    func testUnmarkedOldAndNewPasswordsDoNotOfferAmbiguousGeneration() async throws {
        let (web, capture) = try await fixture("<form><input id=first type=password><input id=second type=password></form>")
        _ = try await js(web, "second.focus()")
        try await Task.sleep(for: .milliseconds(100))
        expectFalse(capture.messages.contains { $0["generate"] as? Bool == true })
    }

    func testRepeatedSubmissionOffersOnlyOneAttempt() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input type=password value=fixture></form>")
        _ = try await js(web, "document.forms[0].onsubmit=e=>e.preventDefault(); for(let i=0;i<3;i++) document.forms[0].requestSubmit()")
        try await Task.sleep(for: .milliseconds(150))
        expectEqual(capture.messages.filter { $0["password"] != nil }.count, 1)
    }

    func testVisibleLoginErrorRetractsItsUnverifiedAttempt() async throws {
        let (web, capture) = try await fixture("<form><input autocomplete=username value=ada><input id=password type=password value=fixture></form>")
        _ = try await js(web, "document.forms[0].onsubmit=e=>e.preventDefault(); document.forms[0].requestSubmit()")
        try await wait { capture.messages.contains { $0["attempt"] != nil } }
        let attempt = capture.messages.last { $0["attempt"] != nil }?["attempt"] as? String
        _ = try await js(web, "password.setAttribute('aria-invalid','true')")
        try await wait { capture.messages.contains { $0["rejectedAttempt"] != nil } }
        expectEqual(capture.messages.last { $0["rejectedAttempt"] != nil }?["rejectedAttempt"] as? String, attempt)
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
        var reportsKey = true
        override var isKeyWindow: Bool { reportsKey }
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

    func testFillsInsideTheGraceWindowDoNotAskAgainUntilLockOrExpiry() async throws {
        try await withGatedTab { tab, gate, prompt, _ in
            var elapsed = Duration.zero
            let start = ContinuousClock.now
            gate.now = { start + elapsed }
            @MainActor func fillAgain() async throws {
                _ = try await js(tab.web, "user.value=''; password.value=''")
                tab.fillChosen(host: "gate.example.test", account: "ada")
                try await wait(for: "a fill") { try await gatedValues(tab) == "ada|ada-secret" }
            }
            try await fillAgain()
            expectEqual(prompt.reasons.count, 1)
            elapsed = .seconds(120)
            try await fillAgain()
            expectEqual(prompt.reasons.count, 1, "A second fill two minutes later must not ask again")
            gate.revoke()
            try await fillAgain()
            expectEqual(prompt.reasons.count, 2, "A lock ends the window")
            elapsed = .seconds(120 + 300)
            try await fillAgain()
            expectEqual(prompt.reasons.count, 3, "The window ends after five minutes")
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

    func testRequirementTurnedOffFillsWithoutAsking() async throws {
        try await withGatedTab { tab, _, prompt, _ in
            UserDefaults.vane.set(false, forKey: PasswordFillGate.requiredKey)
            defer { UserDefaults.vane.removeObject(forKey: PasswordFillGate.requiredKey) }
            prompt.answer = false
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the fill") { try await gatedValues(tab) == "ada|ada-secret" }
            expectEqual(prompt.reasons.count, 0)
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

    func testPromptTakingKeyDoesNotCancelItsOwnFill() async throws {
        try await withGatedTab { tab, _, prompt, _ in
            prompt.answer = nil
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list from a real focus") { tab.passwordChoice != nil }
            tab.fillSelected()
            try await wait(for: "the prompt") { prompt.held.count == 1 }
            // What the system prompt does to the window, and what the page says about it.
            tab.closeChooser(.resign)
            tab.closeChooser(.blur)
            _ = try await js(tab.web, "password.blur(); password.focus()")
            try await Task.sleep(for: .milliseconds(100))
            prompt.held.removeFirst()(true)
            try await wait(for: "the authenticated fill") { try await gatedValues(tab) == "ada|ada-secret" }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(tab.passwordChoice, "The focus the prompt hands back must not reopen the list")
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
            expectTrue(try press(36, in: tab))
            try await wait(for: "Return in the focused field") { try await gatedValues(tab) == "ada|ada-secret" }
        }
    }

    func testPageFocusWhileTypingInNativeUIDoesNotArmTheChooser() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, prompt, reads in
            try typeInNativeField(of: tab)
            // WebKit calls this focus trusted although the keyboard is in the native field.
            _ = try await js(tab.web, """
                window.spins = 0;
                window.spin = setInterval(() => { elsewhere.focus(); password.focus(); window.spins++ }, 30)
                """)
            try await wait(for: "the page to focus its login repeatedly") {
                try await js(tab.web, "window.spins > 8 && document.activeElement === password") as? Bool == true
            }
            XCTAssertFalse(tab.pageHoldsKeyboard, "A script's focus() must not take the keyboard from a native field")
            XCTAssertNil(tab.passwordChoice, "A script's focus() must not open the list while the keyboard is elsewhere")
            expectFalse(try press(36, in: tab), "Return typed in native UI must reach it")
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(try await gatedValues(tab), "|")
            expectEqual(prompt.reasons.count, 0)
            expectEqual(reads.count, 0)
            // A window that is not key holds nobody's keyboard either.
            let window = try XCTUnwrap(tab.web.window as? KeyFixtureWindow)
            XCTAssertTrue(window.makeFirstResponder(tab.web))
            window.reportsKey = false
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(tab.passwordChoice, "Nor in a window that is not key")
            // The same script opens the list once the page really has the keyboard.
            window.reportsKey = true
            _ = try await js(tab.web, "clearInterval(window.spin); elsewhere.focus(); password.focus()")
            try await wait(for: "the list for a page that holds the keyboard") { tab.passwordChoice != nil }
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

    func testListAnswersKeysTypedIntoThePage() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, _, _ in
            _ = try await js(tab.web, "password.focus()")
            try await wait(for: "the list from a focus in the page") { tab.passwordChoice != nil }
            expectTrue(try press(125, in: tab))
            expectEqual(tab.passwordChoice?.selected, 1)
            expectTrue(try press(126, in: tab))
            expectEqual(tab.passwordChoice?.selected, 0)
            expectTrue(try press(125, in: tab))
            expectTrue(try press(36, in: tab))
            try await wait(for: "the chosen account") { try await gatedValues(tab) == "bob|bob-secret" }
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

    func testMenuOpenedListStillAnswersKeysWithoutPageFocus() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, _, _ in
            try typeInNativeField(of: tab)
            // Fill Password's list hangs under a field nobody has to be in; no page opened it.
            tab.passwordChoice = PasswordChoice(host: "gate.example.test", accounts: ["ada", "bob"],
                                               anchor: CGRect(x: 20, y: 20, width: 250, height: 40))
            expectTrue(try press(125, in: tab))
            expectEqual(tab.passwordChoice?.selected, 1)
        }
    }

    func testSecondFillDuringThePromptLeavesOnePromptOnScreen() async throws {
        try await withGatedTab(accounts: ["ada", "bob"]) { tab, _, prompt, _ in
            prompt.answer = nil
            tab.fillChosen(host: "gate.example.test", account: "ada")
            try await wait(for: "the prompt") { prompt.held.count == 1 }
            tab.fillChosen(host: "gate.example.test", account: "bob")
            try await Task.sleep(for: .milliseconds(250))
            expectEqual(prompt.reasons.count - prompt.dismissed, 1, "A superseded fill must not leave its prompt behind")
            // Whatever is answered late, only the prompt still on screen counts.
            for answer in prompt.held { answer(true) }
            try await wait(for: "the second choice") { try await gatedValues(tab) == "bob|bob-secret" }
        }
    }

}
