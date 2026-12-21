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
- Track behaves like Chrome's: `getSettings().displaySurface === "browser"`, `stop()`
  ends the capture, `ended` fires when the shared tab closes or the user stops it.
  Navigating the shared tab keeps the capture. The track size is fixed for the share.
- `CaptureController`: Chrome brings the shared tab forward once capture starts unless
  `setFocusBehavior("focus-capturing-application" | "no-focus-change")` says otherwise
  (before the promise resolves, or in the task it resolves in). WebKit has no
  `CaptureController`, so the page script provides one.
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
   `self`). It keeps Chrome's rules: secure context, transient activation (5 s), the
   page's `Permissions-Policy: display-capture` (read from the main-frame response). An
   isolated-world script vouches for the activation, as Web Serial does; the event that
   asks it is named by a per-web-view random key.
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
   snapshot while two chunks are queued or encoding. A page that stops pulling for 10 s
   ends the share. The chunks go to a dedicated Worker (WebCodecs `VideoDecoder`, then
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
   behind another in the same window, holding a shared page, is concealed the same way
   instead of hidden. All SPI is respondsToSelector-guarded.
6. **Audio.** A page-world hook, installed at document start in every frame, mirrors
   each connection to a real `AudioContext`'s destination onto a silent bus, plus an
   AudioWorklet tap while sharing (ScriptProcessor when a CSP refuses blob worklets).
   `OfflineAudioContext`s are never tapped. Media elements are routed through a context
   of ours with `createMediaElementSource`, only while armed, and only when WebKit hands
   the graph real samples:
   - blob/data URLs (MSE players such as YouTube) and CORS-checked loads;
   - same-origin `http(s)` files, once they are playing from loaded data, after a
     `redirect: "manual"` range probe shows no redirect (a redirect to another origin
     would make WebKit hand the graph silence);
   - never: `srcObject`, native HLS (`.m3u8`, `mpegurl`), and any element or frame
     showing DRM (`encrypted`/`webkitneedkey`, `setMediaKeys`, `createMediaKeys`).
   A page that later routes an element Vane routed gets a working node fed from Vane's
   source through a stream, not `InvalidStateError`. Vane's context runs only while a
   routed element plays. The tap sends 20 ms base64 PCM chunks; native checks every token
   (`^[0-9a-f]{1,16}$`) and sample (strict base64, size), keys frames by WebKit's frame
   handle (one entry per frame, its new document replacing its last, 64 at most, never
   evicting the main frame) and forwards chunks under its own number per audio graph.
   The receiving page mixes them in a playback worklet feeding
   `MediaStreamAudioDestinationNode`, on a context made inside the page's click; one that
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
- A tab whose whole window is minimised stops painting. Frames then repeat.
- Picker lists tabs of the same profile only. Private tabs are listed only for a
  request from a private tab, and locked-folder tabs never are.
- Same-origin file capture relies on WebKit's own origin check: when WebKit cannot tell
  yet, the share hears silence from that element (never the user).

## Placement

Feature code goes in `VaneMedia` (cold path): `TabShare.swift`, `TabShareScripts.swift`,
`TabSharePicker.swift`. `vane` gets the hook (`TabShareHooks.swift`), the session model
and bar (`TabShares.swift`), the never-hidden host rule, the `keepsRunning` term, the
parked-profile concealment and the sidebar indicator.
