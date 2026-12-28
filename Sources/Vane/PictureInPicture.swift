import AppKit
import WebKit

extension WKContentWorld {
    /// The one isolated world Vane's own page scripts share. WebKit builds a separate JS
    /// global for every world in every frame (about 0.25 MB each, measured), so fifteen
    /// worlds cost a few MB per tab plus about 1 MB per iframe. Scripts here keep their
    /// state in closures and `__vane…` names, and each handler name is unique. Autofill,
    /// Boosts and the Chrome Web Store page keep their own worlds on purpose.
    package static let vane = WKContentWorld.world(name: "vane")
}

/// Picture-in-picture. WebKit already puts a PiP button in its own media controls, so this
/// exists for the two things the page's controls cannot do: put it on a menu item and a
/// rebindable key, and let the rest of the app know a tab is playing in a detached window.
///
/// ponytail: driven from JS, because macOS has no API for this — WKWebView's
/// `allowsPictureInPictureMediaPlayback` is `API_AVAILABLE(ios(9_0))` and does not exist
/// here. `webkitSetPresentationMode` is the same non-standard hook Safari's own UI uses.
@MainActor package enum PictureInPicture {
    static let messageName = "vanepip"

    /// Injected at document end, all frames: a video worth detaching is very often in an
    /// iframe (every embedded player is), unlike the password form, which must stay
    /// main-frame only.
    static let script = """
    (function () {
      // Whether *we* detached this page's video on the way out of the tab. Kept in the page
      // rather than in Swift because it dies with the video it is about: a navigation takes
      // both away, and coming back to a tab must never yank a PiP window the user opened.
      var autoed = false, minimized = false, presented = null, presentationRequest = 0, presentationEvent = null;
      // Weakly held: a player the page removed would otherwise keep its media and its whole
      // detached tree for the life of the page.
      function current() { var v = presented && presented.deref(); return v && (v.isConnected || inPiP(v)) ? v : null; }
      function inPiP(v) { return v.webkitPresentationMode === 'picture-in-picture'; }
      // Whether the inline that is about to happen is one *we* asked for. The PiP window's
      // return button leaves picture-in-picture still playing, which is the user asking for the tab
      // back; this is how that is told apart from our own auto-exit.
      var ours = false;
      // The mode before this one. Leaving *fullscreen* lands in the same listener as
      // leaving picture-in-picture, still playing, and only the latter is that button.
      var last = 'inline';
      function biggest(which) {
        var vs = Array.prototype.slice.call(document.querySelectorAll('video'));
        if (which) { vs = vs.filter(which); }
        if (!vs.length) { return null; }
        vs.sort(function (a, b) {
          return b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight;
        });
        return vs[0];
      }
      // Muted is the tell of a decorative loop: autoplay only works muted, so Apple's
      // product animations and hero reels all are. What the user is watching makes sound,
      // except a call: WebRTC shows the camera muted and plays the voice through <audio>.
      function silent(v) {
        var live = window.MediaStream && v.srcObject instanceof MediaStream;
        return !live && (v.muted || !v.volume);
      }
      function watched(v) { return !v.paused && !v.ended && !!v.videoWidth && !silent(v); }
      // Fires on the video element; captured at the document so one listener covers videos
      // added later by the player.
      document.addEventListener('webkitpresentationmodechanged', changed, true);
      // The page can take the video away while its window is up: the video's events no longer
      // come up to the document then.
      function detached(e) { if (!e.target.isConnected) { changed(e); } }
      function changed(e) {
        var mode = e.target && e.target.webkitPresentationMode;
        if (!mode) { return; }
        // Another video of the page going to full screen and back is no word on this one.
        var floating = current();
        if (floating && floating !== e.target && inPiP(floating) && !inPiP(e.target)) { return; }
        presentationRequest++;
        presentationEvent = { request: presentationRequest, mode: mode, video: new WeakRef(e.target) };
        if (mode === 'picture-in-picture') {
          presented = presentationEvent.video;
          e.target.addEventListener('webkitpresentationmodechanged', detached);
        }
        var mine = ours;
        ours = false;
        var from = last;
        last = mode;
        // Left picture-in-picture by any route (the PiP window's own close button, the
        // page's controls, going fullscreen), so our claim on it is over. Without this a
        // detach the *user* started next would be read as ours and yanked back inline.
        if (mode !== 'picture-in-picture') { autoed = false; }
        webkit.messageHandlers.vanepip.postMessage({mode: mode, source: e.target.getAttribute('data-vane-media-source')});
        // The PiP window has two buttons and the page cannot see either. WebCore tells them
        // apart for us: -pipActionStop: (×) pauses the element and *then* exits, while
        // -pipShouldClose: (the return button) exits still playing. So an inline nobody here asked for, with
        // the video still running, is the user hitting it: "put this back and take me to it".
        // × lands here paused and says nothing extra: the video is home, and no tab switches.
        if (mode === 'inline' && from === 'picture-in-picture' && !mine && !e.target.paused) {
          webkit.messageHandlers.vanepip.postMessage('return');
        }
      }
      // An embed the page takes away closes its video's window with no event left to say so.
      window.addEventListener('pagehide', function () {
        var v = current();
        if (v && inPiP(v)) { webkit.messageHandlers.vanepip.postMessage({mode: 'inline'}); }
      });
      // Auto picture-in-picture: called on the way out of a tab and on the way back in.
      // Everything it refuses to do is a named reason, so a page that will not detach can
      // be asked why from the inspector rather than guessed at.
      function auto(enter, minW, minH) {
        // A page can have a bigger video than the one being watched, paused or a silent loop.
        var v = enter ? biggest(watched) || biggest() : current() || biggest();
        if (!v || !v.webkitSetPresentationMode) { return 'unsupported'; }
        if (enter) {
          if (minimized) { return 'minimized'; }
          if (v.paused || v.ended) { return 'idle'; }
          // An <audio> is never a candidate, and neither is a <video> carrying an
          // audio-only stream: videoWidth is 0 until there are actual frames.
          if (!v.videoWidth || !v.videoHeight) { return 'audio'; }
          if (silent(v)) { return 'muted'; }
          // A thumbnail, a hero loop or a tracking pixel is not what the user is watching.
          if (v.clientWidth < minW || v.clientHeight < minH) { return 'small'; }
          var out = current();
          if (v.webkitPresentationMode !== 'inline' || (out && inPiP(out))) { return 'already'; }
          presented = new WeakRef(v);
          v.webkitSetPresentationMode('picture-in-picture');
          autoed = true;
          return 'pip';
        }
        minimized = false;
        if (autoed && v.webkitPresentationMode === 'picture-in-picture') {
          ours = true;
          v.webkitSetPresentationMode('inline');
          autoed = false;
          return 'inline';
        }
        return 'kept';
      }
      // Option-Cmd-P. Whatever it does, this detach is the user's from here on: coming back to the
      // tab must not undo a picture-in-picture they asked for by hand.
      async function toggle() {
        var request = ++presentationRequest;
        // The one that is out, or put away in the tray; else what is playing now, before the
        // one that was out last.
        var was = current(), v = was && (minimized || inPiP(was)) ? was : biggest(watched) || was || biggest();
        minimized = false;
        if (!v || !v.webkitSetPresentationMode) { return 'unsupported'; }
        var next = v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
        ours = (next === 'inline');
        v.webkitSetPresentationMode(next);
        autoed = false;
        // WebKit can still be completing the previous host's cleanup when the user
        // reopens PiP. Confirm entry rather than losing that request in the transition.
        if (next === 'picture-in-picture') {
          for (var i = 0; i < 40; i++) {
            if (v.webkitPresentationMode === next) { return next; }
            await new Promise(function (resolve) { setTimeout(resolve, 50); });
            if (v.webkitPresentationMode === next) { return next; }
            if (!v.isConnected || request !== presentationRequest) { return 'idle'; }
            v.webkitSetPresentationMode(next);
          }
          return 'busy';
        }
        return next;
      }
      async function minimize() {
        var request = ++presentationRequest;
        var v = current() || biggest();
        if (!v || v.webkitPresentationMode !== 'picture-in-picture') { return 'idle'; }
        var playing = !v.paused && !v.ended;
        // Programmatic inline keeps playback and does not request the tab back.
        ours = true;
        minimized = true;
        autoed = false;
        // A request during the native opening animation can be ignored. Confirm the
        // inline transition, retrying while that animation finishes, before claiming success.
        for (var i = 0; i < 20; i++) {
          // Only this request's inline event can settle it. A newer entry/command
          // owns playback now and must not be closed or resumed by this old exit.
          var expectedInline = presentationEvent && presentationEvent.request === request + 1 &&
            presentationEvent.video.deref() === v && presentationEvent.mode === 'inline';
          if (presentationRequest !== request &&
              !(expectedInline && presentationRequest === request + 1 && v.webkitPresentationMode === 'inline')) {
            return 'busy';
          }
          if (v.webkitPresentationMode !== 'picture-in-picture') {
            if (playing && v.paused) { await v.play(); }
            return 'minimized';
          }
          ours = true;
          v.webkitSetPresentationMode('inline');
          await new Promise(function (resolve) { setTimeout(resolve, 50); });
        }
        minimized = false;
        return 'busy';
      }
      function playback() {
        var v = current();
        if (!v || v.webkitPresentationMode !== 'picture-in-picture') { return null; }
        var ranges = [];
        for (var i = 0; i < Math.min(v.seekable.length, 32); i++) {
          ranges.push([v.seekable.start(i), v.seekable.end(i)]);
        }
        return { playing: !v.paused && !v.ended,
          position: Number.isFinite(v.currentTime) ? v.currentTime : 0,
          duration: Number.isFinite(v.duration) ? v.duration : null, ranges: ranges };
      }
      async function control(command, value) {
        var v = current();
        if (!v || v.webkitPresentationMode !== 'picture-in-picture') { return false; }
        if (command === 'pause') {
          presentationRequest++;
          // One person in a call: nothing on the page would start them again.
          if (!(window.MediaStream && v.srcObject instanceof MediaStream)) { v.pause(); }
          return true;
        }
        if (command === 'playpause') {
          presentationRequest++;
          if (v.paused || v.ended) { await v.play(); } else { v.pause(); }
          return true;
        }
        if (!Number.isFinite(value) || !v.seekable.length) { return false; }
        if (command !== 'skip' && command !== 'seek') { return false; }
        var wanted = command === 'skip' ? v.currentTime + value : value;
        if (!Number.isFinite(wanted)) { return false; }
        var best = null, distance = Infinity;
        for (var i = 0; i < v.seekable.length; i++) {
          var candidate = Math.min(v.seekable.end(i), Math.max(v.seekable.start(i), wanted));
          if (Math.abs(candidate - wanted) < distance) {
            best = candidate; distance = Math.abs(candidate - wanted);
          }
        }
        if (!Number.isFinite(best)) { return false; }
        v.currentTime = best;
        return true;
      }
      // evaluateJavaScript(in: nil) only ever reaches the main frame, and the video worth
      // detaching is usually in an iframe, so a frame that holds one says so and Swift
      // remembers which frame to aim the toggle at. The last to say so wins, a tiny ad that
      // loads after the player too, until one plays: see `aim`.
      document.addEventListener('loadedmetadata', function () {
        webkit.messageHandlers.vanepip.postMessage('has-video');
      }, true);
      if (biggest()) { webkit.messageHandlers.vanepip.postMessage('has-video'); }
      // Non-writable and non-enumerable: a page cannot swap either helper for its own
      // function and have us call it. ponytail: the names are still *readable*, so a page
      // that goes looking can tell it is in Vane. Ceiling: no global at all, which needs the
      // handler map somewhere a page cannot reach; see MediaPlayer.swift for why that is
      // not free.
      Object.defineProperty(window, '__vanePiP', { value: toggle });
      Object.defineProperty(window, '__vanePiPAuto', { value: auto });
      Object.defineProperty(window, '__vanePiPMinimize', { value: minimize });
      Object.defineProperty(window, '__vanePiPPlayback', { value: playback });
      Object.defineProperty(window, '__vanePiPControl', { value: control });
      Object.defineProperty(window, '__vanePiPAutoOwned', { value: function () {
        var v = current();
        return !!(autoed && v && v.webkitPresentationMode === 'picture-in-picture');
      } });
    })();
    """

    /// The script and its message handler live in their own content world, so `__vanePiP`
    /// is not on the page's `window` at all: a page cannot replace it, and a page's own
    /// `__vanePiP` cannot reach us. The media bridge cannot do this — see MediaPlayer.swift.
    static let world = WKContentWorld.vane

    struct Playback: Equatable {
        let playing: Bool
        let position: Double
        let duration: Double?
        let ranges: [ClosedRange<Double>]

        init?(from body: Any) {
            guard let value = body as? [String: Any], let playing = value["playing"] as? Bool,
                  let position = value["position"] as? Double, position.isFinite, position >= 0,
                  let raw = value["ranges"] as? [[Double]], raw.count <= 32 else { return nil }
            self.playing = playing
            self.position = position
            let duration = value["duration"] as? Double
            self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ranges = raw.compactMap {
                guard $0.count == 2, $0[0].isFinite, $0[1].isFinite,
                      $0[0] >= 0, $0[1] > $0[0] else { return nil }
                return $0[0]...$0[1]
            }
        }
    }

    enum Control { case playpause, pause, skip(Double), seek(Double) }

    static func playback(_ tab: Tab, then: @escaping @MainActor (Playback?) -> Void) {
        guard tab.pictureInPicture, let web = tab.existingWeb, let frame = tab.pipFrame else { then(nil); return }
        web.callAsyncJavaScript("return window.__vanePiPPlayback && window.__vanePiPPlayback();",
                                arguments: [:], in: frame, in: world) { [weak tab] result in
            guard let tab, tab.existingWeb === web, tab.pictureInPicture, tab.pipFrame === frame else { then(nil); return }
            if case .success(let body) = result { then(Playback(from: body)) }
            else { then(nil) }
        }
    }

    static func control(_ command: Control, tab: Tab, then: (@MainActor (Bool) -> Void)? = nil) {
        guard tab.pictureInPicture, let web = tab.existingWeb, let frame = tab.pipFrame else { then?(false); return }
        let name: String
        let value: Double
        switch command {
        case .playpause: name = "playpause"; value = 0
        case .pause: name = "pause"; value = 0
        case .skip(let seconds): name = "skip"; value = seconds
        case .seek(let position): name = "seek"; value = position
        }
        guard value.isFinite else { then?(false); return }
        web.callAsyncJavaScript("return await (window.__vanePiPControl && window.__vanePiPControl(command, value));",
                                arguments: ["command": name, "value": value], in: frame, in: world) { [weak tab] result in
            guard let tab, tab.existingWeb === web, tab.pictureInPicture, tab.pipFrame === frame else { then?(false); return }
            if case .success(let reply) = result { then?(reply as? Bool == true) }
            else { then?(false) }
        }
    }

    package static func toggle(_ tab: Tab?) {
        guard let tab else { return }
        if tab.inMeetCall { CallPopout.toggle(tab); return }
        if tab.pictureInPicture {
            minimize(tab) { [weak tab] ok in
                if ok, let tab { exitIfAuto(tab) }
            }
            return
        }
        PiPMinimizeControls.prepare(for: tab)
        aim(tab)
        let web = tab.web
        let frame = tab.pipFrame
        web.callAsyncJavaScript("return await (window.__vanePiP && window.__vanePiP());",
                                arguments: [:], in: frame, in: world) { [weak tab] result in
            guard let tab, tab.existingWeb === web, tab.pipFrame === frame else { return }
            if case .failure = result { tab.pipFrame = nil }
        }
    }

    static func minimize(_ tab: Tab, then: (@MainActor (Bool) -> Void)? = nil) {
        PiPMinimizeControls.prepareToExit(tab)
        let web = tab.web
        let frame = tab.pipFrame
        web.callAsyncJavaScript("return await (window.__vanePiPMinimize && window.__vanePiPMinimize());",
                                arguments: [:], in: tab.pipFrame, in: world) { [weak tab] result in
            guard let tab, tab.existingWeb === web, tab.pipFrame === frame else { then?(false); return }
            let ok: Bool
            if case .success(let reply) = result { ok = reply as? String == "minimized" }
            else { ok = false }
            if !ok { PiPMinimizeControls.resumeAfterFailedExit(tab) }
            then?(ok)
        }
    }

    /// Runs `js` in the frame that announced a video. A frame that has gone without a
    /// main-frame navigation — an ad iframe pulled out of the DOM — answers with an error,
    /// and is forgotten on the spot so the next press reaches the main frame again.
    /// `weak`: a completion handler is no reason to keep a closed tab alive.
    private static func run(_ js: String, in tab: Tab, then: (@MainActor () -> Void)? = nil) {
        guard tab.easelID == nil else { then?(); return }
        tab.web.evaluateJavaScript(js, in: tab.pipFrame, in: world) { [weak tab] result in
            MainActor.assumeIsolated {
                if case .failure = result, let tab, tab.pipFrame != nil { tab.pipFrame = nil }
                then?()
            }
        }
    }

    /// The page can leave PiP still playing on its own, which looks just like ⤢; only a real
    /// click a moment ago on the PiP panel means the user asked. Pages cannot make system
    /// mouse events, and a click that last landed in a browser window (say on the tab that
    /// set auto PiP off) was not on the panel, which belongs to another process.
    nonisolated static func followsAClick(secondsSinceMouseUp: Double, secondsSinceBrowserMouseUp: Double = .infinity) -> Bool {
        secondsSinceMouseUp < 1.5 && secondsSinceBrowserMouseUp > secondsSinceMouseUp + 0.05
    }
    /// `NSEvent.timestamp` of the last left mouse-up a browser window handled.
    static var browserMouseUp: TimeInterval = 0
    /// `NSEvent.timestamp` of the last left mouse-up another app got, if it landed on a PiP
    /// panel; any other app's mouse-up clears it.
    private static var panelMouseUp: TimeInterval = 0
    /// The native panel's frame as last seen while it was playing, so a return animation that
    /// has already moved the panel by the time the mouse-up is handled still counts.
    static var lastPanelFrame: NSRect?
    private static var panelClickMonitor: Any?

    static func returnFollowsAClick() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return followsAClick(secondsSinceMouseUp: now - panelMouseUp, secondsSinceBrowserMouseUp: now - browserMouseUp)
    }

    /// ⤢ on the native panel is drawn and clicked in PIPAgent, so the click reaches Vane
    /// only as another app's mouse-up. Where it landed is checked when it happens, against
    /// the panel's frame, not later when the page reports leaving PiP. Clicks on the
    /// panel's other controls, or a drag of the panel, land there too and are not told
    /// apart; the user was handling Vane's own video then.
    static func watchPanelClicks() {
        guard panelClickMonitor == nil else { return }
        panelClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { event in
            let point = event.locationInWindow
            let time = event.timestamp
            MainActor.assumeIsolated {
                let frames = NSApp.windows.filter { NSStringFromClass(type(of: $0)) == "PIPPanel" && $0.isVisible }
                    .map(\.frame) + [lastPanelFrame].compactMap { $0 }
                panelMouseUp = lands(point, onAnyOf: frames) ? time : 0
                // The last video is back: Vane need not wake for every click in other apps.
                if let monitor = panelClickMonitor, !TabStore.all.contains(where: { $0.everyTab.contains { $0.pictureInPicture } }) {
                    NSEvent.removeMonitor(monitor)
                    panelClickMonitor = nil
                }
            }
        }
    }

    nonisolated static func lands(_ point: NSPoint, onAnyOf frames: [NSRect]) -> Bool {
        frames.contains { $0.contains(point) }
    }

    /// The user hit the PiP window's ⤢: the video is already back in its tab, and the tab is
    /// what they asked for. The window too — a PiP video is very often watched over a
    /// minimised window, which is how it got detached in the first place.
    static func returnToTab(_ tab: Tab) {
        // A tab in two windows (SharedTabs) comes forward in the one that was showing its page.
        let holders = TabStore.all.filter { $0.everyTab.contains { $0 === tab } }
        guard let store = holders.first(where: { $0.windowID == tab.presentationOwner }) ?? holders.first
        else { return }
        guard Windows.reveal(tab, in: store), let window = store.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // The PiP panel is non-activating by design, so Vane is very often not the app in
        // front when ⤢ is clicked — and a key window in a background app is invisible.
        NSApp.activate()
    }

    // MARK: - Auto picture-in-picture

    /// Leaving a tab that is playing a video pops it out; coming back puts it inline again.
    /// On by default, the way Arc ships it, and off is a real preference, so it persists.
    package static let prefKey = "autoPiP"

    static var autoEnabled: Bool {
        get { UserDefaults.standard.object(forKey: prefKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: prefKey) }
    }

    static func autoCommand(enter: Bool) -> String {
        "window.__vanePiPAuto && window.__vanePiPAuto("
            + "\(enter), \(Int(Look.minAutoPiP.width)), \(Int(Look.minAutoPiP.height)))"
    }

    /// The tab the user just left. A suspended tab has no page and nothing playing.
    ///
    /// The page has to still be in the window when it answers — a video whose view has left
    /// the hierarchy has already stopped — so the tab is marked as being asked, which is
    /// what keeps it mounted (`OffscreenPages`), and unmarked the moment it replies.
    static func enterIfPlaying(_ tab: Tab?, minimizingWindow: NSWindow? = nil) {
        guard autoEnabled, let tab, !tab.suspended, !PiPMinimizeControls.isReturningToTab(tab) else { return }
        if tab.inMeetCall || MeetCall.supports(tab.currentURL) {
            CallPopout.enterIfCalling(tab, minimizingWindow: minimizingWindow)
            return
        }
        // The other pane of a split, or the same page in another window, is still on screen.
        guard !CallPopout.visibleInBrowser(tab, excluding: minimizingWindow) else { return }
        // So are slides on a projector, and WebKit ends full screen when a video of theirs pops out.
        if let web = tab.existingWeb, WebHost.isOnAnotherDisplay(web) { return }
        // The page has already popped out what it wants on screen.
        guard !DocumentPictureInPicture.isOpen(from: tab) else { return }
        PiPMinimizeControls.prepare(for: tab)
        let id = tab.id                 // the closure carries a UUID, never the Tab
        MediaState.shared.asking.insert(id)
        aim(tab)
        run(autoCommand(enter: true), in: tab) { _ = MediaState.shared.asking.remove(id) }
    }

    /// Of a page's frames with a video, the one whose video is being watched. One already out,
    /// or put away in the tray, keeps its own.
    private static func aim(_ tab: Tab) {
        guard !tab.pictureInPicture, !MediaState.shared.minimized.contains(tab.id), !PiPMinimizeControls.isReturningToTab(tab),
              let frame = MediaState.shared.videoFrame(for: tab.id) else { return }
        tab.pipFrame = frame
    }

    /// The tab the user just came back to. Deliberately *not* gated on `autoEnabled`: a
    /// video detached before the preference was turned off still has to come home.
    static func exitIfAuto(_ tab: Tab?) {
        if let tab { CallPopout.returnInline(tab) }
        if let tab, PiPMinimizeControls.isReturningToTab(tab) { return }
        // Preserve main's minimized-player ownership across incidental tab returns.
        guard let tab, !tab.suspended, !MediaState.shared.minimized.contains(tab.id) else { return }
        guard tab.pictureInPicture else { run(autoCommand(enter: false), in: tab); return }
        guard let web = tab.existingWeb else { return }
        let frame = tab.pipFrame
        web.evaluateJavaScript("window.__vanePiPAutoOwned && window.__vanePiPAutoOwned()",
                               in: frame, in: world) { [weak tab] result in
            guard let tab, tab.existingWeb === web, tab.pipFrame === frame else { return }
            if case .success(let owned) = result, owned as? Bool == true {
                // Restore WebKit's presentation hierarchy before dismissal, and retain
                // the playing state across the system's asynchronous closing animation.
                minimize(tab) { [weak tab] ok in
                    guard ok, let tab, tab.existingWeb === web, tab.pipFrame === frame else { return }
                    run(autoCommand(enter: false), in: tab)
                }
            } else { run(autoCommand(enter: false), in: tab) }
        }
    }

    /// WebKit reports `inline`, `fullscreen` or `picture-in-picture`. Anything else is a
    /// message we did not send.
    static func state(from body: Any) -> Bool? {
        let mode = (body as? [String: Any])?["mode"] as? String ?? body as? String
        return switch mode {
        case "picture-in-picture": true
        case "inline", "fullscreen": false
        default: nil
        }
    }
}
