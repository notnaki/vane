import AppKit
import WebKit
import VaneCore

/// When the user last pressed a key or clicked in a tab's page. Every frame reports, since a
/// click in an embedded frame activates the page around it; Escape activates nothing.
@MainActor enum UserInput {
    static let world = WKContentWorld.vane
    static let messageName = "vaneUserInput"
    static let script = """
    (() => {
      const report = () => webkit.messageHandlers.\(messageName)?.postMessage(1);
      addEventListener('keydown', e => { if (e.isTrusted && !e.repeat && e.key !== 'Escape') report(); }, true);
      for (const type of ['pointerdown', 'touchend']) addEventListener(type, e => { if (e.isTrusted) report(); }, true);
      // VoiceOver and Voice Control press with a bare click.
      addEventListener('click', e => { if (e.isTrusted) report(); }, true);
    })();
    """
}

/// WKFrameInfo identifies a frame, which can outlive many same-origin documents.
/// An isolated-world token distinguishes those documents without trusting page code.
@MainActor final class SitePermissionDocument {
    static let world = WKContentWorld.vane
    static let script = """
    (() => {
      const fresh = () => Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16)).join('-');
      let click = -Infinity;
      addEventListener('click', e => { if (e.isTrusted) click = performance.now(); }, true);
      const state = { token: fresh(), alive: true, get clicked() { return performance.now() - click < 5000; } };
      globalThis.__vanePermissionDocument = state;
      addEventListener('pagehide', () => { state.alive = false; });
      addEventListener('pageshow', e => { if (e.persisted) { state.token = fresh(); state.alive = true; } });
    })();
    """

    private weak var tab: Tab?
    private weak var web: WKWebView?
    private weak var window: NSWindow?
    /// nil, the main frame, for a frame of the page's own: what it is granted lasts as long as the page.
    private let frame: WKFrameInfo?
    private let generation: UInt
    private let token: String
    let scope: SitePermissions.Scope
    /// The user clicked in the page just before it asked. `navigator.userActivation` can't
    /// say so here: `evaluateJavaScript` runs as a user gesture itself.
    let clicked: Bool

    private init(tab: Tab, web: WKWebView, window: NSWindow, frame: WKFrameInfo?,
                 scope: SitePermissions.Scope, generation: UInt, token: String, clicked: Bool) {
        self.tab = tab; self.web = web; self.window = window; self.frame = frame
        self.scope = scope; self.generation = generation; self.token = token; self.clicked = clicked
    }

    static func capture(tab: Tab, web: WKWebView, topOrigin: WKSecurityOrigin,
                        frame: WKFrameInfo, generation: UInt, window: NSWindow) async -> SitePermissionDocument? {
        let main: WKFrameInfo? = frame.isMainFrame ? frame : nil
        guard frame.webView === web, tab.existingWeb === web,
              tab.permissionGeneration == generation, web.window === window, window.isVisible, !web.isOutOfSight,
              let top = scope(topOrigin, tab: tab), top == SitePermissions.scope(for: tab),
              let requesting = scope(frame.securityOrigin, tab: tab), requesting == top,
              // Not its address: `<a href="#" onclick="locate()">` changes that in the click that asks.
              // `generation` tells a new document from the one that asked.
              let snapshot = await snapshot(web, frame: main), snapshot.alive else { return nil }
        let document = SitePermissionDocument(tab: tab, web: web, window: window, frame: main,
                                              scope: requesting, generation: generation, token: snapshot.token,
                                              clicked: snapshot.clicked)
        return document.ownerIsCurrent ? document : nil
    }

    private static func scope(_ origin: WKSecurityOrigin, tab: Tab) -> SitePermissions.Scope? {
        SitePermissions.Scope(scheme: origin.protocol, host: origin.host, port: origin.port,
                              profileID: tab.profileID, privateTabID: tab.isPrivate ? tab.id : nil)
    }

    var ownerIsCurrent: Bool {
        guard let tab, let web, let window else { return false }
        return tab.existingWeb === web && tab.permissionGeneration == generation
            && web.window === window && window.isVisible && !web.isOutOfSight
    }

    func isCurrent() async -> Bool {
        guard ownerIsCurrent, let web, let value = await Self.snapshot(web, frame: frame) else { return false }
        return ownerIsCurrent && value.alive && value.token == token
    }

    private struct Snapshot: Decodable { let token: String; let alive: Bool; let clicked: Bool }
    private static func snapshot(_ web: WKWebView, frame: WKFrameInfo?) async -> Snapshot? {
        let value: String? = await withCheckedContinuation { continuation in
            web.evaluateJavaScript("JSON.stringify(globalThis.__vanePermissionDocument)",
                                   in: frame, in: world) { result in
                continuation.resume(returning: (try? result.get()) as? String)
            }
        }
        return value.flatMap { try? JSONDecoder().decode(Snapshot.self, from: Data($0.utf8)) }
    }
}

extension Tab {
    /// Real input reached this page in the last five seconds, Chrome's transient activation.
    package var hasRecentUserInput: Bool {
        userInputAt.map { ContinuousClock.now - $0 < .seconds(5) } ?? false
    }
    /// A click or a key went to the page since it opened: its own report, or for a frame that
    /// can't run script, the window's. What is in its own small window still runs its code.
    func hadInput(in web: WKWebView) -> Bool {
        hasRecentUserInput || DocumentPictureInPicture.window(of: self)?.tab.hasRecentUserInput == true
            || AutoDownloads.input(to: web, previous: inputBeforeDocument) != inputBeforeDocument
    }

    /// Stop both devices through supported WebKit APIs even if another owner retains
    /// the view during teardown. Location/display tracks end with WebKit's document.
    /// A navigation that has only started may turn into a download, a 204 or a Stop, with
    /// the page and its call still there: only its open question goes.
    func endPermissionDocument(navigationStarted: Bool = false) {
        ExternalApps.dismiss(for: self)
        DevicesHooks.endDocument(id, navigationStarted)
        if !navigationStarted { TabShareHooks.documentEnded(self) }
        permissionGeneration &+= 1
        SitePermissions.endDocument(tabID: id, navigationStarted: navigationStarted)
        guard !navigationStarted else { return }
        DocumentPictureInPicture.window(of: self)?.window?.close()
        userInputAt = nil
        inputBeforeDocument = AutoDownloads.lastInput
        existingWeb?.setCameraCaptureState(.none, completionHandler: nil)
        existingWeb?.stopMicrophone()
    }

    /// WebKit lets one page capture at a time: one given the microphone, the camera or the screen
    /// mutes all three in every other page, for good, and a call in another tab goes silent. In
    /// Chrome both go on, so what the page had comes back. What the page or a headset muted stays so.
    ///
    /// Only that mutes a page's screen capture (4) as well. Taking its microphone and camera
    /// back must not mute the page that asked in turn, and does not: WebKit does that only once
    /// none of a page's mutes is left, and the one of system audio is.
    @objc(_webView:mediaCaptureStateDidChange:)
    func mediaCaptureStateDidChange(_ w: WKWebView, state: UInt) {
        guard existingWeb === w else { return }
        guard w.responds(to: NSSelectorFromString("_mediaMutedState")),
              (w.value(forKey: "_mediaMutedState") as? UInt ?? 0) & 4 != 0 else {
            ownCapture = (w.microphoneCaptureState, w.cameraCaptureState)
            return
        }
        // Another user's session is in front: WebKit muted every page, and will undo it itself.
        guard (CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionOnConsoleKey"] as? Bool != false else { return }
        if ownCapture.microphone != .muted { w.setMicrophoneCaptureState(.active, completionHandler: nil) }
        if ownCapture.camera != .muted { w.setCameraCaptureState(.active, completionHandler: nil) }
        let share = NSSelectorFromString("_setDisplayCaptureState:completionHandler:")
        guard w.responds(to: share) else { return }
        typealias SetState = @convention(c) (AnyObject, Selector, Int, AnyObject?) -> Void
        unsafeBitCast(w.method(for: share), to: SetState.self)(w, share, 1, nil)
    }
}

extension WKWebView {
    /// Stopping capture leaves speech recognition listening; a mute is what ends it.
    func stopMicrophone() {
        // Back to back: waiting for the mute's reply would let a new page's mic grant land
        // in between and be stopped.
        setMicrophoneCaptureState(.muted, completionHandler: nil)
        setMicrophoneCaptureState(.none, completionHandler: nil)
    }
}
