# Chrome features in a WebKit browser

[Documentation index](README.md) · [Project README](../README.md)

Vane uses Apple's WebKit, the engine in Safari. Some sites and extensions expect
features that only Chrome has. Vane fills many of these gaps itself, without changing
WebKit. Some can't be filled. This page lists both, and why.

These notes follow `main`, so the latest release may be a little behind.

## What Vane adds

| Feature | What you get | More |
| --- | --- | --- |
| Web notifications | Sites can show notifications in Notification Center once you allow them. A site can only ask after you click or type on it. Clicking a notification brings back its tab. A chat's next message replaces the last one quietly, as in Chrome, unless the site asks to alert again. | [Site permissions](INTEGRATIONS.md#site-permissions) |
| Tab sharing | Sites like Google Meet can share a tab, as in Chrome: pick it in Vane's picker, at up to 60 fps, optionally with only that tab's audio (YouTube and other MediaSource players, and ordinary audio and video files, included; DRM, HLS, web radio and cross-origin media without CORS are not), with a yellow line around the shared tab, then stop from the bar above the page, or switch with "Share this tab instead" when the site allows it. Window and Entire Screen still use the macOS chooser. | [Site permissions](SITE-PERMISSIONS.md) |
| `chrome.notifications` | Extensions can show text notifications under their own name, with up to two buttons. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| `chrome.downloads` | Extensions can save files into your downloads folder, list, pause, resume, cancel and open downloads, and hear when they change. Their downloads show in the Library. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| `chrome.bookmarks`, `chrome.history`, `chrome.topSites`, `chrome.sessions` | Extensions can read and change your bookmarks and history, see your most-visited pages and reopen closed tabs. Private windows stay hidden. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| `chrome.browsingData`, `chrome.search`, `chrome.pageCapture` | Extensions can clear browsing data, search with your search engine and save pages as MHTML. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| `chrome.contentSettings`, `privacy`, `proxy`, `fontSettings` | Extensions can decide site permissions, set a proxy server, a minimum font size and some privacy settings. Yours come back when they stop. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| `chrome.system.*`, `power`, `idle`, `tts`, `ttsEngine` | Extensions can read the Mac's processor, memory, disks and displays, keep it awake, tell when you're away, and speak with macOS voices or their own. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| Extension developer-tools panels (`devtools_page`) | DevTools extensions such as React Developer Tools add their tabs to Vane's Web Inspector (**View → Developer → Show Web Inspector**, ⌥⌘I). They can read the page they inspect once you give them access to the site. | [Developer-tools panels](INTEGRATIONS.md#developer-tools-panels) |
| `chrome.management`, `chrome.omnibox`, `chrome.userScripts` | Extensions can list and turn off other extensions (removing one asks you first), search from the command bar with their keyword, and run user scripts once you allow it. | [Chrome APIs Vane adds](INTEGRATIONS.md#compatibility-and-validation) |
| Act as Chrome | A per-site switch for sites that turn away browsers other than Chrome. See [below](#act-as-chrome). | [Site Controls](BROWSING.md#site-controls) |
| Web Serial | Flashers and board tools (ESP Web Tools, Arduino editors, Betaflight) can talk to a serial port you pick. | [Serial ports](INTEGRATIONS.md#serial-ports) |
| WebHID | Keyboard configurators like VIA, Stream Deck tools and controller setup pages can reach a HID device you pick. | [HID devices](INTEGRATIONS.md#hid-devices) |
| WebUSB | Arduino, Pico, ESP and STM32 tools and debug probes can reach a USB device you pick. | [USB devices](INTEGRATIONS.md#usb-devices) |
| Web Bluetooth | Fitness dashboards, smart lights and setup pages can reach a Bluetooth device you pick, and only the services they asked for. | [Bluetooth devices](INTEGRATIONS.md#bluetooth-devices) |
| File System Access pickers | Web editors such as vscode.dev **Open Folder**, Excalidraw and Photopea can open and save files in place, including a file you drop on the page. | [Files and folders](SITE-PERMISSIONS.md#files-and-folders) |
| Files listed while you drag them | Upload boxes that check for a file before they accept a drag take files from the Finder. The page learns how many files there are and their types, and gets names and contents only when you drop. Not in site web apps. | [Files and folders](SITE-PERMISSIONS.md#files-and-folders) |
| Tab sharing: capture handles | A shared page can tell the sites it allows what it is, and they hear when it changes. Region Capture and Element Capture (`cropTo`, `restrictTo`) are not available. | [Site permissions](SITE-PERMISSIONS.md) |
| App badges | A site added to the Dock can show its unread count on its icon. Not in ordinary tabs or from workers. | [Site web apps](FEATURES.md#site-web-apps) |
| Email and other links (`registerProtocolHandler`) | A web mail site such as Gmail or Fastmail can open the email links you click, once you allow it. Turn it off in Site Controls to go back to your Mac's app. | [Email links](INTEGRATIONS.md#email-links) |
| EyeDropper and local fonts | Design sites can pick a color from anywhere on screen, and use your installed fonts once you allow it. | [Fonts and colors](SITE-PERMISSIONS.md#fonts-and-colors) |
| Displays and keyboard lock | Presentation sites can put slides on the projector and notes on your Mac; games and remote desktops in full screen can use Esc and Vane's shortcuts. | [Presenting on another display](INTEGRATIONS.md#presenting-on-another-display) |
| Pointer lock | 3D games, map viewers and design tools can take the pointer to look around. Esc gives it back. | [Pointer in games](INTEGRATIONS.md#games-that-use-the-pointer-to-look-around) |
| Document Picture-in-Picture | Music players, timers and calls can open a small window of their own that stays above your other apps. A page can't resize it or open it without a click, a button in it can't start screen sharing, and it isn't available in Dock web apps. | [Picture in Picture and media](BROWSING.md#picture-in-picture-and-media) |
| Web MIDI | Piano lessons, synth editors and online studios can play and hear your MIDI instruments once you allow them; reprogramming them is a separate question. | [MIDI devices](INTEGRATIONS.md#midi-devices) |
| uBlock Origin scriptlets | Filter lists' `##+js(…)` rules run in matching pages, for the scriptlets Vane supports. | [Content blocking](INTEGRATIONS.md#content-blocking-and-filter-subscriptions) |

Each device feature asks first, works only in the page itself (not in embedded frames),
and only on HTTPS or `localhost`. You can forget a device in **Site Controls**.

**Device features were tested with simulated devices only.** Serial, HID, USB, MIDI and
Bluetooth were checked against fake devices and a fake Bluetooth radio, not yet with
real boards, keyboards, instruments or Bluetooth gear. If your device doesn't work,
[open an issue](https://github.com/notnaki/vane/issues).

## What Vane can't add

| Missing | Why |
| --- | --- |
| Widevine video | Widevine is Google's video protection. WebKit doesn't include it, and Vane can't add it. Vane uses Apple's FairPlay, like Safari. See [streaming video](#streaming-video-and-widevine). |
| Casting to Chromecast | Google Cast is built into Chrome. WebKit doesn't have it. WebKit's AirPlay is on for web video instead. |
| Extension sign-in with your Google account (`identity.getAuthToken`) | It uses the Google account signed in to Chrome. Vane has no Google account. Extensions that sign in through a web page (`launchWebAuthFlow`) work. |
| Native messaging (1Password, Claude Desktop and other desktop-app bridges) | These bridges start a helper app that is registered for Chrome and trusts only Chrome's extension IDs. Vane runs in the macOS App Sandbox and doesn't start desktop helpers. Extensions that ask for one get Chrome's "host not found" error, so they keep working without the desktop app. |
| Folder uploads on macOS 27.0 | A WebKit bug can stop the page before a folder upload reaches the site, so Vane turns folder uploads off on macOS 27.0 and says so. Single files upload normally. |
| Notifications when the site is closed (Web Push) | Push and service-worker notifications need Apple's push delivery, which Vane doesn't have. Notifications come only from pages that are open, and sites that check for `PushManager` find none. |
| Custom header names in `declarativeNetRequest` `modifyHeaders` | The WebKit in macOS accepts only a fixed list of standard header names, so a rule that sets a header like `x-my-header` is refused. WebKit fixed this in October 2026 ([webkit.org/b/290922](https://webkit.org/b/290922)); Vane gets the fix with a later macOS update. |
| Some alternation in `declarativeNetRequest` `regexFilter` | WebKit refuses `a\|b`. Vane stores such a rule as one WebKit rule per alternative, up to 8, and shows the extension its original. A pattern with more, a repeated group (`(a\|b)+`), `^` or `$` as an alternative (`(?:/\|$)`), or a rule that appends headers or uses `regexSubstitution` is still refused. |
| `declarativeNetRequest` rules for one tab or one kind of response (`tabIds`, `responseHeaders`) | WebKit ignores these conditions. Vane leaves out such a rule when it names no address, because it would act on every page. A rule that also names an address applies to that address in every tab. |
| `declarativeNetRequest.testMatchOutcome` | WebKit doesn't have it. |
| `declarativeNetRequest.onRuleMatchedDebug` | It's switched off when WebKit is built (`ENABLE_DNR_ON_RULE_MATCHED_DEBUG` is 0), so the WebKit in macOS doesn't have it. |
| Rule IDs from `declarativeNetRequest.getMatchedRules` | WebKit records only the address, time and tab of each match, not which rule or ruleset matched. |
| Turning off single static rules (`updateStaticRules`) | WebKit can only turn whole rulesets on and off. Vane refuses per-rule changes rather than pretend. |
| `webNavigation` events for sites without host access | WebKit reports a navigation only to extensions with access to that site; Chrome needs just the `webNavigation` permission. An extension that searches with `chrome.search` hears about the results page only if it has access to the search engine's site. |

**Camera and microphone in frames from another site** are blocked on purpose, as are location
and notifications in every frame. WebKit doesn't give Vane a reliable way to tell which embedded page
asked, so Vane refuses rather than guess. Calling sites that ask from their own page,
like Google Meet and Zoom, aren't affected.

**Tab groups** (`chrome.tabGroups`) are folders in Today, in the Space a window shows.
Every window showing the same Space shares its tabs and folders, so moving a group to
another window on that Space works like a move in its own window. Pinned tabs and
Favourites are never grouped, so tab indexes don't always match Chrome's tab strip. A
group can't move to a window that shows another Space.

Developer-tools panels and `chrome.offscreen` work, with some limits. See
[developer-tools panels](INTEGRATIONS.md#developer-tools-panels) and
[extension limits](INTEGRATIONS.md#limits).

## Streaming video and Widevine

Paid streaming sites protect their video with DRM. Chrome and Firefox use Google's
Widevine. Safari uses Apple's FairPlay, and so does Vane.

In Vane's own checks, Netflix played with FairPlay up to 4K and Dolby Vision. Disney+
played (720p was checked) and Spotify played music. Other services that play in Safari
use FairPlay there too, but haven't been checked in Vane. Sites that offer only
Widevine won't play. See [streaming compatibility](STREAMING-COMPATIBILITY.md) for what
was tested and how.

**Don't turn on Act as Chrome on streaming sites.** The site then thinks it's talking to
Chrome, asks for Widevine, and playback stops working.

## Act as Chrome

Some sites refuse to load in anything but Chrome, even when they would work fine.
**Act as Chrome** (in **Site Controls → ⋯** and **Site Settings…**) tells one site that
Vane is Chrome.

- **Per site.** It's off by default and set per exact host, per profile. Other sites
  keep Vane's normal identity. In private windows it lasts until the last one closes.
- **Consistent.** For that host, the user-agent header, `navigator.userAgent` and
  `navigator.userAgentData` all say Chrome, so they agree with each other. The
  `window.chrome` object many sites look for is there too.
- **Develop wins.** If you picked a user agent in **View → Developer → User Agent**, that
  choice applies everywhere and the switch is unavailable.
- **No reload loops.** If the site fails to load, its error page shows and stays.
- **Identity only.** It adds no Chrome features. A site that needs Widevine, Google
  Cast or another item above still won't get it.

Turning it on or off reloads the page. Use it for sites that block Safari, not for
streaming sites. The details, including the exact-host rule and a few cases where the
first request still says Safari, are in [Site Controls](BROWSING.md#site-controls).
