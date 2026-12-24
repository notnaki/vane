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
- Sharing UI like Chrome: a strip above the page that pushes it down, as Chrome's infobar
  does ("Sharing this tab to meet.google.com · Stop sharing · Hide"), a yellow line around
  the shared tab's card, "Share this tab instead" on other tabs when the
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

- No Screen Recording (TCC) permission for tab sharing. Chrome needs none. (macOS shows its
  own sharing indicator while the window server is the source; accepted by the owner.)
- Nothing but the page in the picture: no bar, line, corner, menu or other tab, ever.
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
2. **Video.** ScreenCaptureKit captures the Vane window the page is in, cropped to the
   page (`TabShareCapture`; `SCShareableContent.currentProcess` needs no permission). The
   window server has composited the page already, so a heavy page costs it nothing, and
   3D and `backdrop-filter` are as on screen. 60 fps unless the site asks for less;
   Battery Saver caps it at 15.
   - *Only the page.* `SharedPageView` gives the page's rectangle, or nil while the page
     moves, fades, is clipped by its card, or has anything drawn over it in the window's
     layer tree (command bar, find bar, password list). A captured frame is sent only if
     that rectangle held from a tenth of a second before the window server showed it
     until now; frames of an earlier window or crop are dropped. The strip and the yellow
     line are beside the page by layout, and the find bar goes below the strip. What Vane
     puts in the web view itself (the swipe's arrow, the easel's capture overlay, a window's
     last frame as it leaves the Dock) counts as over it, told from WebKit's own subviews by
     the binary its class is from. The card's rounded corners are inside it, so the
     encoder fills them from the page's nearest pixels (`square`).
   - *Snapshots fill in.* When no frame qualifies for a tenth of a second (an overlay, a
     capture that failed to start or stopped), `takeSnapshot` takes over, spaced to a
     quarter of the time, and the capture is tried again after 0.2 s, up to every 5 s. A
     still page gets one snapshot, not one a frame. That one is taken again when the capture
     may have missed a change around it (`missed`): a frame was dropped, or the stream was
     being changed to a new place, size, rate or pointer. A page that is still from then on
     sends no other frame to make up for it. A new rate or pointer drops none: those frames
     are still the page's. `SCStreamError.userStopped` (Stop in
     macOS's own indicator) ends the share instead. A capture gone silent, with not even
     word that nothing changed for two seconds (ten before its first word), is one that stopped:
     a display unplugged, a sleep.
   - *No drawing.* The NV12 buffers go straight to VideoToolbox (realtime H.264, 709) with
     the window server's own timestamps. A page that does not change sends nothing but a
     repeat a second, or at once when the asking page needs a key frame.
   - *Pump.* The window server composites a window beyond the displays only when something
     on a display changes, so while a tab is shared `SharePump` recolours a one-point,
     1% opaque, click-through window: at the capture's rate, or ten times a second once the
     page has not changed for a second, which is then the longest its next change waits. It
     beats on its own window's display link, made again when the displays change.
   - *Size.* The shared tab's own, within the site's limits (1080p unless it asks for
     more, up to 4K), as Chrome's display capture follows the tab: the first drawable
     frame sets it, and a resize (or a tab shared instead) is followed once it has held
     for 300 ms, letterboxed into the old size until then. The track's settings report
     the size of the frames arriving. `applyConstraints` sends width, height and frame
     rate to native, which applies them; `getConstraints` returns what was given.
   - *Pointer.* Composited by ScreenCaptureKit (drawn in for a snapshot) while it is over
     the shared page on screen and moving, and for two seconds after (Chrome's
     `MouseCursorOverlayController`; settings say `cursor: 'motion'`).
   - *No picture held back.* The `avcC` record sent with a key frame is rewritten to say that
     no frame comes out of order (`Encoder.prompt`: `max_num_reorder_frames` 0 in the SPS).
     VideoToolbox does not say it, and WebKit's `VideoDecoder` then holds as many frames as the
     level allows, `optimizeForLatency` or not: 14 at 800×400, so 14 seconds of a still page.
   - A frame the encoder drops under load is just not sent. A frame waits, or gives way to
     the next, while three are encoding or eight are queued for the page.

   Measured on an M1 Max (load 7–17) with a 1440×800 page of 900 animated gradient and
   shadow elements, `backdrop-filter` and 3D: 56–58 fps captured and 55–57 shown by the
   asking page, on screen and behind another tab alike; the app at 16–24% of one core,
   the shared page 7–8%, the GPU 20–27%.
3. **Delivery: pull, never push.** Every frame, every audio chunk and every state change
   is the reply to a message the page sent: the asking page pulls video and audio
   (`pull`, answered at once or held up to a second), each tapping frame waits to be told
   to tap (`wait`). `evaluateJavaScript` runs as a user gesture, so pushing through it
   would hand the page — and every frame of the shared one — a live activation ~30
   times a second. The page pulls the next video batch only once its decoder and the
   `VideoTrackGenerator` writer have caught up with the one before last (real backpressure,
   without a round trip's pause between batches). A page that stops pulling is asked
   after, not timed out: after 10 s without a pull (a suspending clock, so sleep does not
   count) native asks WebKit whether the asking frame's document is still there, every
   5 s, and ends the share only once it is gone (or, where WebKit cannot say, after two
   minutes). A page held up by an alert or a breakpoint keeps its share, as in Chrome.
   The encoder ends the share after 90 failed frames in a row or a fourth lost session
   in a row, rather than rebuilding forever. A share holds a user-initiated process
   activity that also keeps the display awake (Chrome's `kPreventDisplaySleep`), so App
   Nap does not coalesce its timer while Vane is covered. The chunks go to a dedicated Worker (WebCodecs `VideoDecoder`, then
   `VideoTrackGenerator`), which transfers the track to the page. Fallback when the generator or a blob worker is refused:
   `canvas.captureStream(0)`, a frame requested as each is drawn (WebKit slows a hidden
   page's rendering, and the asking page is usually hidden behind the shared tab).
   `stream.clone()` is made of the share's own track clones.
4. **The one native call left** is the Window / Entire Screen handoff: WebKit's own
   `getDisplayMedia` needs a user gesture, and the page's was spent in Vane's sheet. It
   reaches a non-configurable entry point named by the web view's own key (never the
   page's word), runs only builtins captured at document start on prototype-less copies
   of the options, so no page code runs inside that gesture.
5. **Background shared tab.** An `isHidden` web view stops painting, so a shared page whose
   card is not showing it (another tab, Space or profile, a minimised window, ⌘H) moves
   to `ShareStage`: a borderless window of its own, at the page's size, beyond the
   displays, never key, click-through, out of the Window menu, Mission Control and
   VoiceOver, and unaffected by ⌘H. It takes its light or dark from the host the page came
   from (a Space or a parked profile can pin one). Its host takes the page back when it shows it again,
   and `reconcile` puts right anything that slipped (also once a second). A page whose
   host is gone waits two seconds on the stage for `OffscreenPages`. The call window
   borrows a staged page and returns it the same way. It counts as
   `MediaState.keepsRunning`, as a call does. While shared, WebKit's window occlusion
   detection is off for it (`_setWindowOcclusionDetectionEnabled:`, followed by an
   occlusion notification: WebKit does not look again by itself, so a window covered
   before the share would stay stopped). All SPI is respondsToSelector-guarded.
6. **Audio.** A page-world hook, installed at document start in every frame, mirrors
   each connection to a real `AudioContext`'s destination onto a silent bus, plus an
   AudioWorklet tap while sharing (ScriptProcessor without one: see below).
   `OfflineAudioContext`s are never tapped. The hook holds nodes weakly (a `WeakMap` and a
   swept `WeakRef` list), so a fire-and-forget source the page lets go of is collected as
   it would be without Vane; an unshared tab pays a bus gain per context that nothing
   pulls. Media elements are never routed into a graph (Chrome's capture hears an element
   after its volume, mute and output device, and a context Vane made without a click
   could not start for one already playing): Vane decodes their sound itself from the
   source and paces it to the element — `currentTime`, pauses, seeks, rate, volume and
   mute — as one more graph. The element's own playback is never touched.
   - MediaSource and ManagedMediaSource players (YouTube, Twitch): the hook keeps a copy
     of what each audio `SourceBuffer` is given (fragmented MP4 or WebM; AAC, Opus, MP3,
     Vorbis, FLAC; encrypted tracks skipped), demuxes it off the append's turn, honours
     `remove`, `abort`, `timestampOffset` and the append window, and keeps ten seconds
     behind the playhead (4 MB at most).
   - Files (`http(s)` the page may read — same origin, or CORS-allowed, with the
     element's credentials mode — `blob:` URLs of a `Blob` this frame made, `data:`):
     read only while armed, with range requests near the playhead (from a server without
     ranges, whole, up to 32 MB; a bigger file is given up on). A `Blob` with an audio or video
     type is held for ten seconds, then only while an element has it for its source. MP4/M4A sample
     tables (`stts`/`stsz`/`stco`/`co64`/`stsc`/`elst`) and fragmented MP4, MP3 (Xing/
     Info table of contents or bitrate for seeking), ADTS AAC, WAV PCM, WebM (Cues) and
     Ogg Opus; decoded three seconds ahead, ten behind kept. A file that could never be
     read is not asked for again; one that was read and then fails is the network's doing, and
     is tried again (half a second later, then up to every 30 s) for as long as it plays, by
     ranges if it ever answered them. None of it affects the element. Reads stop with the
     share, or when the element's source changes.
   - An element that is muted or at no volume has no file read and nothing decoded, and takes
     none of the eight slots, until it is heard again.
   - Decoding is WebCodecs `AudioDecoder` (PCM directly), half a second ahead of
     `currentTime`; no AudioContext is needed. Never: `srcObject`, native HLS, an element
     the page routes into its own graph (heard through the tap instead), and any element
     or frame showing DRM (`encrypted`/`webkitneedkey`, `setMediaKeys`, `createMediaKeys`).
   `suppressLocalAudioPlayback` mutes the whole shared tab with WebKit's page mute, kept
   apart from (and never shown as) the user's own mute, as Chrome mutes the tab; the tap
   still hears it. Without an AudioWorklet (an `http:` page, or a CSP refusing blob
   worklets) the tap is a script processor, and a failure while arming never escapes
   to the page. The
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
   second of its sender's rate — on a context made and resumed inside the page's click (WebKit now and then
   leaves one suspended without the `resume()`: the silent shares seen before were the
   test page's own listening context in that state, 18 of 60 runs, and 0 of 60 since);
   one that starts late (a busy Mac) or needs another click is asked again on every audio pull.
7. **Fingerprinting.** Replaced builtins keep their names and lengths and read as native
   code through `Function.prototype.toString`; tracks are dressed on the prototype, not
   with own properties; the tap leaves no globals. The request script's one global is
   the handoff entry point (random name, non-enumerable).
8. **Capture handles** ([spec](https://w3c.github.io/mediacapture-handle/identity/)). A page
   says what the one it is shared with may know of it (`setCaptureHandleConfig`), and the
   asking page reads it from its picture track (`getCaptureHandle`, `capturehandlechange`,
   clones too). Native keeps one per tab, for the main document only and until it goes (a page
   back from the back/forward cache says it again), checks the message's origin against the
   committed page, and compares the asking frame's origin with those allowed. The origin a
   handle carries is WebKit's, and only when the page asked for it to be told. Private tabs
   tell each other nothing, as in Chrome. The first handle is in the answer to the request;
   a change is one more key in the next answered video `pull`, so a share without one does no
   extra work.

## Known limits (documented, not hidden)

- Cross-origin media without CORS, and DRM (EME) media, aren't captured in tab audio;
  neither are `srcObject` elements, native HLS, Ogg Vorbis/FLAC files and raw FLAC/ALAC
  files (WebKit's `AudioDecoder` takes no Vorbis or FLAC without a description).
- Nor are `http(s)` files that do not end, or do not say so (web radio: a duration of
  `Infinity`), or files over 32 MB from a server without range requests.
- Element audio is Vane's own decode of the file: its reads show up in the page's
  Resource Timing, its service worker and CSP reports while the tab is shared; a VBR MP3
  without a table of contents seeks approximately; a far seek in a WebM without Cues,
  or in an Ogg file, reads forward from the last place it knows.
- WebKit can freeze a looping element at its restart while its time is read every few
  milliseconds. Not Vane's doing: a plain `WKWebView` that nothing shares does the same.
- While something of Vane's lies over the shared page (command bar, find bar,
  password list, tab switcher, sidebar peeking in, link preview, an agent's pill, the swipe's
  arrow, the easel's capture overlay) the
  picture comes from snapshots: still only the page, but slower on a heavy one, with
  3D flattened and `backdrop-filter` missing. The same while the page slides or resizes,
  and whenever the window server refuses a capture.
- A shared page on its stage keeps the size it had until its card shows it again, as in
  Chrome. Coming back from the Dock, its card is empty until the animation ends.
- The call window's rounded corners show in the picture of a page popped out into it.
- The encoder takes about half a second to reach full rate after a start or a new size.
- macOS shows its screen sharing indicator while a tab is shared.
- The first change of a page that has been still for a second, behind another tab, is seen up
  to a tenth of a second late.
- The pointer is drawn only where the shared page is the topmost window under it.
- With the asking page hidden (the shared tab brought forward) what it sends over WebRTC
  drops on a loaded Mac (measured 38–57 fps of 57 captured), and WebKit slows its own
  `<video>` to 25–33.
- `applyConstraints` applies to the share, so every clone of its video track follows the
  latest call (Chrome adapts each track separately).
- A frame with an audio graph can tell, from its `wait` replies, that its tab is being
  shared with audio (not with whom). A CSP that refuses blob worklets gets one CSP
  violation report per share from the tap's first attempt.
- A track transferred to a worker loses the `browser` settings dressing there.
- `<iframe allow="display-capture 'none'">` on a same-origin frame is not seen.
- No Region Capture or Element Capture: `CropTarget`, `RestrictionTarget` and
  `BrowserCaptureMediaStreamTrack` are left undefined, so sites do not count on them. A frame
  from the window server says when it was shown, not where the page had an element by then
  (WebKit scrolls apart from the page's script), so a crop following a moving element would
  show what is beside it: what the site crops to hide. Nor can the window server leave out
  what covers an element. A target made by script would not survive `postMessage` to another
  frame either.
- Embedded frames of another origin have no `setCaptureHandleConfig`; Chrome has one that
  always throws there.
- MediaSource audio is Vane's own decode of what the page appended, so it can differ
  from what plays: sequence-mode buffers are placed approximately, muxed audio+video
  `SourceBuffer`s and MediaSource in workers are not heard, AAC priming shifts it about
  44 ms, and a changed playback rate changes the pitch. The unshared cost is one copy
  and a header walk per append.
- A share whose page stops a track it transferred to a worker is not ended by that stop.
- The Window / Entire Screen handoff leaves the page the rest of its activation (WebKit
  has no way to spend it without side effects).
- While the picker steps aside for another tab, other prompts in that window wait.
- A share whose original video track was stopped while a clone lives keeps feeding the
  clone (measured); a page that stops every video track keeps only the sound.
- Picker lists tabs of the same profile only. Private tabs are listed only for a
  request from a private tab, and locked-folder tabs never are.
- A frame tapping more than eight audio graphs at once is heard from the first eight.

## Placement

Feature code goes in `VaneMedia` (cold path): `TabShare.swift`, `TabShareScripts.swift`,
`TabShareCapture.swift` (capture, overlay guard, pump), `TabSharePicker.swift`. `vane` gets the hook (`TabShareHooks.swift`), the session
model, bar, yellow line and `ShareStage` (`TabShares.swift`), the `keepsRunning` term and the
sidebar indicator.
