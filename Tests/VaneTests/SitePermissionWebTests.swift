import AppKit
import Darwin
import ObjectiveC
import ExtensionResourceBridge
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools

/// All devices are WebKit's synthetic test sources; no camera, microphone, or screen
/// is opened and no system authorization settings are changed by these fixtures.
@MainActor final class SitePermissionWebTests: XCTestCase {
    private var tab: Tab!
    private var window: NSWindow!
    private var server: CompatibilityServer!
    private var profile = UUID()
    private var recorder: PermissionFrameRecorder!
    private var decision: Task<WKPermissionDecision, Never>?
    private var locationProvider: PermissionLocationProvider!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        tab = fakeDevicesTab()
        locationProvider = try PermissionLocationProvider(web: tab.web)
        // XCTest has no foreground app window. Disable only this test view's
        // occlusion check so native geolocation requests reach the real delegate.
        XCTAssertTrue(tab.web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")))
        tab.web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        recorder = PermissionFrameRecorder()
        let controller = tab.web.configuration.userContentController
        controller.add(recorder, name: "permissionFixture")
        controller.addUserScript(WKUserScript(source: "webkit.messageHandlers.permissionFixture.postMessage(location.host)",
                                            injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tab.web
        window.makeKeyAndOrderFront(nil)
        server = try CompatibilityServer()
        try await compatibilityWait { self.server.port != nil }
    }

    override func tearDown() async throws {
        tab?.existingWeb?.configuration.userContentController.removeScriptMessageHandler(forName: "permissionFixture")
        tab?.tearDown()
        locationProvider?.stop()
        locationProvider = nil
        if let decision { _ = await decision.value }
        decision = nil; recorder = nil
        SitePermissions.resetAll(profileID: profile)
        window?.close()
        server?.stop()
        tab = nil; window = nil; server = nil
    }

    private func fakeDevicesTab() -> Tab {
        let configuration = Tab.configuration(profileID: profile)
        let preferences = configuration.preferences
        // Test-only WebKit preferences select fake capture devices.
        XCTAssertTrue(preferences.responds(to: NSSelectorFromString("_setMockCaptureDevicesEnabled:")))
        preferences.setValue(true, forKey: "mockCaptureDevicesEnabled")
        preferences.setValue(false, forKey: "getUserMediaRequiresFocus")
        preferences.setValue(true, forKey: "mockCaptureDevicesPromptEnabled")
        return Tab(popup: configuration, isPrivate: false, profileID: profile)
    }

    private var mediaScript: String {
        """
        window.request = () => {
          window.result = 'pending';
          navigator.mediaDevices.getUserMedia({video:true,audio:true}).then(s => {
            window.stream = s; window.result = 'granted';
          }).catch(e => { window.result = e.name; });
        };
        """
    }

    private func load(_ html: String, path: String = "/media") async throws {
        server.pages[path] = "<title>Permission fixture</title>" + html
        tab.go(try server.url(path))
        try await compatibilityWait { self.tab.web.title == "Permission fixture" && !self.tab.web.isLoading }
    }

    private func evaluate(_ code: String, frame: WKFrameInfo? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            tab.web.evaluateJavaScript(code, in: frame, in: .page) { result in
                continuation.resume(with: result.map { _ in () })
            }
        }
    }

    private func start(frame: WKFrameInfo? = nil) async throws {
        try await evaluate("request()", frame: frame)
        try await compatibilityWait { SitePermissions.activePrompt(in: self.window) != nil }
    }

    private func answer(_ response: NSApplication.ModalResponse) throws {
        try XCTUnwrap(SitePermissions.activePrompt(in: window)).finish(response)
    }

    /// Dispatch through the actual Objective-C selector that macOS 26 WebKit calls.
    /// This checks the compatibility ABI without requesting physical location or TCC.
    private func legacyLocation(frame: WKFrameInfo, origin: WKSecurityOrigin? = nil) throws
        -> Task<WKPermissionDecision, Never> {
        let selector = NSSelectorFromString(
            "_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:")
        let method = try XCTUnwrap(class_getInstanceMethod(Tab.self, selector))
        typealias Invoke = @convention(c) (AnyObject, Selector, WKWebView, WKSecurityOrigin,
            WKFrameInfo, @escaping @convention(block) (WKPermissionDecision) -> Void) -> Void
        let invoke = unsafeBitCast(method_getImplementation(method), to: Invoke.self)
        let tab = tab!, web = tab.web, top = origin ?? frame.securityOrigin
        return Task { await withCheckedContinuation { continuation in
            invoke(tab, selector, web, top, frame, { continuation.resume(returning: $0) })
        } }
    }

    func testLegacyLocationDelegatePresentsPromptAndRemembersSiteBlock() async throws {
        try await load("<p>Location request</p>")
        let main = try XCTUnwrap(recorder.mainFrame)
        decision = try legacyLocation(frame: main)
        try await compatibilityWait { SitePermissions.activePrompt(in: self.window) != nil }
        try answer(.alertThirdButtonReturn)
        let denied = await decision!.value
        XCTAssertEqual(denied, .deny)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        XCTAssertEqual(SitePermissions.remembered(scope: scope, type: .location), false)
        decision = try legacyLocation(frame: main)
        let repeated = await decision!.value
        XCTAssertEqual(repeated, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: window))
    }

    /// `<a href="#" onclick="locate()">`, or a page that goes to its next step in the click that asks.
    func testAPageThatChangesItsAddressAsItAsksIsStillAsked() async throws {
        try await load("<p>Location request</p>")
        let asking = try XCTUnwrap(recorder.mainFrame)
        try await evaluate("history.pushState(null, '', '/media#')")
        decision = try legacyLocation(frame: asking)
        try await compatibilityWait { SitePermissions.activePrompt(in: self.window) != nil }
        try answer(.alertThirdButtonReturn)
        let denied = await decision!.value
        XCTAssertEqual(denied, .deny)
    }

    func testLegacyLocationEmbeddedRequestCannotReuseSavedTopLevelAllow() async throws {
        let child = try server.url("/location-child", host: "localhost")
        server.pages["/location-child"] = "<p>Embedded location requester</p>"
        try await load("<iframe src='\(child.absoluteString)'></iframe>")
        let host = child.host()! + ":" + String(server.port!)
        try await compatibilityWait { self.recorder.frames[host] != nil }
        let frame = try XCTUnwrap(recorder.frames[host])
        let main = try XCTUnwrap(recorder.mainFrame)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: scope, type: .location, allow: true)
        decision = try legacyLocation(frame: frame, origin: main.securityOrigin)
        let denied = await decision!.value
        XCTAssertEqual(denied, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: window))
    }

    /// As in Chrome, speech recognition asks for the site's microphone and follows its answer.
    private func listen() async throws {
        try await load("""
        <script>window.listen = () => {
          window.result = 'pending';
          const r = new webkitSpeechRecognition(); r.continuous = true;
          r.onerror = e => { window.result = 'error:' + e.error; };
          r.onstart = () => { window.result = 'started'; };
          r.onend = () => { window.result += ':ended'; };
          r.start();
        };</script><p>Speech</p>
        """)
    }

    func testSpeechRecognitionAsksForTheMicrophone() async throws {
        try await listen()
        try await evaluate("listen()")
        try await compatibilityWait { SitePermissions.activePrompt(in: self.window) != nil }
        try answer(.alertThirdButtonReturn)
        try await compatibilityWait {
            try await self.tab.web.evaluateJavaScript("window.result") as? String == "error:not-allowed"
        }
    }

    func testSpeechRecognitionOnABlockedMicrophoneFailsWithoutAsking() async throws {
        try await listen()
        SitePermissions.remember(scope: try XCTUnwrap(SitePermissions.scope(for: tab)), type: .microphone, allow: false)
        try await evaluate("listen()")
        try await compatibilityWait {
            try await self.tab.web.evaluateJavaScript("window.result") as? String == "error:not-allowed"
        }
        XCTAssertNil(SitePermissions.activePrompt(in: window))
    }

    /// Stopping capture alone leaves a continuous recognition listening.
    func testRevokingTheMicrophoneEndsSpeechRecognition() async throws {
        try await listen()
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: scope, type: .microphone, allow: true)
        try await evaluate("listen()")
        try await compatibilityWait {
            let r = try await self.tab.web.evaluateJavaScript("window.result") as? String ?? ""
            return r != "pending"
        }
        let started = try await tab.web.evaluateJavaScript("window.result") as? String
        try XCTSkipUnless(started == "started", "WebKit started no recognition here: \(started ?? "nil")")
        try await Task.sleep(for: .milliseconds(1500))
        let running = try await tab.web.evaluateJavaScript("window.result") as? String
        XCTAssertEqual(running, "started", "continuous recognition keeps going until something stops it")
        try await evaluate("""
        window.held = 'pending';
        navigator.mediaDevices.getUserMedia({audio: true}).then(s => { window.heldTrack = s.getAudioTracks()[0]; window.held = 'live'; }); void 0
        """)
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("window.held") as? String == "live" }
        SitePermissions.remember(scope: scope, type: .microphone, allow: false)
        try await compatibilityWait {
            (try await self.tab.web.evaluateJavaScript("window.result") as? String ?? "").hasSuffix(":ended")
        }
        try await compatibilityWait {
            try await self.tab.web.evaluateJavaScript("window.heldTrack.readyState") as? String == "ended"
        }
        SitePermissions.remember(scope: scope, type: .microphone, allow: true)
        try await evaluate("""
        window.track = 'pending';
        navigator.mediaDevices.getUserMedia({audio: true}).then(s => {
          const t = s.getAudioTracks()[0]; window.track = t.readyState + ':' + t.muted; })
          .catch(e => { window.track = 'error:' + e.name; }); void 0
        """)
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("window.track") as? String != "pending" }
        let track = try await tab.web.evaluateJavaScript("window.track") as? String
        XCTAssertEqual(track, "live:false", "A later grant isn't left muted")
    }

    /// The previous page's microphone stop must not land on the next page's own request.
    func testAnAllowedPageAskingAsItLoadsKeepsItsMicrophone() async throws {
        try await load("<p>First</p>")
        SitePermissions.remember(scope: try XCTUnwrap(SitePermissions.scope(for: tab)), type: .microphone, allow: true)
        try await load("""
        <script>window.track = 'pending';
        navigator.mediaDevices.getUserMedia({audio: true}).then(s => { window.held = s.getAudioTracks()[0]; window.track = 'granted'; })
          .catch(e => { window.track = 'error:' + e.name; });</script><p>Second</p>
        """, path: "/second")
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("window.track") as? String != "pending" }
        try await Task.sleep(for: .milliseconds(300))
        let track = try await tab.web.evaluateJavaScript("window.track === 'granted' ? window.held.readyState + ':' + window.held.muted : window.track") as? String
        XCTAssertEqual(track, "live:false")
        XCTAssertEqual(tab.web.microphoneCaptureState, .active)
        XCTAssertTrue(DevicesHooks.inUse(tab.id), "a page that records is not unloaded in the background")
    }

    /// WebKit mutes every other page's capture as one starts; a call in another tab goes on.
    func testACallKeepsItsMicrophoneWhenAnotherTabStartsToRecord() async throws {
        let page = "<script>\(mediaScript)</script>"
        try await load(page)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: scope, type: .camera, allow: true)
        SitePermissions.remember(scope: scope, type: .microphone, allow: true)
        try await evaluate("request()")
        try await granted()
        try await evaluate("""
        window.back = 0;
        for (const track of window.stream.getTracks()) track.onunmute = () => window.back++;
        void 0
        """)

        let other = fakeDevicesTab()
        defer { other.tearDown() }
        other.web.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        tab.web.addSubview(other.web)
        other.go(try server.url("/media"))
        try await compatibilityWait { other.web.title == "Permission fixture" && !other.web.isLoading }
        _ = try await other.web.evaluateJavaScript("request(); 0")
        try await compatibilityWait { try await other.web.evaluateJavaScript("window.result") as? String == "granted" }
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("window.back") as? Int == 2 }
        try await compatibilityWait { self.tab.web.microphoneCaptureState == .active && self.tab.web.cameraCaptureState == .active }
        XCTAssertEqual(other.web.microphoneCaptureState, .active, "The call does not take it back from the other tab")
        XCTAssertEqual(other.web.cameraCaptureState, .active)
    }

    /// WebKit's page mute is one value for the sound and the capture: setting it opened a
    /// microphone that a headset or the call had muted.
    func testMutingATabLeavesItsMutedMicrophoneMuted() async throws {
        try await load("<script>\(mediaScript)</script>")
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: scope, type: .cameraAndMicrophone, allow: true)
        try await evaluate("request()")
        try await granted()
        tab.web.setMicrophoneCaptureState(.muted, completionHandler: nil)
        try await compatibilityWait { self.tab.web.microphoneCaptureState == .muted }
        for muted in [true, false] {
            TabAudio.toggleMute(tab)
            XCTAssertEqual(tab.web.value(forKey: "_mediaMutedState") as? UInt, muted ? 3 : 2, "1 is the sound, 2 the capture")
        }
        try await compatibilityWait { self.tab.web.cameraCaptureState == .active && self.tab.web.microphoneCaptureState == .muted }
    }

    /// Only SPI tells that a page is given a window or the screen (`Tab.capturing`), and nothing
    /// can be shared here: the question itself has to have an answer.
    func testWebKitSaysWhetherAPageIsGivenTheScreen() async throws {
        try await load("<p>First</p>")
        XCTAssertEqual(tab.web.value(forKey: "_displayCaptureState") as? Int, 0)
        XCTAssertFalse(tab.capturing)
    }

    func testJavaScriptLocationBlockReturnsPermissionDeniedAndPersists() async throws {
        try await load("<p>Location request</p>")
        try await visibleLocationDocument()
        try await evaluate("""
        window.result = 'pending';
        navigator.geolocation.getCurrentPosition(
          () => { window.result = 'granted'; }, e => { window.result = 'error:' + e.code + ':' + e.message; });
        """)
        try await locationPrompt()
        try answer(.alertThirdButtonReturn)
        try await compatibilityWait {
            try await self.tab.web.evaluateJavaScript("window.result.startsWith('error:1:')") as? Bool == true
        }
        try await locationContext()
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        XCTAssertEqual(SitePermissions.remembered(scope: scope, type: .location), false)
    }

    private func locationPrompt() async throws {
        try await locationContext()
        do {
            try await compatibilityWait {
                if SitePermissions.activePrompt(in: self.window) != nil { return true }
                return try await self.tab.web.evaluateJavaScript("window.result !== 'pending'") as? Bool == true
            }
        } catch {
            try await locationContext()
            throw error
        }
        try await locationContext()
        XCTAssertNotNil(SitePermissions.activePrompt(in: window), "WebKit must dispatch the site decision before returning a location result")
    }

    private func locationContext() async throws {
        let context = try await tab.web.evaluateJavaScript("JSON.stringify({result:window.result,secure:isSecureContext,url:location.href,visible:document.visibilityState,focus:document.hasFocus()})")
        let publicDelegate = tab.responds(to: NSSelectorFromString("webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:"))
        print("Native location fixture context: \(context ?? "missing"), windowVisible=\(window.isVisible), key=\(window.isKeyWindow), occlusion=\(window.occlusionState.rawValue), active=\(NSApp.isActive), providerStarts=\(locationProvider.starts), publicDelegate=\(publicDelegate), ownsDelegate=\(tab.web.uiDelegate === tab)")
    }

    private func visibleLocationDocument() async throws {
        try await locationContext()
        // WebKit queues geolocation permission requests while its page is hidden.
        // The XCTest host can be inactive even after makeKeyAndOrderFront().
        window.orderFrontRegardless()
        try await compatibilityWait {
            try await self.tab.web.evaluateJavaScript("document.visibilityState === 'visible'") as? Bool == true
        }
    }

    private func granted() async throws {
        try await compatibilityWait {
            let result = try await self.tab.web.evaluateJavaScript("window.result") as? String
            if result != "pending" && result != "granted" { throw NSError(domain: "MediaFixture-\(result ?? "missing")", code: 1) }
            return result == "granted"
        }
        XCTAssertEqual(tab.web.cameraCaptureState, .active)
        XCTAssertEqual(tab.web.microphoneCaptureState, .active)
        XCTAssertTrue(MediaState.shared.keepsRunning(tab), "A silent call or recording is in use")
    }

    func testAskRevokesActiveCameraAndPreservesMicrophone() async throws {
        try await load("<script>\(mediaScript)</script>")
        try await start()
        try answer(.alertSecondButtonReturn)
        try await granted()
        SiteControl.set(.camera, to: nil, on: tab)
        try await compatibilityWait { self.tab.web.cameraCaptureState == .none }
        let states = try await tab.web.evaluateJavaScript("stream.getTracks().map(t => t.kind + ':' + t.readyState).sort()") as? [String]
        XCTAssertEqual(states, ["audio:live", "video:ended"])
        XCTAssertEqual(tab.web.microphoneCaptureState, .active)
    }

    func testEmbeddedCaptureIsDeniedEvenWithSavedAllowForEitherOrigin() async throws {
        let child = try server.url("/child", host: "localhost")
        server.pages["/child"] = "<script>\(mediaScript)</script>"
        try await load("<iframe allow='camera *; microphone *' src='\(child.absoluteString)'></iframe>")
        try await compatibilityWait { self.recorder.frames[child.host()! + ":" + String(self.server.port!)] != nil }
        let frame = try XCTUnwrap(recorder.frames[child.host()! + ":" + String(server.port!)])
        let childScope = SitePermissions.Scope(url: child, profileID: profile)!
        let topScope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: childScope, type: .cameraAndMicrophone, allow: true)
        SitePermissions.remember(scope: topScope, type: .cameraAndMicrophone, allow: true)
        try await evaluate("request()", frame: frame)
        try await compatibilityWait { try await self.value("window.result", frame: frame) == "NotAllowedError" }
        XCTAssertNil(SitePermissions.activePrompt(in: window))
        XCTAssertEqual(tab.web.cameraCaptureState, .none)
        XCTAssertEqual(tab.web.microphoneCaptureState, .none)
    }

    func testAFrameOfThePagesOwnOriginAsksAsThePage() async throws {
        server.pages["/own-child"] = "<script>\(mediaScript)</script>"
        try await load("<iframe src='/own-child'></iframe>")
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("typeof frames[0].request") as? String == "function" }
        try await evaluate("frames[0].request()")
        try await compatibilityWait { SitePermissions.activePrompt(in: self.window) != nil }
        try answer(.alertSecondButtonReturn)
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("frames[0].result") as? String == "granted" }
        XCTAssertEqual(tab.web.cameraCaptureState, .active)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        XCTAssertEqual(SitePermissions.remembered(scope: scope, type: .cameraAndMicrophone), true)
    }

    private func value(_ code: String, frame: WKFrameInfo) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            tab.web.evaluateJavaScript(code, in: frame, in: .page) { result in
                continuation.resume(with: result.map { $0 as? String })
            }
        }
    }

    func testSameURLReplacedEmbeddedFrameCannotPresentOrSaveLatePermission() async throws {
        let child = try server.url("/child", host: "localhost")
        server.pages["/child"] = "<p>frame</p>"
        try await load("<iframe src='\(child.absoluteString)'></iframe>")
        let host = child.host()! + ":" + String(server.port!)
        try await compatibilityWait { self.recorder.frames[host] != nil }
        let oldFrame = try XCTUnwrap(recorder.frames[host])
        recorder.frames.removeValue(forKey: host)
        try await evaluate("document.querySelector('iframe').src = document.querySelector('iframe').src")
        try await compatibilityWait { self.recorder.frames[host] != nil }
        let main = try XCTUnwrap(recorder.mainFrame)
        var result: WKPermissionDecision?
        tab.webView(tab.web, requestMediaCapturePermissionFor: main.securityOrigin, initiatedByFrame: oldFrame,
                    type: .camera, decisionHandler: { result = $0 })
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: window))
        XCTAssertTrue(SitePermissions.all(profileID: profile).isEmpty)
    }

    func testMainFrameNavigationBeforeInitialSnapshotCannotSavePermission() async throws {
        try await load("<p>original</p>")
        let main = try XCTUnwrap(recorder.mainFrame)
        decision = Task { await withCheckedContinuation { continuation in
            self.tab.webView(self.tab.web, requestMediaCapturePermissionFor: main.securityOrigin,
                             initiatedByFrame: main, type: .camera) { decision in
                // Invalidate synchronously before the handler's Task gets its first turn.
                continuation.resume(returning: decision)
            }
            self.tab.endPermissionDocument()
        } }
        let result = await decision!.value
        XCTAssertEqual(result, .deny)
        XCTAssertNil(SitePermissions.activePrompt(in: window))
        XCTAssertTrue(SitePermissions.all(profileID: profile).isEmpty)
    }

    func testAllowOnceExpiresAfterNavigationAndRejectionCannotStartCapture() async throws {
        let html = "<script>\(mediaScript)</script>"
        try await load(html)
        try await start()
        try answer(.alertFirstButtonReturn)
        try await granted()
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        XCTAssertNil(SitePermissions.remembered(scope: scope, type: .cameraAndMicrophone))
        try await load(html, path: "/next")
        try await compatibilityWait { self.tab.web.cameraCaptureState == .none && self.tab.web.microphoneCaptureState == .none }
        try await start()
        try answer(.alertThirdButtonReturn)
        try await compatibilityWait { try await self.tab.web.evaluateJavaScript("window.result") as? String == "NotAllowedError" }
        XCTAssertEqual(SitePermissions.effective(scope: scope, type: .cameraAndMicrophone), false)
    }

    func testPersistentAllowSurvivesNavigationWithoutAnotherSheet() async throws {
        let html = "<script>\(mediaScript)</script>"
        try await load(html)
        try await start()
        try answer(.alertSecondButtonReturn)
        try await granted()
        try await load(html, path: "/next")
        let state = try await tab.web.callAsyncJavaScript("return (await navigator.permissions.query({ name: 'camera' })).state;",
                                                          arguments: [:], in: nil, contentWorld: .page) as? String
        XCTAssertEqual(state, "granted", "a page hears that it need not ask")
        try await evaluate("request()")
        try await granted()
        XCTAssertNil(SitePermissions.activePrompt(in: window))
    }

    func testTeardownStopsSyntheticCaptureEvenWhenWebViewIsRetained() async throws {
        try await load("<script>\(mediaScript)</script>")
        try await start()
        try answer(.alertFirstButtonReturn)
        try await granted()
        let retained = tab.web
        tab.tearDown()
        try await compatibilityWait { retained.cameraCaptureState == .none && retained.microphoneCaptureState == .none }
    }

}

/// WebKit's C geolocation provider replaces the physical source, below the real
/// JavaScript/delegate permission path. ABI: WKGeolocationManager.h provider V0.
/// https://github.com/WebKit/WebKit/blob/6403505/Source/WebKit/UIProcess/API/C/WKGeolocationManager.h
@MainActor private final class PermissionLocationProvider {
    private(set) var starts = 0
    private typealias SetProvider = @convention(c) (UnsafeRawPointer, UnsafeRawPointer?) -> Void
    private typealias Create = @convention(c) (Double, Double, Double, Double) -> UnsafeRawPointer
    private typealias Update = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Void
    private typealias Release = @convention(c) (UnsafeRawPointer) -> Void
    private let web: WKWebView
    private let manager: UnsafeRawPointer
    private let setProvider: SetProvider
    private let create: Create
    private let update: Update
    private let release: Release

    init(web: WKWebView) throws {
        self.web = web // Keep the actual native page/context alive until stop() removes the callback.
        let symbols = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        func symbol<T>(_ name: String, _: T.Type) throws -> T {
            unsafeBitCast(try XCTUnwrap(dlsym(symbols, name), "Missing WebKit test symbol: \(name)"), to: T.self)
        }
        // Test-only system WebKit SPI: bind the synthetic provider to this actual
        // page's context, without constructing or configuring deprecated pools.
        let selector = NSSelectorFromString("_pageRefForTransitionToWKWebView")
        XCTAssertTrue(web.responds(to: selector))
        let method = try XCTUnwrap(class_getInstanceMethod(WKWebView.self, selector))
        typealias Page = @convention(c) (WKWebView, Selector) -> UnsafeRawPointer
        let getPage = unsafeBitCast(method_getImplementation(method), to: Page.self)
        typealias Context = @convention(c) (UnsafeRawPointer) -> UnsafeRawPointer
        let getContext = try symbol("WKPageGetContext", Context.self)
        let getManager = try symbol("WKContextGetGeolocationManager", Context.self)
        manager = getManager(getContext(getPage(web, selector)))
        setProvider = try symbol("WKGeolocationManagerSetProvider", SetProvider.self)
        create = try symbol("WKGeolocationPositionCreate", Create.self)
        update = try symbol("WKGeolocationManagerProviderDidChangePosition", Update.self)
        release = try symbol("WKRelease", Release.self)
        typealias Start = @convention(c) (UnsafeRawPointer, UnsafeRawPointer?) -> Void
        let start: Start = { manager, client in
            MainActor.assumeIsolated {
                let source = Unmanaged<PermissionLocationProvider>.fromOpaque(client!).takeUnretainedValue()
                source.starts += 1
                let position = source.create(Date().timeIntervalSince1970, 50.644358, 3.345453, 2.53)
                source.update(manager, position)
                source.release(position)
            }
        }
        // V0: int version + alignment, clientInfo, startUpdating, stopUpdating.
        let provider: [UInt] = [0, UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()),
                                unsafeBitCast(start, to: UInt.self), 0]
        provider.withUnsafeBytes { setProvider(manager, $0.baseAddress) }
    }

    func stop() { setProvider(manager, nil) }
}

@MainActor private final class PermissionFrameRecorder: NSObject, WKScriptMessageHandler {
    var frames: [String: WKFrameInfo] = [:]
    var mainFrame: WKFrameInfo?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let host = message.body as? String else { return }
        frames[host] = message.frameInfo
        if message.frameInfo.isMainFrame { mainFrame = message.frameInfo }
    }
}
