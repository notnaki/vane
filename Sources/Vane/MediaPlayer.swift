import AppKit
import JavaScriptCore
import SwiftUI
import WebKit

/// Arc's Mini Audio Player: leave a tab that is playing and a small player docks into the
/// bottom of the sidebar, just above the footer — artwork, a title that truncates if it does
/// not fit, transport buttons, and a title you can click to go back to what is playing.
/// Return to the tab and it goes away again, because the page's own player is right there.
///
/// The split here is deliberate: `MediaTray` is the *rule* (which tab, if any, the tray is
/// for) and is pure; `MediaState` is the live state the
/// page reports; `MediaTrayView` only draws. The rule is the part that is easy to get wrong
/// — two tabs playing, a muted tab, a tab closed while it was the one on the tray — and the
/// part a screenshot cannot prove.
package enum MediaTray {
    static let messageName = "vanemedia"

    // MARK: - The rule

    /// What the tray needs to know about one tab. A value, not a `Tab`, so the rule can be
    /// driven headless.
    struct Playing: Equatable {
        let id: UUID
        /// Media running in the page — *not* "audible": a muted tab still has a player, and
        /// Arc keeps the tray up for it with the speaker struck through.
        let playing: Bool
        let lastActive: Date
    }

    /// Which tab the tray is for, or nil for no tray.
    ///
    /// `held` is the tabs the user paused *from the tray*: one stays on the tray with a
    /// play button, or the pause button would be a button that deletes itself. A set rather
    /// than one id, because two windows each have a tray and each can be holding its own.
    /// Everything else falls out of one line — the current tab is never on the tray (you are
    /// looking at its player), a tab that stopped or was closed is not in `tabs` as playing
    /// any more, and when several are playing the tray follows the one the user was in most
    /// recently, which is the one they are most likely to want back.
    static func showing(_ tabs: [Playing], current: UUID?, held: Set<UUID> = [],
                        minimized: Set<UUID> = []) -> UUID? {
        tabs.filter { ($0.playing || held.contains($0.id)) && ($0.id != current || minimized.contains($0.id)) }
            // Ties broken on the id so two tabs activated in the same millisecond still
            // pick the same one every time this is evaluated.
            .max { ($0.lastActive, $0.id.uuidString) < ($1.lastActive, $1.id.uuidString) }?.id
    }

    /// ponytail: a notification is told from media by length alone, and only when nobody
    /// asked for it. In the page that is an `<audio>` that does not loop, with a `duration`
    /// already known to be under this, no click or key just before `play` and no tray
    /// button (see `counts` in the script; a `<video>` is never one); for
    /// sound the page never reports — a detached `new Audio()`, Web Audio — it is the tab
    /// having been audible for less than this (`outlastsNotification`). Limits: a sound
    /// whose duration is not known when it starts counts as media until its metadata lands;
    /// one that fires within the few seconds a click stays "active" counts as asked for;
    /// unreported media gets its card this long after it starts if you leave straight away;
    /// and a longer ringtone is media. Ceiling: WebKit saying what kind of sound it is.
    static let notificationLength: TimeInterval = 5

    /// Whether sound only `TabAudio` knows about has gone on too long to be a notification.
    /// An unknown start is not provably short, so it counts.
    static func outlastsNotification(since: Date?, now: Date) -> Bool {
        since.map { now.timeIntervalSince($0) >= notificationLength } ?? true
    }

    /// Whether a report says its player is over — it ran to the end, or its document left —
    /// rather than paused. Never inferred from silence: a pause, a seek, a stall and a quiet
    /// passage all report neither.
    static func finished(_ d: [String: Any]) -> Bool {
        d["ended"] as? Bool == true || d["gone"] as? Bool == true
    }

    // MARK: - What the page says

    /// The page's own idea of what is playing. Everything here is read out of the page and
    /// never written back into it.
    package struct Info: Equatable {
        var title = ""
        var artist = ""
        var playing = false
        /// Whether the page registered a `nexttrack` / `previoustrack` media-session
        /// handler. No handler, no button: a skip button that does nothing is a lie.
        var next = false
        var prev = false
        var video = false
        /// Sound of a call, with no pause of the page's own: nothing on the page could start it again.
        var live = false

        /// What the tray shows. Arc puts the track and the artist on one line.
        var line: String {
            artist.isEmpty ? title : "\(title) — \(artist)"
        }
    }

    /// The longest title or artist the tray will take. A page can put a megabyte in
    /// `mediaSession.metadata` and this is drawn in a 250pt sidebar, so the cap is about not
    /// handing that to text layout, not about the pixels.
    static let maxText = 200
    static let maxRawTextBytes = 8192

    /// What the tray is allowed to draw. Control characters — newlines, tabs — become
    /// spaces because the tray is one line, and so do the bidi overrides, which could
    /// otherwise paint a title that reads as a different site's.
    static func clean(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(maxText)
        var lastWasSpace = true                  // also eats leading whitespace
        for u in raw.unicodeScalars.prefix(maxRawTextBytes) {
            // Not `CharacterSet.controlCharacters`: that holds the joiners inside emoji too.
            let bad = u.properties.generalCategory == .control || u.properties.isBidiControl
            let c = bad || u.properties.isWhitespace ? " " : Character(u)
            if c == " " {
                if lastWasSpace { continue }
                lastWasSpace = true
            } else {
                lastWasSpace = false
            }
            out.append(c)
        }
        // Count graphemes once. Recounting after every scalar is quadratic for titles
        // made from long combining sequences, even when they form just one Character.
        out = String(out.prefix(maxText))
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    /// Check the native dictionary's size before bridging all its keys and values.
    static func payload(from body: Any) -> [String: Any]? {
        guard let native = body as? NSDictionary, native.count <= 16 else { return nil }
        // NSString length is available before a page-controlled string is bridged or
        // transcoded to Swift UTF-8. Copy only known fields, never arbitrary page keys.
        for (key, limit) in [("source", 80), ("title", maxRawTextBytes), ("artist", maxRawTextBytes)] {
            if let text = native[key] as? NSString, text.length > limit { return nil }
        }
        var payload: [String: Any] = [:]
        for key in ["source", "title", "artist", "playing", "hasMedia", "ended", "gone", "next", "prev", "video", "live"] {
            if let value = native[key] { payload[key] = value }
        }
        return payload
    }

    /// Anything that is not a message we sent returns nil and changes nothing.
    static func info(from body: Any) -> Info? {
        guard let d = payload(from: body) else { return nil }
        // `playing` is the one field every payload carries; without it this is not ours.
        guard let playing = d["playing"] as? Bool,
              (d["title"] as? String ?? "").utf8.prefix(maxRawTextBytes + 1).count <= maxRawTextBytes,
              (d["artist"] as? String ?? "").utf8.prefix(maxRawTextBytes + 1).count <= maxRawTextBytes else { return nil }
        return Info(title: clean(d["title"] as? String ?? ""),
                    artist: clean(d["artist"] as? String ?? ""),
                    playing: playing,
                    next: d["next"] as? Bool ?? false,
                    prev: d["prev"] as? Bool ?? false,
                    video: d["video"] as? Bool ?? false,
                    live: d["live"] as? Bool ?? false)
    }

    /// The three things the tray can ask the page to do. An enum, so the only strings that
    /// ever reach `evaluateJavaScript` are these three literals — nothing from the page and
    /// nothing from a title is ever evaluated.
    package enum Command: String { case playpause, next, prev, pause, pauseAll }

    /// How fast one frame is allowed to talk. A gate on the interval was wrong: a page
    /// legitimately reports three or four times in the same millisecond as it loads — one
    /// per `setActionHandler`, one for the metadata, one for `play` — and dropping those
    /// keeps the *first*, which is the empty one. A bucket passes the burst and still cuts a
    /// page posting in a loop down to `refill` a second.
    package struct Bucket {
        package static let burst = 12.0
        package static let refill = 8.0

        var tokens = Bucket.burst
        var at: Date
        package init(tokens: Double = Bucket.burst, at: Date) { self.tokens = tokens; self.at = at }

        /// The tokens there would be at `now`, without spending one.
        func level(at now: Date) -> Double {
            min(Bucket.burst, tokens + max(0, now.timeIntervalSince(at)) * Bucket.refill)
        }

        /// True if this message is allowed through.
        package mutating func take(_ now: Date) -> Bool {
            tokens = level(at: now)
            at = now
            guard tokens >= 1 else { return false }
            tokens -= 1
            return true
        }

        /// The buckets still worth remembering at `now`. One that has refilled completely
        /// admits exactly what a new one would, so forgetting it never lifts a limit — which
        /// is what lets a page whose adverts have come and gone go on hearing new frames.
        package static func pruned<Key: Hashable>(_ buckets: [Key: Bucket], at now: Date) -> [Key: Bucket] {
            buckets.filter { $0.value.level(at: now) < Bucket.burst }
        }
    }

    /// How many origins one tab may keep a bucket for at once.
    static let maxBuckets = 64

    /// Whether a report from a document with no row yet may go on to the rate limit. One
    /// that says nothing has nothing to add, and a goodbye has nothing to remove: every
    /// advert frame says goodbye as it unloads, and admitting those would spend the tab's
    /// buckets on documents that never showed anything.
    package static func admitsNewSource(_ d: [String: Any]) -> Bool {
        d["gone"] as? Bool != true
            && (d["hasMedia"] as? Bool == true || d["playing"] as? Bool == true
                || !(d["title"] as? String ?? "").isEmpty || !(d["artist"] as? String ?? "").isEmpty)
    }

    package static func command(_ c: Command) -> String {
        "window.__vaneMedia && window.__vaneMedia('\(c.rawValue)')"
    }

    /// Injected at document **start**, all frames: the wrapper below has to be in place
    /// before the page calls `setActionHandler`, and a page's player is very often in an
    /// iframe. Read-only throughout — it wraps two setters to *notice* what the page does
    /// and always calls the original, so Now Playing and the media keys keep working.
    ///
    /// ponytail: this one runs in the *page's* world, unlike the picture-in-picture script,
    /// which is isolated. It has to: an isolated world gets its own wrapper for a host
    /// object's methods, so a `setActionHandler` patched from there would never see the
    /// page's own call and the skip buttons would never appear. What that costs is that
    /// `__vaneMedia` is visible to the page — hence the non-writable property below, and
    /// hence every field the page sends being capped and scrubbed in Swift before anything
    /// is drawn. Ceiling: WebKit growing a way to observe media-session handlers, which is
    /// the API this is standing in for.
    ///
    /// ponytail: no artwork. `mediaSession.metadata.artwork` is a url that would have to be
    /// fetched, cached and evicted; the tray draws the tab's favicon, which is already in
    /// the cache and already says which site this is. Ceiling: real album art.
    static let script = """
    (function () {
      if (window.__vaneMedia) { return; }
      var alive = true, queued = false, pending = null;
      var handlers = {}, last = null, lastMedia = null, prevMedia = null, pipMedia = null;
      var source = Array.from(crypto.getRandomValues(new Uint8Array(16)), function (b) {
        return b.toString(16).padStart(2, '0');
      }).join('');
      var ms = navigator.mediaSession;
      // Live collections track SPA player replacements without a subtree observer or
      // a document-wide selector on every Media Session setter and player event.
      var videos = document.getElementsByTagName('video');
      var audios = document.getElementsByTagName('audio');
      // A short sound nobody asked for is a notification, not a player: it is never the
      // element the tray is for, so it cannot start a card or make a paused one look
      // resumed. See `notificationLength`. No activation API, no rule.
      // A video that has never made a sound is decoration (a hero loop, a muted autoplaying
      // ad), not a player: Arc shows no tray for it either. Once heard it stays one, so
      // muting a video you are watching keeps its card. Not activation: a click lasts
      // seconds, and a feed's muted video starting in that window is still an ad.
      var prompted = new WeakSet(), heard = new WeakSet();
      function counts(el) {
        if (pipMedia && el === pipMedia.deref()) { return true; }
        if (el.localName !== 'audio') { return !el.muted || heard.has(el); }
        return el.loop || el.duration >= \(Int(notificationLength)) || prompted.has(el);
      }
      function hear(ev) {
        var el = ev.target;
        if (el && el.localName === 'video' && !el.muted && !el.paused) { heard.add(el); }
      }
      document.addEventListener('play', function (ev) {
        var ua = navigator.userActivation;
        if (!ua || ua.isActive) { prompted.add(ev.target); }
        hear(ev);
        ['play', 'pause', 'ended', 'emptied', 'loadedmetadata'].forEach(function (e) { ev.target.addEventListener(e, detached); });
      }, true);
      // A player the page takes away while it plays is paused by WebKit once it is out of the
      // document, where its events no longer come up to the listeners below. One it moved into
      // its pop-out window plays on there.
      function detached(ev) {
        if (!ev.target.isConnected || ev.target.ownerDocument !== document) { report(); }
      }
      document.addEventListener('volumechange', hear, true);
      function post(msg) {
        pending = msg;
        if (queued) { return; }
        queued = true;
        queueMicrotask(function () {
          queued = false;
          var latest = pending; pending = null;
          if (alive && latest) { postNow(latest); }
        });
      }
      function postNow(msg) {
        var key = JSON.stringify(msg);
        if (key === last) { return; }
        last = key;
        webkit.messageHandlers.vanemedia.postMessage(msg);
      }
      // The element the tray's play/pause drives: whatever is running, or failing that the
      // first one on the page, which is what a paused player is.
      function media() {
        var floating = pipMedia && pipMedia.deref();
        if (floating && floating.isConnected && floating.ownerDocument.defaultView) { return floating; }
        var first = null, running = null;
        function earlier(a, b) {
          return !a || (b.compareDocumentPosition(a) & Node.DOCUMENT_POSITION_FOLLOWING) ? b : a;
        }
        for (var list of [videos, audios]) {
          for (var i = 0; i < list.length; i++) {
            first = earlier(first, list[i]);
            if (!list[i].paused && !list[i].ended && counts(list[i])) { running = earlier(running, list[i]); }
          }
        }
        if (running) {
          // Weakly held: a player the page removed would otherwise keep its media and its
          // whole detached tree until two more have played.
          if (!lastMedia || running !== lastMedia.deref()) { prevMedia = lastMedia; lastMedia = new WeakRef(running); }
          return running;
        }
        // When the latest player ended over one that is only paused (a ringtone over a
        // paused song), the paused one is still the player; otherwise the ended one is
        // reported as ended. Elements that never played never take over.
        var latest = lastMedia && lastMedia.deref(), before = prevMedia && prevMedia.deref();
        if (lastMedia && (!latest || latest.ended || !latest.isConnected) && before && before.isConnected && !before.ended) {
          return before;
        }
        if (latest && latest.isConnected) { return latest; }
        return first;
      }
      // A call: often one element for each person, and no player on the page to start them again.
      function live(el) { return !!window.MediaStream && el.srcObject instanceof MediaStream; }
      function report() {
        if (!alive) { return; }
        var m = ms && ms.metadata, e = media();
        if (e && e.getAttribute('data-vane-media-source') !== source) {
          e.setAttribute('data-vane-media-source', source);
        }
        post({
          source: source, hasMedia: !!e, ended: !!(e && e.ended),
          video: !!(e && e.localName === 'video' && e.videoWidth),
          title: m && m.title ? String(m.title) : '',
          artist: m && m.artist ? String(m.artist) : '',
          // A player left in a window that closed is stopped, though WebKit never calls it paused.
          playing: e ? !e.paused && !e.ended && !!e.ownerDocument.defaultView && counts(e) : !!(ms && ms.playbackState === 'playing'),
          next: !!handlers.nexttrack,
          prev: !!handlers.previoustrack,
          live: !!e && !e.paused && live(e) && !handlers.pause
        });
      }
      document.addEventListener('webkitpresentationmodechanged', function (e) {
        if (e.target && e.target.webkitPresentationMode === 'picture-in-picture') {
          pipMedia = new WeakRef(e.target);
          report();
        }
      }, true);
      if (ms && ms.setActionHandler) {
        var orig = ms.setActionHandler.bind(ms);
        // Remembered, not intercepted: there is no way to read back a registered handler,
        // and the tray's skip buttons have to press the page's own, not fake a click.
        ms.setActionHandler = function (action, fn) {
          orig(action, fn);
          if (fn) { handlers[action] = fn; } else { delete handlers[action]; }
          report();
        };
      }
      // A track change writes `metadata` and fires no DOM event, so the setter is where the
      // new title is. The page's own setter still runs first.
      var proto = ms && Object.getPrototypeOf(ms);
      ['metadata', 'playbackState'].forEach(function (name) {
        var desc = proto && Object.getOwnPropertyDescriptor(proto, name);
        if (desc && desc.set) {
          Object.defineProperty(ms, name, {
            configurable: true,
            get: function () { return desc.get.call(this); },
            set: function (v) { desc.set.call(this, v); report(); }
          });
        }
      });
      // A radio page changes the song by writing `metadata.title` in place, and the session
      // shows it (the spec's "update metadata"); so does this.
      var meta = window.MediaMetadata && MediaMetadata.prototype;
      ['title', 'artist'].forEach(function (name) {
        var desc = meta && Object.getOwnPropertyDescriptor(meta, name);
        if (desc && desc.set && desc.configurable) {
          Object.defineProperty(meta, name, {
            configurable: true, enumerable: desc.enumerable,
            get: desc.get,
            set: function (v) { desc.set.call(this, v); if (ms && ms.metadata === this) { report(); } }
          });
        }
      });
      async function drive(cmd) {
        if (cmd === 'release' || cmd === 'report') {
          if (cmd === 'release') { pipMedia = null; }
          report();
          return 'released';
        }
        if (cmd === 'pauseAll') {
          // Pause only: every running element, then the page's own pause. Never play, and
          // never a live call's MediaStream.
          var did = false, pip = window.documentPictureInPicture, popout = pip && pip.window;
          for (var list of [videos, audios, popout ? popout.document.querySelectorAll('video, audio') : []]) {
            for (var i = 0; i < list.length; i++) {
              var el = list[i];
              if (!el.paused && !live(el)) { el.pause(); did = true; }
            }
          }
          if (handlers.pause) { try { await handlers.pause({ action: 'pause' }); } catch (_) {} did = true; }
          report();
          return did ? 'element' : 'none';
        }
        var e = media();
        if (cmd === 'playpause' || cmd === 'pause') {
          var action = cmd === 'pause' ? 'pause' :
            ((e ? e.paused : !ms || ms.playbackState !== 'playing') ? 'play' : 'pause');
          if (handlers[action]) {
            await handlers[action]({ action: action });
            report();
            return 'session';
          }
          if (e) {
            if (action === 'play') { prompted.add(e); await e.play(); } else if (!live(e)) { e.pause(); }
            report();
            return 'element';
          }
          return 'none';
        }
        var action = cmd === 'next' ? 'nexttrack' : 'previoustrack';
        var skip = handlers[action];
        if (skip) { await skip({ action: action }); report(); return 'session'; }
        return 'none';
      }
      // Non-writable and non-enumerable, so a page cannot swap it for its own function and
      // have the tray's buttons call that instead.
      Object.defineProperty(window, '__vaneMedia', { value: drive });
      // Captured at the document, like the audio and PiP listeners, so a player built after
      // load is covered without re-injecting anything.
      ['play', 'pause', 'ended', 'emptied', 'loadedmetadata', 'volumechange'].forEach(function (e) {
        document.addEventListener(e, report, true);
      });
      window.addEventListener('pagehide', function () {
        alive = false; pending = null;
        postNow({source: source, playing: false, gone: true});
      });
      window.addEventListener('pageshow', function () { alive = true; last = null; report(); });
    })();
    """
}

// MARK: - Live state

/// What the pages are saying, app-wide. One store rather than one per window: a tab belongs
/// to exactly one window's strip, and the tray in that window is the only thing that reads
/// its row.
@MainActor package final class MediaState: ObservableObject {
    package static let shared = MediaState()

    /// A document token distinguishes even same-origin sibling frames. The WKFrameInfo
    /// that delivered its latest report is also the destination for its controls.
    private struct Origin: Hashable {
        let main: Bool
        let address: String
    }
    private struct Source: Hashable {
        let main: Bool
        let origin: String
        let token: String
    }
    private struct Report {
        let info: MediaTray.Info
        let frame: WKFrameInfo
        let at: Date
    }
    private static let maxSources = 8
    // Published by hand: the tray and the offscreen pages ask about every tab in the window
    // on each store publication, and a `@Published` read goes through a key path each time.
    // Nothing subscribes to these individually; observers hear the same `objectWillChange`.
    private var reports: [UUID: [Source: Report]] = [:] { willSet { objectWillChange.send() } }
    var held: Set<UUID> = [] { willSet { objectWillChange.send() } }
    private(set) var minimized: Set<UUID> = [] { willSet { objectWillChange.send() } }
    private var dismissed: Set<UUID> = [] { willSet { objectWillChange.send() } }
    var asking: Set<UUID> = [] { willSet { objectWillChange.send() } }
    private var preferred: [UUID: Source] = [:]
    private var pipSources: [UUID: String] = [:]
    private var buckets: [UUID: [Origin: MediaTray.Bucket]] = [:]
    /// When each tab last started making sound. See `MediaTray.notificationLength`.
    private var audibleSince: [UUID: Date] = [:]

    private init() {
        // The tray draws a tab it is not observing, so a `@ObservedObject` on the row would
        // never hear this one start or stop. See `TabAudio.observe`.
        TabAudio.observe { [weak self] id in
            guard let self else { return }
            if !TabAudio.playingIDs.contains(id) {
                self.audibleSince[id] = nil
            } else if self.audibleSince[id] == nil {
                self.audibleSince[id] = .now
                // Ask again once it has outlasted a notification. A stale wake only redraws.
                DispatchQueue.main.asyncAfter(deadline: .now() + MediaTray.notificationLength + 0.05) { [weak self] in
                    self?.objectWillChange.send()
                }
            }
            self.objectWillChange.send()
        }
    }

    private func source(for id: UUID) -> Source? {
        guard let rows = reports[id] else { return nil }
        if let token = pipSources[id], let selected = rows.keys.first(where: { $0.token == token }) { return selected }
        if held.contains(id), let selected = preferred[id], rows[selected] != nil { return selected }
        let running = rows.filter { $0.value.info.playing }
        if !running.isEmpty {
            return running.max {
                if $0.key.main != $1.key.main { return !$0.key.main }
                return $0.value.at < $1.value.at
            }?.key
        }
        if let held = preferred[id], rows[held] != nil { return held }
        return rows.max {
            if $0.key.main != $1.key.main { return !$0.key.main }
            return $0.value.at < $1.value.at
        }?.key
    }

    package func info(for id: UUID) -> MediaTray.Info? {
        guard let source = source(for: id) else { return nil }
        return reports[id]?[source]?.info
    }

    /// The frame of the video that is playing, if that is what is playing.
    func videoFrame(for id: UUID) -> WKFrameInfo? {
        guard let source = source(for: id), let report = reports[id]?[source],
              report.info.playing, report.info.video else { return nil }
        return report.frame
    }

    package func isPlaying(_ tab: Tab) -> Bool {
        info(for: tab.id)?.playing == true || TabAudio.isPlaying(tab)
    }

    /// What the tray asks instead of `isPlaying`: the same, less a notification sound.
    /// `isPlaying` still answers for everything else — the speaker, and keeping a page that
    /// has only just started in the window.
    func onTray(_ tab: Tab) -> Bool {
        info(for: tab.id)?.playing == true
            || (TabAudio.isPlaying(tab) && MediaTray.outlastsNotification(since: audibleSince[tab.id], now: .now))
    }

    func isDismissed(_ id: UUID) -> Bool { dismissed.contains(id) }

    func keepsRunning(_ tab: Tab) -> Bool {
        // The in-memory sets first; the tab's own published flags cost a key-path read each.
        isPlaying(tab) || asking.contains(tab.id) || held.contains(tab.id) || tab.inMeetCall || tab.pictureInPicture
            || TabShares.shared.busy(tab.id) || tab.capturing
    }

    func handle(_ body: Any, for tab: Tab, from frame: WKFrameInfo) {
        guard let d = MediaTray.payload(from: body),
              let token = d["source"] as? String, !token.isEmpty,
              token.utf8.prefix(81).count <= 80 else { return }
        let o = frame.securityOrigin
        let source = Source(main: frame.isMainFrame,
                            origin: "\(o.protocol)://\(o.host):\(o.port)", token: token)
        // Cheap empty-document and goodbye rejection precedes admission. Text cleanup only
        // happens after the trusted-origin bucket admits this message.
        if reports[tab.id]?[source] == nil && !MediaTray.admitsNewSource(d) { return }
        // Rate limits use WebKit's trusted origin, independent of the document token.
        // Quiet reports and pagehide must not reset this bucket; only a bucket that has
        // refilled completely, and so limits nothing, is forgotten to make room.
        let origin = Origin(main: frame.isMainFrame, address: source.origin)
        let now = Date.now
        if buckets[tab.id]?[origin] == nil, let existing = buckets[tab.id], existing.count >= MediaTray.maxBuckets {
            let kept = MediaTray.Bucket.pruned(existing, at: now)
            buckets[tab.id] = kept
            if kept.count >= MediaTray.maxBuckets { return }
        }
        var bucket = buckets[tab.id]?[origin] ?? MediaTray.Bucket(at: now)
        let allowed = bucket.take(now)
        buckets[tab.id, default: [:]][origin] = bucket
        guard allowed, let i = MediaTray.info(from: d) else { return }
        // A finished player is not a paused one: stop holding its card. Only for the source
        // the card is for, and not under a minimized video, whose card is its way back.
        if MediaTray.finished(d), held.contains(tab.id), !minimized.contains(tab.id),
           self.source(for: tab.id).map({ $0 == source }) ?? true { held.remove(tab.id) }
        var rows = reports[tab.id] ?? [:]
        if d["gone"] as? Bool == true {
            rows[source] = nil
            reports[tab.id] = rows.isEmpty ? nil : rows
            if preferred[tab.id] == source { preferred[tab.id] = nil }
            return
        }
        if rows[source] == nil && rows.count >= Self.maxSources {
            guard let quiet = rows.first(where: { !$0.value.info.playing && $0.key != preferred[tab.id] })?.key else { return }
            rows[quiet] = nil
        }
        // Empty advert documents need no retained frame or bucket.
        if d["hasMedia"] as? Bool != true && !i.playing && i.title.isEmpty && i.artist.isEmpty {
            rows[source] = nil
        } else {
            if i.playing && rows[source]?.info.playing != true, dismissed.contains(tab.id) { dismissed.remove(tab.id) }
            rows[source] = Report(info: i, frame: frame, at: now)
        }
        reports[tab.id] = rows.isEmpty ? nil : rows
        if let selected = self.source(for: tab.id), rows[selected]?.info.playing == true {
            preferred[tab.id] = selected
        }
    }

    package func forget(_ id: UUID) {
        // Each published write notifies every observer, even when nothing was removed.
        if reports[id] != nil { reports[id] = nil }
        buckets[id] = nil
        audibleSince[id] = nil
        preferred[id] = nil
        pipSources[id] = nil
        if held.contains(id) { held.remove(id) }
        if minimized.contains(id) { minimized.remove(id) }
        if dismissed.contains(id) { dismissed.remove(id) }
        if asking.contains(id) { asking.remove(id) }
        PiPMinimizeControls.remove(id)
    }

    func minimize(_ tab: Tab, then: (@MainActor (Bool) -> Void)? = nil) {
        let wasHeld = held.contains(tab.id)
        held.insert(tab.id)
        minimized.insert(tab.id)
        PictureInPicture.minimize(tab) { [weak tab] ok in
            guard let tab else { return }
            if !ok {
                self.minimized.remove(tab.id)
                if !wasHeld { self.held.remove(tab.id) }
                Toasts.show("Couldn’t minimize the video", kind: .error, detail: "Try again once Picture in Picture opens.")
            }
            then?(ok)
        }
    }

    func restore(_ tab: Tab) {
        guard !tab.pictureInPicture else { return }
        PictureInPicture.toggle(tab)
    }

    func restored(_ id: UUID, source: String?) {
        minimized.remove(id)
        pipSources[id] = source
        if let selected = self.source(for: id) { preferred[id] = selected }
    }

    private func releaseSelection(_ id: UUID) {
        guard let selected = source(for: id), let frame = reports[id]?[selected]?.frame,
              let web = frame.webView else { return }
        web.callAsyncJavaScript("return await (window.__vaneMedia && window.__vaneMedia('release'));",
                                arguments: [:], in: frame, in: .page) { _ in }
    }

    func leftPiP(_ id: UUID) {
        if !minimized.contains(id) { releaseSelection(id); pipSources[id] = nil }
    }

    func returned(to tab: Tab) {
        let id = tab.id
        if !tab.pictureInPicture { releaseSelection(id); pipSources[id] = nil }
        // Runs on every tab selection. A published write notifies every tray and
        // offscreen page even when nothing is removed; most tabs hold no media.
        if held.contains(id) { held.remove(id) }
        if minimized.contains(id) {
            minimized.remove(id)
            PictureInPicture.exitIfAuto(tab)
        }
    }

    func dismiss(_ tab: Tab, then: (@MainActor (Bool) -> Void)? = nil) {
        dismissed.insert(tab.id)
        let web = tab.existingWeb
        let frame = tab.pipFrame
        let wasPiP = tab.pictureInPicture
        let paused: @MainActor (Bool) -> Void = { [weak tab] ok in
            guard let tab, tab.existingWeb === web, !wasPiP || tab.pipFrame === frame else { then?(false); return }
            if !ok { self.dismissed.remove(tab.id); then?(false); return }
            if tab.pictureInPicture {
                PictureInPicture.minimize(tab) { ok in
                    if !ok { self.dismissed.remove(tab.id) }
                    else { self.releaseSelection(tab.id) }
                    then?(ok)
                }
            } else { self.releaseSelection(tab.id); then?(true) }
        }
        if wasPiP { PictureInPicture.control(.pause, tab: tab, then: paused) }
        else { send(.pause, to: tab, then: paused) }
        held.remove(tab.id)
        minimized.remove(tab.id)
    }

    func send(_ c: MediaTray.Command, to tab: Tab, then: (@MainActor (Bool) -> Void)? = nil) {
        let wasHeld = held.contains(tab.id)
        if c == .playpause { held.insert(tab.id) }
        let source = source(for: tab.id)
        if let source { preferred[tab.id] = source }
        let frame = source.flatMap { reports[tab.id]?[$0]?.frame }
        // callAsyncJavaScript awaits play() and gives failures a real completion path.
        tab.web.callAsyncJavaScript("return await \(MediaTray.command(c));", arguments: [:],
                                    in: frame, in: .page) { [weak tab] result in
            guard let tab else { return }
            let ok: Bool
            if case .success(let reply) = result { ok = ["element", "session"].contains(reply as? String ?? "") }
            else { ok = false }
            if !ok {
                // A removed frame must never send a later click to a main-frame decoy.
                if let source { self.drop(source, of: tab.id) }
                // Nothing was paused, so there is no paused card to keep up — unless a
                // minimize has since taken the hold for its own card.
                if c == .playpause, !wasHeld, !self.minimized.contains(tab.id), self.held.contains(tab.id) {
                    self.held.remove(tab.id)
                }
                Toasts.show("Couldn’t control playback", kind: .error, detail: "Open the playing tab to try again.")
            }
            then?(ok)
        }
    }

    private func drop(_ source: Source, of id: UUID) {
        reports[id]?[source] = nil
        preferred[id] = nil
    }

    /// `send`'s failure cleanup, for a caller that holds the frame rather than the source.
    package func drop(_ frame: WKFrameInfo, of id: UUID) {
        if let source = reports[id]?.first(where: { $0.value.frame === frame })?.key { drop(source, of: id) }
    }
}

// MARK: - Pages kept running off screen

/// The pages that have to stay in the window even though they are not the one on screen:
/// anything playing, anything detached into picture-in-picture, and anything mid-answer to
/// auto-PiP. WebKit stops a media element the moment its web view leaves the view
/// hierarchy, so "keep the music on while I read something else" is literally this list —
/// and it is what the mini audio player is a player *for*.
///
/// Only pages the card has never shown reach this list. The card holds every page it has
/// shown as a hidden subview, and a hidden page goes on playing for exactly the same reason
/// these do — so the card is already doing this job for those tabs, and claiming one would
/// mean pulling it out of the card the frame after a switch away from it. What is left is
/// the stashed Spaces: a page playing in a Space that has been swiped off has no card to be
/// hidden in, and this is the only thing holding it in the window.
///
/// ponytail: bounded by what is actually making noise, so a window of thirty tabs still
/// carries one extra page. They are `isHidden` (see `WebHost`), which is what keeps them out
/// of the key loop, out of the accessibility tree and out of compositing — measured, that
/// does not stop the media, while taking the view out of the *window* does.
struct OffscreenPages: View {
    @EnvironmentObject var store: TabStore
    /// A tab that asked for a share is kept here too (one being shared is on its stage):
    /// `keepsRunning` reads `TabShares`, which is `@Observable`, so this body follows it.
    @ObservedObject private var media = MediaState.shared

    /// Everything already drawn in the card — the active tab, or every pane of its split.
    private var onScreen: Set<UUID> {
        if let split = store.activeSplit { return Set(split.tabs) }
        return Set([store.current].compactMap { $0 })
    }

    var body: some View {
        let shown = onScreen
        ZStack {
            // `everyTab`: WebKit stops a media element the moment its web view leaves the
            // view hierarchy, so a page playing in a Space you have swiped off only carries
            // on playing because it is still hung here. Arc's does. See `Stash`.
            // `cardHolds`: a view has one superview, so a page the card is keeping hidden
            // would be *moved* here rather than shared, and the switch back would race this
            // host's teardown for it — a blink, and a stopped song.
            // The stored web view first: most tabs have none, the rest of the test reads
            // published flags, and this body runs on each store publication.
            ForEach(store.everyTab.filter { tab in
                guard let web = tab.existingWeb else { return false }
                return !shown.contains(tab.id) && media.keepsRunning(tab)
                    && !WebHost.cardHolds(web) && !store.isTabLocked(tab.id)
            }) { tab in
                TabPage(tab: tab, offscreen: true).id(tab.id)
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - The tray

/// The player itself. Sits in the sidebar's bottom overlay under the toast, and draws
/// nothing at all unless there is a tab to draw.
struct MediaTrayView: View {
    @EnvironmentObject var store: TabStore
    @ObservedObject private var media = MediaState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @AccessibilityFocusState private var focused: Bool

    /// Include profiles parked behind this window when its Spaces strip crosses profiles.
    /// Their pages keep playing in their original hosts; only the controls follow us.
    private var stores: [TabStore] {
        guard let window = store.window ?? store.parkedIn else { return [store] }
        return [store] + TabStore.all.filter { $0 !== store && $0.parkedIn === window }
    }

    /// The tab on the tray, including stashed Spaces and this window's parked profiles.
    private var tab: Tab? {
        let held = media.held
        let all = stores.flatMap(\.everyTab).filter {
            // `MediaTray.showing` only ever picks a playing or held tab. Ask that first: it
            // is answered from sets already in memory, and it rejects nearly every tab.
            (held.contains($0.id) || media.onTray($0))
                && !$0.pictureInPicture && (media.info(for: $0.id)?.video != true || media.minimized.contains($0.id))
        }
        // The other panes of a split are on screen as the current tab is, their players with them.
        let panes = store.activeSplit?.tabs ?? []
        let rows = all.filter { !media.isDismissed($0.id) && (!panes.contains($0.id) || media.minimized.contains($0.id)) }.map {
            MediaTray.Playing(id: $0.id, playing: media.onTray($0), lastActive: $0.lastActive)
        }
        guard let id = MediaTray.showing(rows, current: store.current, held: held, minimized: media.minimized)
        else { return nil }
        return all.first { $0.id == id }
    }

    var body: some View {
        // Scans every tab in every parked store; resolve it once per body.
        let tab = self.tab
        ZStack {
            if let tab { player(tab) }
        }
        // Never wider than the rows above it, same as the toast.
        .padding(.horizontal, Look.inset)
        .animation(reduceMotion ? nil : Look.list, value: tab?.id)
        // Ordinary audio returns to the page, but minimized video controls persist even
        // when a Space switch lands on their source tab. Opening the player is explicit.
        .onChange(of: store.current) {
            if let tab = store.everyTab.first(where: { $0.id == store.current }),
               !media.minimized.contains(tab.id) { media.returned(to: tab) }
        }
        .onChange(of: tab?.id) { hovered = false }
        // The animations above check only Reduce Motion; this adds Battery Saver.
        .vaneMotionPolicy()
        // Let the card's shadow extend beyond the tray's layout bounds, like the toast.
    }

    private func open(_ tab: Tab) {
        guard let owner = stores.first(where: { $0.everyTab.contains { $0 === tab } }) else { return }
        PictureInPicture.exitIfAuto(tab)
        media.returned(to: tab)
        if owner === store { store.reveal(tab.id) }
        else { Peek.leaves(for: owner) { Windows.reveal(tab, in: owner) } }
    }

    private func player(_ tab: Tab) -> some View {
        let info = media.info(for: tab.id) ?? MediaTray.Info(playing: media.onTray(tab))
        let title = info.title.isEmpty ? TidyTitles.title(for: tab) : info.line
        let expanded = hovered || focused
        // Closing the card of a call leaves the call as it is.
        let close = info.live ? "Close player" : "Close player and pause"
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    open(tab)
                } label: {
                    Text(title)
                        .font(Look.trayTitle)
                        .foregroundStyle(Look.barText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(title)")
                if info.video {
                    glyph("rectangle.on.rectangle", "Show Picture in Picture", enabled: !tab.pictureInPicture) { media.restore(tab) }
                        .frame(width: Look.control)
                }
                glyph("xmark", close) { media.dismiss(tab) }
                    .frame(width: Look.control)
            }
            // Arc: title 15pt in, the close glyph centred over the speaker's column.
            .padding(.leading, 15)
            .padding(.trailing, 9)
            // Keep the title's layout stable as its available space grows. Clipping the
            // shrinking row prevents its text from sliding through the transport glyphs.
            .frame(height: Look.trayTitleHeight)
            .opacity(expanded ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: UIAnimation.surfaces.duration(expanded ? 0.18 : 0.10)), value: expanded)
            .frame(height: expanded ? Look.trayTitleHeight : 0, alignment: .top)
            .clipped()
            .allowsHitTesting(expanded)
            .disabled(!expanded)
            .accessibilityHidden(!expanded)
            // Five equal columns across the pill, as Arc lays them out.
            HStack(spacing: 0) {
                Button {
                    open(tab)
                } label: {
                    SiteIcon(icon: tab.favicon, fallback: "waveform", size: Look.rowIcon)
                        .frame(width: Look.control, height: Look.control)
                        .modifier(TrayHover())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(title)")
                .frame(maxWidth: .infinity)
                glyph("backward.end.fill", "Previous", enabled: info.prev) { media.send(.prev, to: tab) }
                    .frame(maxWidth: .infinity)
                glyph(info.playing ? "pause.fill" : "play.fill", info.playing ? "Pause" : "Play", enabled: !info.live) {
                    media.send(.playpause, to: tab)
                }
                .frame(maxWidth: .infinity)
                glyph("forward.end.fill", "Next", enabled: info.next) { media.send(.next, to: tab) }
                    .frame(maxWidth: .infinity)
                glyph(TabAudio.isMuted(tab) ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      TabAudio.isMuted(tab) ? "Unmute" : "Mute") { TabAudio.toggleMute(tab) }
                    .frame(maxWidth: .infinity)
            }
            .frame(height: Look.trayHeight)
        }
        // Arc's pill is plain black in every Space and appearance: no stroke, no shadow.
        .background(.black, in: RoundedRectangle(cornerRadius: Look.trayRadius))
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : Look.list, value: expanded)
        .transition(.opacity)
        .id(tab.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mini player, \(title)")
        .accessibilityFocused($focused)
        // The title row's own buttons are there only under the pointer.
        .accessibilityActions {
            if info.video, !tab.pictureInPicture {
                Button("Show Picture in Picture") { media.restore(tab) }
            }
            Button(info.live ? "Close Player" : "Close Player and Pause") { media.dismiss(tab) }
        }
        // Keyboard and VoiceOver users can reach the same actions without a pointer hover.
        .contextMenu {
            Button("Open Playing Tab") { open(tab) }
            if info.video {
                Button("Show Picture in Picture") { media.restore(tab) }.disabled(tab.pictureInPicture)
            }
            Button(info.live ? "Close Player" : "Close Player and Pause") { media.dismiss(tab) }
        }
    }

    private func glyph(_ name: String, _ label: String, enabled: Bool = true, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: name)
                .font(Look.trayGlyph)
                .foregroundStyle(Look.barGlyph)
                .opacity(enabled ? 1 : 0.33)
                .frame(width: Look.control, height: Look.control)
                .contentShape(.rect)
                .modifier(TrayHover(enabled: enabled))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
        .disabled(!enabled)
    }
}

/// Arc's hovered button: a 24pt rounded square of white at 8% behind the glyph.
private struct TrayHover: ViewModifier {
    var enabled = true
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(hovering && enabled ? Look.trayHover : .clear, in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovering = $0 }
    }
}

// MARK: - check

extension MediaTray.Command: CaseIterable {}

extension MediaState {
    /// Every frame whose latest report says it is playing, in every tab that has a live web
    /// view — all windows, Spaces, profiles, Little Vane and private ones alike. A sleeping
    /// tab has no web view and so no report, which is why reading this never wakes one.
    package var playingFrames: [(tab: UUID, frame: WKFrameInfo)] {
        reports.flatMap { id, rows in rows.values.filter { $0.info.playing }.map { (id, $0.frame) } }
    }
}
