# Tab sharing (Chrome-style `getDisplayMedia`)

## Intent

Present a tab in Google Meet (and any `getDisplayMedia` site) the way Chrome does: a
picker with **Tab / Window / Entire Screen**, a tab's video that keeps flowing while you
use other tabs, and **only that page's sound** when "Also share tab audio" is on. Built
as a complete feature, not a fragile shim. No WebKit fork (standing rule).

## Goals

- Chrome-layout picker sheet on the requesting tab: Tab (list with favicon, title,
  live thumbnail), Window, Entire Screen. "Also share tab audio" switch, on by default
  like Chrome. Share / Cancel.
- Window and Entire Screen keep today's behaviour: handed to WebKit's own
  `getDisplayMedia` (macOS system picker).
- Tab capture: real `MediaStreamTrack`s. The video keeps running while the shared tab is
  in the background. Audio, when chosen, is only the shared page's sound.
- Sharing UI like Chrome: a bar on the shared tab ("Sharing this tab to
  meet.google.com · Stop sharing"), "Share this tab instead" on other tabs (swaps the
  source with no new track, as Chrome does), and an indicator on the shared tab's sidebar row.
- Track behaves like Chrome's: `getSettings().displaySurface === "browser"`, `stop()`
  ends the capture, `ended` fires when the shared tab closes or the user stops it.
  Navigating the shared tab keeps the capture.

## Non-goals / anti-goals

- No Screen Recording (TCC) permission for tab sharing. Chrome needs none.
- Never break playback for the user to capture it (see the audio limits).
- No WebKit fork.

## Approach (validated by a headless spike, 2026-12-21)

1. **Request.** A page-world script replaces `navigator.mediaDevices.getDisplayMedia`.
   It keeps Chrome's rules: secure context, transient activation, main or same-origin
   frame. An isolated-world script vouches for the activation, as Web Serial does.
2. **Video.** `WKWebView.takeSnapshot` takes about 2.3 ms and gives fresh frames at the
   page's rate while WebKit treats the view as visible. VideoToolbox encodes realtime
   H.264. The chunks go in base64 through `evaluateJavaScript` to a dedicated Worker
   (WebCodecs `VideoDecoder`, then `VideoTrackGenerator`), which transfers the track to
   the page. Measured: 30 fps, 1080p, about 5% host CPU. Fallback when the generator is
   missing: `canvas.captureStream()`.
3. **Background shared tab.** An `isHidden` web view stops painting, so a shared tab is
   never hidden. It sits behind the visible page, or in a 1×1 clip when it is in no card.
   It counts as `MediaState.keepsRunning`, the same way a call does.
4. **Audio.** A page-world hook, installed at document start in every frame, redefines
   `BaseAudioContext.prototype.destination` as a per-context bus to the real output, plus
   an AudioWorklet tap while sharing. Playing media elements are routed in with
   `createMediaElementSource`, but only when the result stays audible: same-origin,
   blob/MSE, or `crossOrigin`-loaded, in a running context. The tap sends 20 ms base64
   PCM chunks to native. Native forwards them to the receiving page, which mixes all
   frames in a playback worklet feeding `MediaStreamAudioDestinationNode`.
5. **Switching to Window / Entire Screen** re-calls WebKit's own `getDisplayMedia`
   through the respondsToSelector-guarded `forceUserGesture` evaluate SPI. That call
   needs a user gesture, and the gesture was spent in Vane's sheet.

## Known limits (documented, not hidden)

- Cross-origin media without CORS, and DRM (EME) media, aren't captured in tab audio.
  Routing them would silence them for the user too.
- A tab whose whole window is minimised may stop painting (untested). Frames then repeat.
- Picker lists tabs of the same profile only. Private tabs are listed only for a
  request from a private tab, and locked-folder tabs never are.

## Placement

Feature code goes in `VaneMedia` (cold path). `vane` gets a small hook
(`TabShareHooks.swift`), the never-hidden host rule, the `keepsRunning` term and the
sidebar indicator.
