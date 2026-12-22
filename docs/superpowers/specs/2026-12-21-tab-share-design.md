# Tab sharing (Chrome-style `getDisplayMedia`)

## Intent

Present a tab in Google Meet (and any `getDisplayMedia` site) the way Chrome does: a
picker with **Tab / Window / Entire Screen**, a tab's video that keeps flowing while you
use other tabs, and **only that page's sound** when "Also share tab audio" is on. Built
as a complete feature, not a fragile shim. No WebKit fork (standing rule).

## Goals

- Chrome-layout picker sheet on the requesting tab: Tab (list with favicon, title,
  live thumbnail), Window, Entire Screen. "Also share tab audio" switch, on by default
  like Chrome, shown when the site asks for audio. Share / Cancel. `displaySurface`
  picks the pane it opens on; `monitorTypeSurfaces: "exclude"` removes Entire Screen;
  the asking tab is listed only for `preferCurrentTab` or `selfBrowserSurface: "include"`
  (Chrome's default is `"exclude"`).
- Window and Entire Screen keep today's behaviour: handed to WebKit's own
  `getDisplayMedia` (macOS system picker).
- Tab capture: real `MediaStreamTrack`s. The video keeps running while the shared tab is
  in the background. Audio, when chosen, is only the shared page's sound.
- Sharing UI like Chrome: a bar at the top of the page on the shared tab ("Sharing this
  tab to meet.google.com · Stop sharing"), "Share this tab instead" on other tabs when the
  site asked for `surfaceSwitching: "include"` (swaps the source with no new track, as
  Chrome does), and an indicator on the shared tab's sidebar row.
- Track behaves like Chrome's: `getSettings().displaySurface === "browser"`, `ended`
  fires when the shared tab closes or the user stops it. `stop()` is per track: a clone
  outlives its original, the sound outlives the picture, and the share ends once every
  track and clone has stopped. Navigating the shared tab keeps the capture. The track
  size is fixed for the share.
- `CaptureController`: Chrome brings the shared tab forward once capture starts unless
  `setFocusBehavior("focus-capturing-application" | "no-focus-change")` says otherwise
  (before the promise resolves, or in the task it resolves in). The decision is made
  within a second of the start, Chrome's window: a later focus request is ignored, and
  with none by then the shared tab comes forward. WebKit has no `CaptureController`, so
  the page script provides one.
- `suppressLocalAudioPlayback: true`: the shared page's sound goes to the share only.
- Chrome's errors: `TypeError` for `video: false`, `min`/`exact`/`advanced` constraints,
  and `preferCurrentTab` with `selfBrowserSurface: "exclude"`.

## Non-goals / anti-goals

- No Screen Recording (TCC) permission for tab sharing. Chrome needs none.
- Never break playback for the user to capture it (see the audio rules).
- Never hand a page a user gesture or activation it did not get from the user.
- No WebKit fork.

## Approach (validated by a headless spike, 2026-12-21)

1. **Request.** A page-world script replaces `navigator.mediaDevices.getDisplayMedia` in
   the main frame and same-origin frames (`display-capture`'s default allowlist is
   `self`, compared with the committed page, not WebKit's provisional `url`). It keeps
   Chrome's rules: secure context, transient activation (5 s), the page's
   `Permissions-Policy: display-capture` (`*`, `self`, the page's own origin or an inner
   list of them, parameters ignored; staged from the main-frame response and applied
   when that document commits, so a download or a 204 never changes the page on screen,
   and kept per back/forward entry for pages restored from the cache). An isolated-world
   script vouches for the activation, as Web Serial does; the event that asks it is
   named by a per-web-view random key. The picker is one of the site bubbles
   (`SitePermissions.activePrompt` reports it, so nothing stacks on it) and belongs to
   the document that asked: it closes when the tab's document changes (Chrome closes its
   picker on navigation), and once answered nothing happens unless that tab is still on
   that document and the asking frame still holds it (`_frames:`, `_documentIdentifier`).
   The tab list and the preview stay live while it is up, and the bubble steps aside
   while its tab is out of sight (another tab, another Space), coming back with it.
2. **Video.** `WKWebView.takeSnapshot` takes about 2.3 ms and gives fresh frames at the
   page's rate while WebKit treats the view as visible. VideoToolbox encodes realtime
   H.264 at one size per share (1080p unless the site asks for more, up to 4K; a resized
   or swapped source is letterboxed into it). Drawing, an unchanged-frame check (a frame
   a second when nothing changes), encoding and base64 run on the encoder's queue;
   timestamps come from the clock. Battery Saver caps the rate at 15 fps.
3. **Delivery: pull, never push.** Every frame, every audio chunk and every state change
   is the reply to a message the page sent: the asking page pulls video and audio
   (`pull`, answered at once or held up to a second), each tapping frame waits to be told
   to tap (`wait`). `evaluateJavaScript` runs as a user gesture, so pushing through it
   would hand the page — and every frame of the shared one — a live activation ~30
   times a second. The page pulls the next video batch only once its decoder and the
   `VideoTrackGenerator` writer have caught up (real backpressure); native skips a
   snapshot while two chunks are queued or encoding. A page that stops pulling is asked
   after, not timed out: after 10 s without a pull (a suspending clock, so sleep does not
   count) native asks WebKit whether the asking frame's document is still there, every
   5 s, and ends the share only once it is gone (or, where WebKit cannot say, after two
   minutes). A page held up by an alert or a breakpoint keeps its share, as in Chrome.
   The encoder ends the share after 90 failed frames in a row or a fourth lost session
   in a row, rather than rebuilding forever. A share holds a user-initiated process
   activity, so App Nap does not coalesce its timer while Vane is covered. The chunks go to a dedicated Worker (WebCodecs `VideoDecoder`, then
   `VideoTrackGenerator`), which transfers the track to the page. Measured: 30 fps,
   1080p, about 5% host CPU. Fallback when the generator or a blob worker is refused:
   `canvas.captureStream()`.
4. **The one native call left** is the Window / Entire Screen handoff: WebKit's own
   `getDisplayMedia` needs a user gesture, and the page's was spent in Vane's sheet. It
   reaches a non-configurable entry point named by the web view's own key (never the
   page's word), runs only builtins captured at document start on prototype-less copies
   of the options, so no page code runs inside that gesture.
5. **Background shared tab.** An `isHidden` web view stops painting, so a shared tab is
   never hidden. It sits behind the visible page at zero alpha, or in its own offscreen
   host when it is in no card (`OffscreenPages`). It counts as
   `MediaState.keepsRunning`, the same way a call does. While shared, WebKit's window
   occlusion detection is off for it (`_setWindowOcclusionDetectionEnabled:`), so a
   covered window or another Space keeps drawing, and a concealed page ignores every
   event (`_setIgnoresAllEvents:`, which drops its tracking area: no hover, no cursor),
   refuses the keyboard, and is left out of VoiceOver at the `WebHost`. A profile parked
   behind another in the same window stays hidden — its rows, tooltips and key loop with
   it — and only its shared page is lent to the window's `SharePark`, concealed, and
   given back to its host when the profile returns, the share ends or the window closes
   (a visible host that shows the page takes it back at once), the way
   `CallPopout` lends a page; `WebHost.show` never takes a lent page. The call window
   shows a concealed page it pops out, and puts it back concealed. All SPI is
   respondsToSelector-guarded.
6. **Audio.** A page-world hook, installed at document start in every frame, mirrors
   each connection to a real `AudioContext`'s destination onto a silent bus, plus an
   AudioWorklet tap while sharing (ScriptProcessor when a CSP refuses blob worklets).
   `OfflineAudioContext`s are never tapped. The hook holds nodes weakly (a `WeakMap` and a
   swept `WeakRef` list), so a fire-and-forget source the page lets go of is collected as
   it would be without Vane; an unshared tab pays a bus gain per context that nothing
   pulls. Media elements are routed through a context of ours with
   `createMediaElementSource`, only while armed, and only when WebKit hands the graph
   real samples (measured, 2026-12-21):
   - Blob URLs this frame made from a `Blob`, and loads that were CORS-checked when they
     started and still are;
   - same-origin `http(s)` files, once they have data and a second of it, when the
     element's own Resource Timing entry shows a direct, network-served load (no
     redirect, no service worker, request and response times present) and no media load
     started after it under a name no element carries (HLS segments). No request of
     Vane's: no probe, no service-worker fetch, no CSP report. No entry is "no";
   - never: `data:` URLs, clips under a second, an element that changed its source while
     Vane was deciding, blob URLs this frame did not make, `srcObject`, native HLS
     (`.m3u8`, `mpegurl`), and any element or frame showing DRM
     (`encrypted`/`webkitneedkey`, `setMediaKeys`, `createMediaKeys`).
   - MediaSource and ManagedMediaSource players (YouTube, Twitch) are never routed —
     WebKit gives a graph silence for them — but decoded by Vane: the hook keeps a copy of
     what each audio `SourceBuffer` is given (fragmented MP4 or WebM; AAC, Opus, MP3,
     Vorbis, FLAC; encrypted tracks skipped), demuxes it off the append's turn, honours
     `remove`, `abort`, `timestampOffset` and the append window, keeps ten seconds behind
     the playhead (4 MB at most), and while armed decodes with WebCodecs `AudioDecoder`
     half a second ahead of `currentTime`, following seeks, pauses, rate and volume. The
     PCM goes out through the tap's own path as one more graph.
   Vane's context is made only once an element is to be routed, in the same turn (so a
   `play()` in a click makes it in that click), runs only while a routed element plays,
   and one that will not start yet is tried again when it changes state or the element
   plays on, never given up on. A page that later routes an element Vane routed gets a
   working node fed from Vane's source through a stream, not `InvalidStateError`. The
   tap sends 20 ms base64 PCM chunks from at most eight graphs per frame at once (each
   holds a number below eight while tapped, announced with a `graph` message before its
   first chunk; a worklet tap stops for good when untapped); native checks the frame,
   that someone is listening, that the tab is playing sound (`_isPlayingAudio`), that
   the graph was announced, and the frame's budget (480 messages and 4 MB a second, four
   hellos a second, carried across a new document) first, then the graph number, rate, token (`^[0-9a-f]{1,16}$`) and sample (strict base64 in one pass,
   64 KB), keys frames by WebKit's frame handle (one entry per frame, its new document
   replacing its last, 64 at most, never evicting the main frame), holds one timer per
   frame's `wait`, and forwards chunks under its own number per graph. A frame native
   let go of (a page restored from the back/forward cache, the oldest past 64) says
   hello again, backing off up to a minute. The receiving page mixes them in a playback
   worklet feeding `MediaStreamAudioDestinationNode` — at most 16 rings, each half a
   second of its sender's rate — on a context made inside the page's click; one that
   starts late (a busy Mac) or needs another click is asked again on every audio pull.
7. **Fingerprinting.** Replaced builtins keep their names and lengths and read as native
   code through `Function.prototype.toString`; tracks are dressed on the prototype, not
   with own properties; the tap leaves no globals. The request script's one global is
   the handoff entry point (random name, non-enumerable).

## Known limits (documented, not hidden)

- Cross-origin media without CORS, and DRM (EME) media, aren't captured in tab audio.
  Routing them would silence them for the user too. An element Vane routed while clear
  that later gets DRM on the same element in a frame that had shown none goes silent.
- A frame with an audio graph can tell, from its `wait` replies, that its tab is being
  shared with audio (not with whom). A CSP that refuses blob worklets gets one CSP
  violation report per share from the tap's first attempt.
- A track transferred to a worker loses the `browser` settings dressing there.
- `<iframe allow="display-capture 'none'">` on a same-origin frame is not seen.
- A tab whose whole window is minimised, or Vane hidden with ⌘H, stops painting (its
  window is out of the window server's list). Frames then repeat until it is back;
  Chrome keeps capturing.
- MediaSource audio is Vane's own decode of what the page appended, so it can differ
  from what plays: sequence-mode buffers are placed approximately, muxed audio+video
  `SourceBuffer`s and MediaSource in workers are not heard, AAC priming shifts it about
  44 ms, a changed playback rate changes the pitch, and
  `suppressLocalAudioPlayback` does not silence it locally. The unshared cost is one copy
  and a header walk per append.
- A share whose page stops a track it transferred to a worker is not ended by that stop.
- An element routed on one source that moves to a cross-origin one without CORS goes
  silent; same-origin media served by a service worker is left out.
- The Window / Entire Screen handoff leaves the page the rest of its activation (WebKit
  has no way to spend it without side effects).
- While the picker steps aside for another tab, other prompts in that window wait.
- A share whose original video track was stopped while a clone lives keeps feeding the
  clone (measured); a page that stops every video track keeps only the sound.
- Picker lists tabs of the same profile only. Private tabs are listed only for a
  request from a private tab, and locked-folder tabs never are.
- Same-origin file capture relies on the element's Resource Timing entries: a page that
  clears them, or fills the buffer first, has those files left out of tab audio.
- A frame tapping more than eight audio graphs at once is heard from the first eight.

## Placement

Feature code goes in `VaneMedia` (cold path): `TabShare.swift`, `TabShareScripts.swift`,
`TabSharePicker.swift`. `vane` gets the hook (`TabShareHooks.swift`), the session model
and bar (`TabShares.swift`), the never-hidden host rule, the `keepsRunning` term, the
parked profile's `SharePark` and the sidebar indicator.
