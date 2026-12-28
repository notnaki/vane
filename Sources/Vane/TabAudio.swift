import AppKit
import WebKit

/// Which tab is making noise, and how to shut it up.
///
/// Detection is `-[WKWebView _isPlayingAudio]`, which is SPI but is *exactly* the question:
/// measured on macOS 26 it is true only while a media element is playing, unmuted and at a
/// volume above zero, and drops to false the moment any one of those stops being true. The
/// public alternative, `requestMediaPlaybackState()`, answers a different question — it
/// still says `.playing` for a video the user muted in the page's own controls, which would
/// put a speaker on a silent tab. It is also poll-only, and this has to drive a tab strip.
/// The property notifies through KVO on the key `_isPlayingAudio`, so the strip updates on
/// the frame the sound starts.
///
/// ponytail: SPI, respondsToSelector-guarded per web view exactly like `_inspector` in
/// Develop.swift and `_close` in Engine.swift. If Apple drops it the JS fallback below
/// takes over and reports the same three facts from the page, one message per change.
/// Ceiling: WebKit's flag covers audio from Web Audio and from frames we never see, which
/// the JS path cannot; losing the SPI is a real downgrade, not a free swap.
///
/// Muting is `-[WKWebView _setPageMuted:]`. `setAllMediaPlaybackSuspended(_:)` is public but
/// it *pauses*, and pausing a video the user is watching in another window is a different
/// and worse feature. Page mute sits under the DOM: it never touches `element.muted`, so a
/// player that writes its own `muted` flag every tick cannot fight it, it covers elements
/// added later for free, and — measured — it survives a navigation inside the same tab, so
/// "mute this tab" outlives the ad break. The JS fallback has to work for all three of
/// those by hand, which is why it is the fallback.
@MainActor package enum TabAudio {
    static let messageName = "vaneaudio"
    /// Isolated: in the page's world any frame could post fake playing/muted state, and
    /// `webkit.messageHandlers.vaneaudio` would fingerprint Vane.
    package static let world = WKContentWorld.vane

    /// `_WKMediaMutedState`'s audio bit. Capture and screen-capture have their own bits and
    /// are none of our business — muting a tab must not revoke its microphone.
    private static let audioMutedBit: UInt = 1 << 0

    private static let playingSel = Selector(("_isPlayingAudio"))
    private static let setPageMutedSel = Selector(("_setPageMuted:"))
    /// KVO fires on the getter's name, not on the property's (`_playingAudio`). Observing
    /// the property name compiles, installs, and never fires — verified the hard way.
    private static let playingKey = "_isPlayingAudio"

    // MARK: - The page's side

    /// Injected at document end, all frames — an embedded player lives in an iframe, same as
    /// with picture-in-picture. Reports the three raw facts about the loudest element that
    /// is running; the *decision* is made in Swift.
    static let script = """
    (function () {
      // The page can already own the public command name at document end.
      // Keep installation identity separate, scoped to this Document.
      var installation = Symbol.for('com.vane.TabAudio.runtime.6387b084-4d20-4a65-9ae6-13898a72aaf5');
      if (document[installation]) { return; }
      Object.defineProperty(document, installation, { value: true });
      var alive = true, queued = false;
      var muted = false, last = null, pending = false, observer = null, timer = null;
      // Live membership covers SPA replacements without searching the whole DOM on
      // every player event. Preserve document order for equally loud audio/video.
      var videos = document.getElementsByTagName('video'), audios = document.getElementsByTagName('audio');
      function all() {
        return Array.from(videos).concat(Array.from(audios)).sort(function (a, b) {
          return a === b ? 0 : (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1);
        });
      }
      // The element the user would actually hear, if any. A page with a silent looping
      // background video and one real player must report the player.
      function loudest() {
        var list = all(), best = null;
        for (var i = 0; i < list.length; i++) {
          var m = list[i];
          if (m.paused || m.ended) { continue; }
          var heard = m.muted ? 0 : m.volume;
          if (!best || heard > best.heard) {
            best = { playing: true, muted: !!m.muted, volume: m.volume, heard: heard };
          }
        }
        return best || { playing: false, muted: false, volume: 0, heard: 0 };
      }
      function report() {
        if (!alive || queued) { return; }
        queued = true;
        queueMicrotask(function () { queued = false; if (alive) { reportNow(); } });
      }
      function reportNow() {
        var s = loudest(), key = s.playing + '/' + s.muted + '/' + s.volume;
        if (key === last) { return; }      // one message per real change, not per event
        last = key;
        webkit.messageHandlers.vaneaudio.postMessage(
          { playing: s.playing, muted: s.muted, volume: s.volume });
      }
      // Captured at the document, like the PiP listener, so a player built after load is
      // covered without re-injecting anything.
      ['play', 'pause', 'ended', 'emptied', 'volumechange'].forEach(function (e) {
        document.addEventListener(e, report, true);
      });
      window.__vaneMute = function (on) {
        muted = !!on;
        var list = all();
        for (var i = 0; i < list.length; i++) { list[i].muted = muted; }
        if (muted) { watch(); }
        else {
          if (observer) { observer.disconnect(); observer = null; }
          if (timer !== null) { clearTimeout(timer); timer = null; }
          pending = false;
        }
        report();
        return muted;
      };
      // An SPA that swaps its player mid-session, or an ad break that inserts a fresh
      // <video>, has to inherit the mute; otherwise "mute this tab" lasts until the next
      // one. ponytail: coalesced to 4Hz, because this fires on every DOM write on a busy
      // page and subtree discovery is not free. Ceiling: a player inserted and started
      // inside that window is audible for up to 250ms before it inherits the mute;
      // measured, and the reason page mute is the primary and this is the fallback.
      //
      // Not started until the tab is muted, which is the only thing it exists to keep
      // true. Until then a subtree observer on every frame of every page was watching for
      // an event nothing would have done anything about; the capture listeners above are
      // what does the reporting, and they cover a player built after load already.
      window.addEventListener('pagehide', function () {
        alive = false;
        if (observer) { observer.disconnect(); observer = null; }
        if (timer !== null) { clearTimeout(timer); timer = null; }
        pending = false;
      });
      window.addEventListener('pageshow', function () {
        alive = true; last = null;
        if (muted) { window.__vaneMute(true); }
        else { report(); }
      });
      function watch() {
        if (!alive || observer) { return; }
        function containsMedia(node) {
          return node.nodeType === 1 &&
            (node.matches('video,audio') || !!node.querySelector('video,audio'));
        }
        observer = new MutationObserver(function (records) {
          // The queued pass reconciles live membership, including later mutations.
          if (pending) { return; }
          // Ordinary prose/framework updates cannot change the media membership.
          if (!records.some(function (record) {
            return Array.from(record.addedNodes).some(containsMedia) ||
                   Array.from(record.removedNodes).some(containsMedia);
          })) { return; }
          pending = true;
          timer = setTimeout(function () {
            timer = null;
            pending = false;
            if (muted) { window.__vaneMute(true); }
            report();
          }, 250);
        });
        observer.observe(document.documentElement, { childList: true, subtree: true });
      }
    })();
    """

    /// The JS fallback's payload. Audible means all three: running, not muted, and turned up.
    /// Anything that is not a message we sent returns nil and changes nothing.
    static func audible(from body: Any) -> Bool? {
        guard let d = body as? [String: Any], let playing = d["playing"] as? Bool else { return nil }
        // A page that reports `playing` and nothing else is taken at its word on the rest:
        // an element with no volume set is at 1 and unmuted.
        let muted = d["muted"] as? Bool ?? false
        let volume = d["volume"] as? Double ?? 1
        return playing && !muted && volume > 0
    }

    // MARK: - Per-tab state

    /// Mute is keyed by tab id, not stored on the web view: a suspended tab
    /// gets a brand new WKWebView on resume.
    private static var mutedIDs: Set<UUID> = []
    /// The last thing the page or WebKit said about this tab. Only consulted when the SPI is
    /// missing — otherwise the flag is read live.
    private static var audibleIDs: Set<UUID> = []
    private static var sinks: [UUID: (Bool) -> Void] = [:]
    private static var watches: [UUID: Watch] = [:]

    private struct Watch {
        let watcher: Watcher
        weak var web: WKWebView?
    }

    /// KVO for a private key needs `observeValue`, and `Tab` cannot grow an override for it
    /// without every other observer in Engine.swift going through the same door. One object
    /// per tab, holding nothing but the id.
    private final class Watcher: NSObject {
        let id: UUID
        init(id: UUID) { self.id = id }
        override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                   change: [NSKeyValueChangeKey: Any]?,
                                   context: UnsafeMutableRawPointer?) {
            // WebKit posts this from the main thread, same as every other KVO in this app.
            // The id is copied out first so the closure captures a UUID, not `self`.
            let which = id
            MainActor.assumeIsolated { TabAudio.changed(which) }
        }
    }

    // MARK: - Detection

    static func playingAudio(_ web: WKWebView?) -> Bool? {
        guard let web, web.responds(to: playingSel) else { return nil }
        return web.value(forKey: playingKey) as? Bool
    }

    /// Is this tab making noise right now. Muted wins outright: `_isPlayingAudio` deliberately
    /// ignores page mute — measured, it stays true under `_setPageMuted:` — because WebKit is
    /// answering "is media running", and we are answering "can the user hear it".
    static func isAudible(_ tab: Tab) -> Bool { audible(id: tab.id, web: tab.existingWeb) }

    /// Tabs with media running, whether or not the user can hear it. Kept as a set rather
    /// than asked per tab per render: the page card and the tray both need the answer for
    /// every tab on every pass, and `_isPlayingAudio` is a cross-process property read.
    /// Written only where audibility is already being recomputed, so it cannot drift.
    package private(set) static var playingIDs: Set<UUID> = []

    /// Media running, whether or not the user can hear it. The mini audio player asks this
    /// rather than `isAudible`: muting a tab is not the same as closing its player, and Arc
    /// keeps the tray up with a struck-through speaker on it.
    /// ponytail: under the JS fallback a tab muted element-by-element reads as not playing,
    /// because that is all the page reports. Ceiling: a second flag in the payload; on the
    /// SPI path — every machine that has `_isPlayingAudio` — this is already right.
    package static func isPlaying(_ tab: Tab) -> Bool { playingIDs.contains(tab.id) }

    /// Anything that has to redraw when a tab it is *not* observing changes. The media tray
    /// draws the tab you left, whose row may be scrolled off or in another window's sidebar,
    /// so a per-row `@ObservedObject` never hears about it. App-wide hooks rather than a
    /// Combine subscription per tab per window; a list because more than one thing wants
    /// them and a single slot is a bug waiting for the second caller.
    private static var observers: [@MainActor (UUID) -> Void] = []

    static func observe(_ body: @escaping @MainActor (UUID) -> Void) { observers.append(body) }

    /// Every place the per-tab sink is fired goes through here, so the hooks cannot be
    /// forgotten at one of them. `playing` is recomputed here for the same reason.
    private static func tell(_ id: UUID, _ audible: Bool, playing: Bool) {
        if playing != playingIDs.contains(id) {
            Suspension.allTabs.first { $0.id == id }?.extensions.setNeedsSync()
        }
        if playing {
            playingIDs.insert(id)
        } else if playingIDs.remove(id) != nil {
            // It has just gone quiet, so stamp the tab: that is where the auto-archive clock
            // starts. A tab nobody clicked but everybody listened to is not an idle tab.
            // See `Archive.idle`.
            let tab = Suspension.allTabs.first { $0.id == id }
            if mutedIDs.contains(id) { tab?.lastMutedQuiet = .now } else { tab?.lastQuiet = .now }
        }
        sinks[id]?(audible)
        for o in observers { o(id) }
    }

    private static func audible(id: UUID, web: WKWebView?) -> Bool {
        if mutedIDs.contains(id) || suppressedIDs.contains(id) { return false }
        return playingAudio(web) ?? audibleIDs.contains(id)
    }

    /// Start reporting this tab's audibility. `onChange` is what the tab strip binds to;
    /// call it again after a resume and it re-points at the new web view.
    static func watch(_ tab: Tab, onChange: @escaping (Bool) -> Void) {
        unwatch(tab)
        sinks[tab.id] = onChange
        guard tab.web.responds(to: playingSel) else { return }   // JS messages still arrive
        let w = Watcher(id: tab.id)
        tab.web.addObserver(w, forKeyPath: playingKey, options: [.new], context: nil)
        watches[tab.id] = Watch(watcher: w, web: tab.web)
        tell(tab.id, isAudible(tab), playing: playingAudio(tab.web) ?? audibleIDs.contains(tab.id))
    }

    /// Before the web view is torn down. KVO on a dead observee is a crash, not a leak.
    static func unwatch(_ tab: Tab) {
        if let w = watches.removeValue(forKey: tab.id) {
            w.web?.removeObserver(w.watcher, forKeyPath: playingKey)
        }
        audibleIDs.remove(tab.id)
        tell(tab.id, false, playing: false)
        sinks[tab.id] = nil
    }

    /// The tab is gone. Without this the maps grow by one entry per tab ever opened.
    package static func forget(_ id: UUID) {
        mutedIDs.remove(id)
        suppressedIDs.remove(id)
        audibleIDs.remove(id)
        playingIDs.remove(id)
        sinks[id] = nil
        if let w = watches.removeValue(forKey: id) { w.web?.removeObserver(w.watcher, forKeyPath: playingKey) }
    }

    /// A message from the injected script. Malformed bodies change nothing.
    ///
    /// Worth wiring even when the SPI is present: `isAudible` still prefers WebKit's own
    /// flag, so the message costs nothing but a second chance to notice a change WebKit
    /// coalesced away. Note the page's `muted` here is `element.muted` — page mute lives
    /// underneath the DOM and is invisible to the script, which is why `audible(id:web:)`
    /// checks our own map rather than believing either source.
    static func handle(_ body: Any, for tab: Tab) {
        guard let a = audible(from: body) else { return }
        if a { audibleIDs.insert(tab.id) } else { audibleIDs.remove(tab.id) }
        tell(tab.id, isAudible(tab), playing: playingAudio(tab.web) ?? a)
    }

    private static func changed(_ id: UUID) {
        let web = watches[id]?.web
        let a = audible(id: id, web: web)
        if a { audibleIDs.insert(id) } else { audibleIDs.remove(id) }
        tell(id, a, playing: playingAudio(web) ?? a)
    }

    // MARK: - Muting

    package static func isMuted(_ tab: Tab) -> Bool { mutedIDs.contains(tab.id) }
    static func isMuted(_ id: UUID) -> Bool { mutedIDs.contains(id) }

    package static func toggleMute(_ tab: Tab) {
        // From a page's own small window: the page, which its window follows.
        let tab = WebsitePopupWindow.live.first { $0.tab === tab }?.page ?? tab
        setMuted(tab, !isMuted(tab))
    }

    static func setMuted(_ tab: Tab, _ on: Bool) {
        guard tab.easelID == nil else { return }
        setMuted(tab.id, on)
        tab.objectWillChange.send()   // a silent tab's speaker glyph follows the map alone
        apply(tab)
        if let made = DocumentPictureInPicture.window(of: tab) { setMuted(made.tab, on) }   // the page's own window
        tab.extensions.setNeedsSync()
        // Muting does not stop the player, which is exactly why the tray stays up for it.
        tell(tab.id, isAudible(tab), playing: playingAudio(tab.existingWeb) ?? audibleIDs.contains(tab.id))
    }

    /// The map write on its own — no page, no web view.
    static func setMuted(_ id: UUID, _ on: Bool) {
        if on { mutedIDs.insert(id) } else { mutedIDs.remove(id) }
    }

    /// Push the tab's mute state into its page. Page mute survives navigation on its own, so
    /// this exists for the two moments it cannot: the fallback path, and a resumed tab, whose
    /// WKWebView is a different object that has never been told anything.
    static func reapply(_ tab: Tab) {
        guard isMuted(tab) || suppressedIDs.contains(tab.id) else { return }      // a freshly loaded page starts unmuted anyway
        apply(tab)
    }

    /// Tabs a share keeps off the speakers (`suppressLocalAudioPlayback`): page mute as well,
    /// apart from the user's own, which it neither shows nor changes. Page mute only — the JS
    /// fallback mutes elements, which the share would then hear as silent.
    private static var suppressedIDs: Set<UUID> = []

    package static func setSuppressed(_ tab: Tab, _ on: Bool) {
        guard on != suppressedIDs.contains(tab.id) else { return }
        if on { suppressedIDs.insert(tab.id) } else { suppressedIDs.remove(tab.id) }
        guard let web = tab.existingWeb else { return }
        setPageMuted(web, isMuted(tab) || on)
        tell(tab.id, isAudible(tab), playing: playingAudio(web) ?? audibleIDs.contains(tab.id))
    }

    private static func apply(_ tab: Tab) {
        // A sleeping tab has no page to tell, and asking for one would make it. Its row is told
        // here, with no sink to do it, and its page as it wakes (`reapply`).
        guard let web = tab.existingWeb else { tab.objectWillChange.send(); return }
        if setPageMuted(web, isMuted(tab) || suppressedIDs.contains(tab.id)) { return }
        web.evaluateJavaScript(muteCommand(for: tab.id), in: nil, in: world)
    }

    /// What the fallback sends the page.
    static func muteCommand(for id: UUID) -> String {
        "window.__vaneMute && window.__vaneMute(\(isMuted(id)))"
    }

    /// `perform(_:with:)` cannot be used here: the argument is an `NSUInteger` bitfield and
    /// Swift would bridge an Int into an NSNumber and hand WebKit the pointer. Casting the
    /// IMP is the only way to pass a scalar. Returns false when the SPI is gone, which is the
    /// signal to fall back to JS.
    @discardableResult
    private static func setPageMuted(_ web: WKWebView, _ on: Bool) -> Bool {
        guard web.responds(to: setPageMutedSel),
              let m = class_getInstanceMethod(type(of: web), setPageMutedSel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt) -> Void
        let microphone = web.microphoneCaptureState, camera = web.cameraCaptureState
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(web, setPageMutedSel,
                                                               on ? audioMutedBit : 0)
        // The call replaces every mute of the page: a microphone muted from a headset, or by the
        // call itself, would be live again.
        if microphone == .muted { web.setMicrophoneCaptureState(.muted, completionHandler: nil) }
        if camera == .muted { web.setCameraCaptureState(.muted, completionHandler: nil) }
        return true
    }

    // MARK: - Offline check
}
