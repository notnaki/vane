# Injected script investigation — 2026-10-09

Baseline: `f24aa5f`. Apple M1 Max, macOS 27.0.1 (26A434), Xcode 27.0
(27A266a), Swift 6.4. The changes affect script production only; WebView
configuration and native frame/origin validation are unchanged.

## Method

A standalone AppKit/WebKit probe loaded the exact production script strings into
visible 800 × 500 nonpersistent web views. Each script received a fresh document:
10,000 section/span pairs, a link, and a username/password form. Scripts used their
production start/end timing. The attribution probe ran each script separately in
the page world; the committed diagnostic uses each production content world.

The shared `/tmp/vane-performance-window.lock` serialized the measurement window
with the startup, sidebar, History, lifecycle and webpage tasks. No competing
agent builds/tests ran during the accepted measurements. Existing user apps were
left running. Sources were retained to compare baseline and candidate with the
same probe, DOM, viewport, workload and instrumentation.

Instrumentation counted selectors, computed-style reads, messages, timers and
synchronous script callback elapsed time. Times are diagnostics from one broad
before/after pass, not a CPU percentage or a statistical latency guarantee. The
WebKit clock had millisecond granularity: a recorded zero is not zero CPU usage.
Waits are excluded from callback time. No wall-clock performance limit is added
to routine CI.

## Results and fixes

| Workload | Baseline | After |
| --- | --- | --- |
| Zap, ten moves over an ID-less span among 10,000 siblings | 2,817 ms callback time; ten selector searches | 0 ms recorded; no selector searches |
| Tab audio, 500 volume events after dynamic player insertion | 153 ms callback time; 504 searches including queued discovery | 2 ms; no searches |
| 100 mutation microtasks after mute then unmute | 100 observer callbacks and 100 subtree searches | No observer callbacks or searches |
| Muted tab, 100 mutation microtasks starting with a nested player | 104 searches | One subtree search; the queued reconciliation covers later mutations |
| 1,000 brief link enter/leave cycles plus scrolling | 1,000 preview cancellation messages; 14 ms callback time | No messages; 4 ms |

An initial 1,000-move Zap stress attempt monopolized its WebContent process and
was stopped using the recorded probe PID/start time. It is excluded from timing
comparisons. The bounded ten-move baseline and after-run above both completed.
All tracked probe processes exited. No regular Vane app was quit or modified.

Zap now checks element eligibility and geometry on movement, building the unique
selector only when clicked. The click still validates the current DOM path,
including duplicate IDs, and rejects shadow content, detached nodes and browser
overlays. No selector cached during hover can target a replacement element.

Tab audio uses live video/audio collections instead of querying the whole DOM
on each event, preserving document order for equal-volume players. Its fallback
mute observer disconnects and cancels pending work when unmuted; muting again
reinstalls it. Once reconciliation is queued, later mutations do not repeat
subtree discovery. Nested replacement players still inherit mute. The existing
250 ms fallback window is preserved.

Preview cancellation is sent only after a preview request was announced. A dwell
that was canceled before its request never entered the native request pipeline.
Announced previews still cancel on leave, scroll, blur, navigation and modifier
changes, and Shift still requests immediately. The native preview lifecycle work
is coordinated separately with the lifecycle task.

## Other findings and limitations

- All seven measured scripts had no callbacks, timers, searches or messages in
  their settled 500 ms idle sample. This does not establish behavior of arbitrary
  site scripts, extensions, embedded providers, or long idle sessions.
- Autofill's 30 unrelated mutation bursts coalesced to eight discovery timers,
  16 queries and 4 ms baseline / 3 ms after callback time. Twenty dynamic form
  mounts/focuses/removals used 203 queries, 32 messages and 18 / 13 ms. No autofill
  optimization was justified by this fixture; its safety/visibility checks remain.
- Media Session/player reporting used zero document searches across 500 metadata
  events. Draft protection used 30 subtree searches and 0–1 ms across the 30
  ordinary mutation bursts. Large editable registries, deep trees, shadow editors
  and provider-specific media remain separate stress cases.
- Status hover emitted the expected enter/leave changes (2,000 messages for
  1,000 complete cycles). Ordinary scroll events did not produce preview or
  password messages when no relevant UI was open. No idle polling or duplicate
  installation was found in the Engine/controller trace. PiP discovery scans
  happen at installation or explicit player commands; its listeners are delegated.
- Enabled Boost text scaling remains expensive on very large pages: 30 additions
  triggered 318,585 computed-style reads and 613 / 611 ms of callback work. The
  current full remeasurement preserves inheritance and dynamic CSS relationships.
  An incremental rewrite needs separate correctness fixtures; this change does
  not speculate about safe caching or weaken that behavior.
- Synthetic pointer events isolate script cost; these results are not an
  end-to-end native input or full-browser frame-rate claim. No credentials, user
  profiles, network pages, or persistent stores were used by the attribution probe.
  Reduce Motion, Battery Saver, accessibility, native media controls, autofill
  origin/target checks and user data paths are unchanged.

## Scriptlet filters — 2026-11-27

The built-in blocker's scriptlet script (`Scriptlets.swift`) is one page-world,
all-frames, document-start script per profile. Its hostname table is split into
64 bucket functions; the library is another function. JavaScriptCore only
pre-parses an uncalled function, so a frame builds its own host's bucket and
compiles the library only when something matches.

Measured with the system `jsc` on an M1 Max that was under heavy load from other
builds, with uBlock filters, quick fixes, annoyances (others), privacy and unbreak
plus EasyList: about 5,300 scriptlet filters (859 use unsupported scriptlets),
4,669 host keys and a 280 KB script. First run of the script in a process: about 1.0 ms with no match. A single
table literal of the same data took 1.7 ms in the same run. A later frame in the
same process (same source, so JavaScriptCore's code cache hits): 0.015–0.03 ms
with no match, and about 0.6 ms on www.youtube.com, including installing its
scriptlets. Treat these as a rough before/after diagnostic, not a guarantee.

## Page load with many iframes — 2026-12-03

A since-removed opt-in probe timed a page with 0 and
30 same-origin iframes, bare WebKit against `Tab.contentController`'s scripts, then
leaves each script out in turn. Medians of 12 runs, `loadEventStart`, M1 Max under
load from other agents (rough diagnostic):

| | Bare | Vane before | Vane after |
| --- | ---: | ---: | ---: |
| 0 iframes | 4 ms | 14 ms | 12 ms |
| 30 iframes | 22 ms | 118 ms | 84 ms |

Password autofill was the largest single cost: each iframe `load` event re-walked
the whole document (`deepQuery(document, '*')`), quadratic in frames × DOM before
the page's own load event. It now admits only the frame that loaded; frames nested
in it are found by that frame's own context. Leaving autofill out entirely still
saves about 20 ms on this same-origin worst case; cross-origin frames skip it.

## Load cost on large pages — 2026-12-22

A removed probe loaded pages into an off-screen `WKWebView` with
`Tab.contentController`'s scripts, second load in a warm process, medians of 12
interleaved runs on an M1 Max with other work running (rough diagnostic). CPU is the
WebContent process from navigation until 1.8 s after load.

| Page | | Bare WebKit | Vane before | Vane after |
| --- | --- | ---: | ---: | ---: |
| 12,000 elements | `loadEventStart` | 18 ms | 53 ms | 21 ms |
| | CPU | 44 ms | 96 ms | 73 ms |
| 30 same-origin iframes | `loadEventStart` | 12 ms | 65 ms | 49 ms |
| | CPU | 23 ms | 144 ms | 109 ms |

Two scripts visited every element from JavaScript while the page was being built. Draft
protection's observer received a record per parsed node; it now only learns that something
changed, switches off, and lets one native selector query per 50 ms find the controls (and
one full walk a second, for shadow roots). An observer left on from document start cost
almost as much as before even with its records unread. Autofill walked at document end and
again at the first `pageshow`; without a password field its one pass now runs from the
paced timer, 80 ms later.

Rejected: WebKit's process cache and automatic prewarming (`_WKProcessPoolConfiguration`)
made no difference across 40 cross-site navigations; a new process costs about 17 ms.
What remains with many same-origin iframes is mostly autofill's per-document setup.

## Repeat and validate

Focused correctness checks:

```sh
swift test --filter 'SiteBoost.*Tests|PasswordAutofillTests|PasswordOriginTests|DraftProtectionTests'
./.build/debug/vane selfcheck --pure
```

The regressions assert work counts and real WebKit behavior: unmute/re-mute with
nested players, coalesced discovery, event reporting without document searches,
Zap picking after a path changes, duplicate IDs, and brief versus announced
preview cancellation. Existing password, Boost, draft and media fixtures cover
the combined installed scripts and their security/lifecycle boundaries.
