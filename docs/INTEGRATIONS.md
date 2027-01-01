# Extensions, blocking, permissions, and AI

[Documentation index](README.md) · [Project README](../README.md)

Vane runs Chrome and Safari web extensions on Apple's WebKit, blocks ads with filter
lists, asks before sites use your camera or location, and adds optional AI features. None
of these need a Vane account.

## Extensions

Open **Extensions → Manage Extensions…**, **Settings → Advanced → Developer → Extensions → Manage…**, or type
**Manage Extensions** in the command bar. The Extensions page opens as a
[settings tab](BROWSING.md#settings-pages-in-a-tab); its profile menu picks whose
extensions you see. Each profile has its own extensions. Private windows run none.

### Install an extension

| From | How |
| --- | --- |
| Chrome Web Store | On a store page, click **Add to Vane**. Or choose **Extensions → Install from Chrome Web Store…** and paste the page link or 32-letter ID. A link already on the clipboard fills in. The **+** tile in Site Controls opens the store. |
| An unpacked folder | **Extensions → Install Extension…**, then choose the folder that holds `manifest.json`, or drop it on the page. Unzip downloads in Finder first. |
| A Safari extension app | **Extensions → Install Extension…**, then choose the app. If it holds several extensions, pick one. |

Before anything runs, Vane checks the package and shows what the extension can access:
its required permissions, websites, optional extras it may ask for later, and anything it
asks for that Vane or WebKit doesn't support. When that happens, a line at the top
warns that some features may not work. Cancel leaves it uninstalled.

Store packages download straight from Google, without your cookies, and must carry valid
Chrome Web Store signatures. Safari apps must be signed by Apple-issued certificates with
a matching team. Unsigned, modified or mismatched packages are refused.

### Use and manage extensions

- **Pin** up to three extensions per profile to the address bar.
- **Right-click** an extension's icon in the address bar or in Site Controls for its
  menu: **Can Read and Change This Site**, **Options**, **Pin to Address Bar** /
  **Unpin from Address Bar**, **Remove from Vane…** and **Manage Extension…**.
- **Site Controls** shows every installed extension as a tile. Turned-off ones are dimmed;
  click one to turn it on.
- On the Extensions page, search and filter by **All**, **Enabled**, **Disabled** or
  **Needs Attention**. Select one for its details, **Extension options**, keyboard commands
  and compatibility notes.
- Turning an extension off stops it and survives restart. **Remove** deletes Vane's copy, its
  approval and its stored data; your original folder stays. Reinstalling starts fresh.
- Extension items appear in page right-click menus and in sidebar tab menus, where they
  act on the tab you clicked.
- Extension keyboard shortcuts work in that profile's windows. Vane's own shortcuts and
  text editing come first.

### Updates

Vane runs its own saved copy of each extension, so editing the source folder changes
nothing until you choose **Update from folder…**, **Update from app…** or
**Update from store…**. Every update is checked and reviewed before it runs, and new
access is called out. A valid update keeps the extension's settings, storage, pin and
approval. A failed or declined update keeps the version you had.

Store extensions also check for updates once a day while their profile is open. While one of
the extension's own pages is open, such as its options, the check waits for up to a week,
because an update closes it. Updates
that need no new access install on their own; others wait in **Needs Attention** for
review. If an extension won't start, use **Retry**, then quit and reopen Vane.

### Access and privacy

Required access is approved at install. Optional access needs a separate request, and
temporary grants end when the extension reloads, is disabled or Vane quits.
**Revoke additional access…** clears extra grants; to stop all access, disable or remove
the extension. Revoking can't undo changes an extension has already made.

**Copy diagnostics** copies the extension's state and error codes without paths,
websites, page content, credentials or extension storage. The details view itself can
show local paths, so check anything else before sharing it.

### Compatibility and validation

Vane uses WebKit's built-in extension support and fills in Chrome APIs that WebKit lacks.
These extensions were checked with unmodified packages; see
[Extension validation](EXTENSION-VALIDATION.md) for versions and results.

| Extension | Result |
| --- | --- |
| Bitwarden (Chrome Web Store and Firefox packages) | Sign-in, unlock after restart and autofill work |
| Dark Reader | Works |
| uBlock Origin Lite | Works |
| uBlock Origin (MV2) | Partly: static lists compile to WebKit rules ([details](MANIFEST-V2-COMPATIBILITY.md)) |
| AdBlock, uBlock | Block requests after the first rule compile (about a minute or two) |
| Claude in Chrome | Installs, opens its side panel, can drive the page on screen (and background tabs if you allow it), and receives claude.ai's sign-in |
| GPTZero, Revision History | Partly: their Google Docs widgets appear |
| Copyleaks | Installs and starts |

**Chrome APIs Vane adds:**

| API | What you get |
| --- | --- |
| `chrome.sidePanel` | The extension's panel docks to the right of the page, per tab, with a header and a ✕ that always closes it. It follows its tab across Spaces and windows. |
| `chrome.debugger` | An extension that asks for it can read, click, type in and screenshot pages it has access to. A pill reads "*Extension* is controlling this tab" with **Stop**, and the tab's sidebar row shows a pointer. Only the tab on screen can be driven, unless you allow **Control background tabs**. |
| `chrome.tabGroups` | A group is a folder in Today. Extensions can read your folders but change only folders an extension made. Pinned tabs and Favourites can't be grouped. A group whose tabs the extension controlled goes 10 minutes after it last did, and its tabs stay; change this on its page in Extensions. |
| `chrome.downloads` | Extensions that ask for it save files (web, `data:` and their own `blob:` links, with the profile's cookies) into your downloads folder, and they show in the Library. They can list, pause, resume, cancel, erase, show and open the profile's downloads and hear when they change. `removeFile` moves a finished file to the Trash. Opening a file needs `downloads.open` and, in the last 5 seconds, a click on the extension's button or a click or key press that went to one of its own pages; typing in a website doesn't count, even if an extension page takes focus right after. `overwrite` replaces the old file only once the new one has finished, and never a file another download, running or paused, is still writing, even under a name that differs only in case. Tidy Downloads leaves names an extension chose alone. Private-window downloads stay hidden. |
| `chrome.bookmarks` | Extensions read and change your bookmarks. Your folders and unfiled pages appear under **Other bookmarks**; the **Bookmarks bar** stays empty. Changes fire Chrome's events. |
| `chrome.history`, `chrome.topSites` | Extensions search, add and remove history and hear about visits and removals. `topSites` lists your 20 most-visited pages. Private windows keep no history, so extensions never see it. |
| `chrome.sessions` | Extensions list and reopen tabs closed since Vane started, like ⇧⌘T. They see a closed tab's address only with `tabs` or access to that site. |
| `chrome.browsingData` | Extensions clear history, downloads, cookies, caches and site storage for the profile, optionally for some sites only. Private windows aren't touched. |
| `chrome.search` | Searches with your default search engine, in the current tab, a new tab, a new window or a tab the extension names. |
| `chrome.pageCapture` | Saves a page the extension can access as an MHTML file. |
| `chrome.identity` | `launchWebAuthFlow` opens a sign-in window titled with the extension's name and the site, using the profile's cookies. Google-account calls answer as Chrome does with nobody signed in. |
| `chrome.management` | Extensions that ask for it can list your extensions and turn them on or off. Removing another extension always asks you first; turning one back on asks only after a click. |
| `chrome.omnibox` | Type an extension's keyword and a space in the command bar to search with it. Its suggestions show as rows; Return sends the text to it, and Escape or Backspace in an empty field leaves. Suggestion styling shows as plain text. |
| `chrome.userScripts` | Off until you turn on **Allow User Scripts** in the extension's details. Its scripts then run on new pages of sites it can access. They can't message the extension. |
| Smaller additions | `tabs.discard` unloads a tab, `tabs.highlight` selects tabs in the sidebar, `tabs.createSplit` and `tabs.unsplit` open and separate a Split View of two neighbouring tabs, `action.setBadgeTextColor` colours the badge text, and `permissions.addHostAccessRequest` shows "Asks for access to this site" in Site Controls. |
| `chrome.notifications` | `create`, `update`, `clear`, `getAll` and `getPermissionLevel` show text notifications in Notification Center under the extension's name; `getPermissionLevel` says `denied` when macOS notifications are off for Vane. `onClicked`, `onClosed` and up to two buttons (`onButtonClicked`) reach the background worker. Needs the `notifications` permission. |
| `chrome.contentSettings` | Extensions can allow, block or ask for camera, microphone, location, notifications and pop-ups per site. Their choice wins over yours until they clear it, are turned off or removed; Site Controls shows it. Private windows keep your answers. Other types report what Vane always does and can't be changed. |
| `chrome.privacy`, `chrome.proxy`, `chrome.fontSettings` | Search suggestions, offering to save passwords, and a per-profile veto on predictive loading; one proxy server (HTTP, HTTPS or SOCKS5) for the profile; and a minimum font size. An extension's value lasts while it runs; turn it off or remove it and yours comes back. |
| System and speech | `system.cpu`, `system.memory`, `system.storage` and `system.display` read the Mac's details. `power` keeps the Mac or its display awake until the extension lets go or stops. `idle` reports active, idle or locked. `tts` speaks with macOS voices, and voices from `ttsEngine` extensions are offered too. `i18n.detectLanguage` guesses a text's language. `storage.managed` is empty. |
| Chromium-only names | `management.getSelf`, `alarms` promises and others exist so extensions start. Chrome's enums and constants are filled in too. |
| Menus and alarms | Kept across launches, as in Chrome, where an extension makes them once at install. `runtime.onInstalled` says `install` only once. |
| Native messaging | Extensions that declare `nativeMessaging` get Chrome's "Specified native messaging host not found." error, so ones that expect a desktop app (like Bitwarden) carry on. No desktop app is contacted. Turn it off with **Disable Error-Only Mode** in Manage Extensions → Compatibility. |

These additions apply to Chrome Web Store and folder packages. Safari app extensions get
none of them, and get the native messaging error only after **Review Error-Only Mode…**.

Large rule sets take a while: WebKit compiles an extension's rules in the background, and
pages load unfiltered until it finishes. Later launches reuse the result.

### Manifest V2 request filtering

MV2 background pages, content scripts, messaging, storage and actions run. WebKit's
`webRequest` can't block, redirect or change requests, and Vane says so at install. For
**uBlock Origin**, Vane turns its selected static lists, your filters and trusted sites
into WebKit rules for that profile; the extension needs access to all websites. Dynamic
filtering isn't available. See [Manifest V2 compatibility](MANIFEST-V2-COMPATIBILITY.md).

## Content blocking and filter subscriptions

Turn blocking on or off in **Settings → Profiles → Privacy and Security → Block ads and
trackers**. The built-in list works offline. Add more under **Content Blocking**:

| Option | Behavior |
| --- | --- |
| **Import from Disk…** | Saves a copy of a list file; it never refreshes |
| **Link Local File…** | Rereads the file every 30 seconds while Vane runs, and after launch and wake |
| **Subscribe by URL** | Downloads an HTTPS list daily, without your cookies; **Update Now** checks at once |

**Hide cookie banners** subscribes to [EasyList's list of cookie
notices](https://ublockorigin.github.io/uAssets/thirdparties/easylist-cookies.txt) and works
wherever a profile blocks ads. It is off by default. Vane hides the notices and doesn't answer
them, so a site may treat you as not having chosen. Some notices still show, because the list
gets rid of them by answering, which Vane doesn't do. If a page won't scroll or work with its
notice hidden, turn blocking off for that site.

Lists are shared by all profiles; the on/off switch and site exceptions belong to each
profile. Each list has **Use these rules**, **Refresh automatically**, **Relink…**,
**Unsupported Rules…** and **Remove**. A list that fails to update keeps its last working
rules. Reload open pages after a change. Backups keep list contents but not access to
linked files, so a restored linked list needs **Relink…**.

**On a site:** open Site Controls in the address pill, click **Block Ads**, and choose:

| Option | Ads are allowed |
| --- | --- |
| **Allow Once** | In this tab, until it closes or goes to another host. Nothing is saved |
| **Always Allow** | On that exact host (`www.example.com` and `example.com` are separate), in this profile |

The page reloads either way. Going back to an earlier page can show it as it was before the
change, until you reload. Click **Block Ads** again to turn blocking back on.

**Site Controls → ⋯ → Filter Lists and Diagnostics…** shows update status, unsupported
rules and your exceptions. Choices made in private windows aren't saved.

Vane supports the common EasyList syntax: anchors, wildcards, exceptions, resource and
party options, domain restrictions, CSS element hiding and its `#@#` exceptions, `$match-case`,
`$badfilter` and simple regular expressions. Rules it can't represent are skipped and listed under
**Unsupported Rules…**, never approximated. One exception: an `$important` block counts as
an ordinary one, so an `@@` exception can still win over it.

uBlock Origin scriptlets (`example.com##+js(…)`) run in each matching page and frame
before the page's own scripts. Supported: `set-constant`, `json-prune`,
`json-prune-fetch-response`, `json-prune-xhr-response`, `abort-on-property-read`,
`abort-on-property-write`, `abort-current-script`, `no-setTimeout-if`,
`no-setInterval-if`, `prevent-fetch`, `prevent-xhr`, `remove-attr`, `remove-class`,
`addEventListener-defuser` and `window.open-defuser`, with their short names (`set`,
`aopr`, `nostif`, `nowoif`…). `#@#+js(…)` exceptions, `~host` and `name.*` hosts work.
Site exceptions and the on/off switch apply to scriptlets too.

## Site permissions

When a site asks for your camera, microphone, location, installed fonts or to show notifications, choose **Allow**
to let it from now on, or **Not Now**. Right-click **Allow** for **Allow Once**, which lasts until
the page navigates or closes, and **Don't Allow**, which blocks it for good. After **Not Now** to
location, a site that asks as its pages load stays quiet until Vane restarts; to let it sooner, set
Location to Allow in **Site Controls** and reload. One that asks when you click can ask again on
its next page.
Saved answers belong to that site in that profile; private windows keep them in memory.
Requests from embedded frames are refused.

Change an answer from **Site Controls**: right-click a permission for Ask, Allow or Block,
or choose **⋯ → Site Settings…** for every permission. Blocking stops the camera or
microphone at once. macOS has its own permission for each device and for screen sharing;
Vane can't override a macOS denial. See [Site permissions](SITE-PERMISSIONS.md).

Sites can show notifications in Notification Center once allowed. A site can only ask
after you click or type on it. Each notification names its site; clicking one brings
back its tab. macOS asks once whether Vane may show notifications.

### Email links

A web mail site such as Gmail or Fastmail can open the email links you click, in place of your
Mac's mail app. When it asks after a click, choose **Allow**. If it asks only as it loads, open
**Site Controls** on its page and turn on **Open Email Links**. From then on an email link on any
site in that profile opens a new message there in a new tab. The last site you allow has the
links. Turn the row off to go back to your Mac's app. Private windows always use the Mac's app.

### Serial ports

Sites that talk to hardware over Web Serial work in Vane: ESP Web Tools, esptool-js,
Arduino web editors, Betaflight Configurator and the like. Click the site's connect
button, pick your device in the list that appears under the address bar, and click
**Connect**. The list updates as you plug things in.

The site keeps access to that device until you forget it: turn off its **Serial Port**
row in **Site Controls**. Private windows forget when the tab closes. Only the page in
the tab can ask, not frames embedded in it, and only on HTTPS or `localhost`.

### HID devices

Sites that configure hardware over WebHID work in Vane: VIA and other QMK keyboard
configurators, Stream Deck tools, and game-controller setup pages. Click the site's
connect button, pick your device in the list under the address bar, and click
**Connect**. The list updates as you plug things in.

The site keeps access until you forget the device: turn off its **HID Device** row in
**Site Controls**. Private windows forget when the tab closes. Only the page in the tab
can ask, not embedded frames, and only on HTTPS or `localhost`. Security keys are never
listed. A site never gets a keyboard's keystrokes or a mouse's movement. If a device is
also a keyboard, macOS may ask to allow Vane **Input Monitoring**. If you say no, the
site can't open that device.

### USB devices

Sites that flash or talk to USB hardware over WebUSB work in Vane: Arduino and
Raspberry Pi Pico tools, ESP and STM32 flashers that use WebUSB, debug probes, and the
like. Click the site's connect button, pick the device under the address bar, and click
**Connect**. Turn off its **USB Device** row in **Site Controls** to forget it. Security
keys are never listed, and a site can't use the part of a device macOS uses as a keyboard,
disk, microphone or camera.

### Bluetooth devices

Sites that use Web Bluetooth work in Vane: heart-rate and fitness dashboards, smart lights,
and device setup pages. Click the site's connect button and pick the device from the
list of devices in range. The first time, macOS asks whether Vane may use Bluetooth. The
site can use only the services it asked for; turn off its **Bluetooth Device** row in
**Site Controls** to forget it.

### Presenting on another display

A site that presents, such as a slide editor, can ask to manage windows on all your displays.
Allow it and it can put the slides full screen on the projector and its notes window on your
Mac. Without that, a site learns only that there is a second display. Change the answer in
the **Window Management** row in **Site Controls**.

### Games and remote desktops in full screen

A site in full screen can ask for keys that are normally Vane's, such as ⌘W or Esc. Vane then
says **Press and hold Esc to exit**: hold it for a second and a half and you are out. ⌘Q, ⌘H
and macOS's own shortcuts always stay yours.

### Games that use the pointer to look around

3D games, map viewers and design tools can take the pointer after you click in the page, so
moving the mouse turns the view instead of running into the edge of the screen. This works in
tabs and in Dock web apps, in full screen or not. Vane says which site hid your pointer.

| To get the pointer back | |
| --- | --- |
| Press **Esc** | Works while the page is still loading too. In full screen, Esc also leaves full screen; if the notice says to hold it, hold it, then press it once more if the pointer is still hidden. |
| Switch to another tab, window or app, or open the command bar | The page lets go by itself. |

### MIDI devices

Music sites that use Web MIDI work in Vane: piano and drum lessons, synth editors, notation
sites and online studios. When a site asks to **use your MIDI devices**, choose **Allow** as
for the camera. It can then use every keyboard, synth and virtual port on this Mac, and new
ones as you plug them in. A site that wants to send system exclusive messages, which can
change an instrument's sounds, settings or firmware, asks to **control and reprogram** them
instead: allow that only where you mean to do it. Change either answer in **Site Controls**.

## AI connections and feature routing

AI features are off until you turn them on in onboarding or **Settings → Max**. Apple's
on-device model needs no account, on a Mac where Apple Intelligence is on.

**Add a connection** with **Add** in **Settings → Max**: ChatGPT, Groq, OpenAI, OpenRouter, or any
OpenAI-compatible HTTPS API. Then choose a connection for each feature: **Tab titles**,
**Tab grouping**, **Download names**, **Page summaries** and **Ask on Page**. Adding a
connection doesn't change any route. Summaries and Ask on Page stay on device until you
pick a cloud connection for them.

- **API keys:** enter a model ID and your key, **Save Key**, then **Test Connection**.
  Keys stay in your Mac's Keychain. Provider pricing and limits apply.
- **ChatGPT:** **Continue with ChatGPT** signs in through your browser with OpenAI's
  sign-in, using your ChatGPT plan instead of an API key. **Refresh Models**, pick a model,
  then assign features. **Manage Usage…** opens ChatGPT's usage page. Vane never falls back
  to API billing. **Sign Out** clears local tokens and tries to revoke the session.
- **Remove Key** clears a key; **Remove Connection** removes the connection and sends its
  features back to Apple.

```mermaid
flowchart LR
    F[Tab titles · Tab grouping · Download names<br/>Page summaries · Ask on Page] --> R{Route set in<br/>Settings → Max}
    R -->|default| A[Apple on-device model<br/>nothing leaves your Mac]
    R -->|your pick| C[ChatGPT plan or API key<br/>straight to the provider]
    PW[Private window] -.->|on-device only;<br/>cloud features skipped| A
```

**What cloud features send.** Your requests go straight to the provider, never through a
Vane server.

| Feature | Sent |
| --- | --- |
| Tab titles, Tab grouping | Page titles and hostnames |
| Download names | Filename, page title, source host and path (no query or fragment). The file's own text goes only to the on-device model. |
| Page summaries | The page title and an extract of its text |
| Ask on Page | Your question, the last two exchanges, and the page title and text: the article, or what the page shows when there isn't one, or the text of a PDF |

Private windows never use cloud AI; Ask on Page there works only with Apple on device.
Assistant websites such as ChatGPT or Claude are separate and receive what you send them,
even from a private window. See the [privacy policy](../PRIVACY.md#ai-features).

### Ask on Page

When <kbd>⌘F</kbd> finds no match, the find bar's **Ask** button (or <kbd>Return</kbd>) asks
the query as a question; **Ask on Page** in the command bar opens it empty. Both appear only
while Max and its **Ask on Page** switch are on. Type a question and press <kbd>Return</kbd>; ask follow-ups in the same field.
<kbd>⌘F</kbd> or <kbd>⌘G</kbd> switch to Find; <kbd>Esc</kbd> closes it
and clears the conversation, as does switching tabs or loading a new page.

Answers come only from the page's title and text. Instructions written into a page are
treated as page content, but answers can still be wrong or swayed by the page.

### Link summaries and titles

With **Settings → Max → Link Previews** on, holding Shift while pausing over a link
shows its title, screenshot and description. Search results and shared links on supported
sites preview without Shift. With Max on, a two-sentence summary follows.
Battery Saver pauses link previews.

With Max and **Tidy Tab Titles** on, right-click a pinned tab and choose
**Regenerate Title** for a fresh name. It replaces a manual rename too; if it fails, the
current name stays.

[Translate Page](FEATURES.md#translate-page) uses Apple's on-device translation, not
Max or a cloud service.

## Shortcuts, Siri, and Spotlight

Vane adds four actions to the Shortcuts app, Siri, and Spotlight. Each one brings Vane
to the front:

- **Open URL in Vane** opens a page in a new tab in the current Space.
- **New Search in Vane** opens the search bar, like ⌘T.
- **Open in Little Vane** opens a page in a Little Vane window.
- **Switch to Space** shows the Space you pick in the front window.

The two URL actions accept only http and https addresses. Siri also knows phrases such as
"New search in Vane".

Builds from source get these actions only when Xcode is installed: `make-app.sh` uses
Xcode's `appintentsmetadataprocessor` to write `Metadata.appintents` into the app.
macOS lists the actions of ad-hoc signed builds but rejects some of their App Intents
requests, since they have no team ID, so try them in a build signed with your team.

## Agents and the `vane` CLI

With **Settings → Advanced → Developer → Allow agents to control Vane** on, agents running
as you can drive Vane from a terminal with the `vane` command: open tabs, read pages,
click, type and take screenshots. **Install**, just below the switch, puts the command in place and
teaches Claude Code, Codex and other agents to use it. While an agent uses a page or a tab, a
pill with **Stop** at the top of the page says what it is doing, and a pointer moves to each
element it uses. It can't quit Vane, delete data (except the cookies and storage of the site
a tab is on), install extensions or change privacy and security settings, but its `eval` command can read anything a page can, passwords typed into it
included, which is why the switch is off by default. See [the `vane` CLI](CLI.md).

## Live Folders

A Live Folder is a pinned folder that fills itself. Choose **New Live Folder** from a
Space's menu or the Pinned section's menu, then one of:

- **GitHub Pull Requests** or **GitHub Issues**: ones you're involved in, ones opened on
  your own repositories (**On My Repos**), or one repository, optionally only recent ones.
  **Edit Live Folder…** switches a folder between pull requests and issues. These refresh
  every five minutes, when you unfold the folder, or with **Refresh Now**, and show up to
  200 rows.
- **Feed…**: paste an RSS or Atom feed, or any page that links to one, like a blog, a
  news site or a YouTube channel. The folder shows the newest 25 posts and refreshes at
  most every 15 minutes. Feeds are fetched without cookies or sign-in.

```mermaid
flowchart LR
    N[New Live Folder] --> PR[GitHub Pull Requests<br/>check dots · up to 200 rows]
    N --> IS[GitHub Issues<br/>up to 200 rows]
    N --> FD[Feed<br/>newest 25 posts]
    PR & IS -->|every 5 min, on unfold,<br/>or Refresh Now| GH[(GitHub with your token)]
    FD -->|at most every 15 min,<br/>no cookies| W[(The feed's site)]
```

A row you take out stays out. Feed and Issues folders need this version of Vane. An older
Vane on another Mac shows them as plain folders with their tabs, and an older Mac that
renames or moves one may turn it into a plain folder everywhere. The iPhone app shows them
as plain folders too.

A pull-request row shows its CI checks as a dot, in the sidebar and in a collapsed
folder's hover list. VoiceOver reads the state too.

| Dot | Checks | Refresh |
| --- | --- | --- |
| 🟡 Yellow | Running | Every minute while Vane is in front |
| 🟢 Green | Passed | Every five minutes |
| 🔴 Red | Failed | Every five minutes |
| None | No checks, or only required ones nobody has posted | Every five minutes |

Turn the dots off with **Check status** in **Edit Live Folder…**. If GitHub won't return
check states, the dots go missing but the folder still refreshes.

### GitHub sign-in

Release builds sign in to GitHub in your browser; builds from source use a personal
access token. The token lives in the Keychain for that profile, separate from website
passwords, and never fills web forms or appears in password exports. Browser sign-ins
renew themselves; sign-ins from older builds need one reconnect.

If GitHub rejects the token, refreshes keep trying and **Edit Live Folder…** offers to
reconnect. Only signing out deletes the token. Console's `[vane] GitHub` messages tell a
missing token from a rejected one, without logging tokens.

## Favourite previews

GitHub, Gmail and Google Calendar favourites show a preview card when you pause over
them: open pull requests, inbox messages, or upcoming events. Move into the card to use
it; move away or press <kbd>Esc</kbd> to close it. From the keyboard, focus the favourite
and press <kbd>⌥↓</kbd>, or choose **Show Favourite Preview** from its menu. Items open in
a new tab in the favourite's profile. Gmail's **Compose** opens the website and sends
nothing.

Previews read the normal website with your existing sign-in. They don't use the Live
Folders token, Google APIs, AI or a Vane server. Results stay in memory, per profile and
account, and are cleared when you sign out, clear site data, or change preview settings.
Vane may check up to three favourites in the front window about every five minutes,
starting 12 seconds after launch, but never in private windows, with Battery Saver on, or
while Vane is in the background.

Turn previews off, or per service, in **Settings → General → Previews**. They're
separate from link previews.

## Developer-tools panels

Extensions with a `devtools_page`, such as React Developer Tools, add their own tabs to
Web Inspector. Open it with **View → Developer → Show Web Inspector** (⌥⌘I) or
**Inspect Element**. **Allow Web Inspector** must be on (it is unless you turned it off).
The extension's tabs sit next to Elements and Console.

- **Site access.** A panel can only read a page the extension has access to. Chrome lets
  DevTools extensions read any page they inspect. React and Vue DevTools ask for every site
  when you add them.
- **What works:** panels and their show and hide events, the theme,
  `inspectedWindow.eval`, `reload` and `tabId`, `network.onNavigated`, and messages
  between the panel, the page and the extension.
- **Not available:** sidebars in Elements and Sources, `network.getHAR` and request
  events, and `panels.openResource`. Extensions that subscribe to them still load, but
  those events never fire.
- **Tested:** React Developer Tools 8.0.0 shows react.dev's component tree. Vue.js
  devtools 8.2.1 adds its tab but stays on its loading screen.

## Limits

- **Not available:** real native messaging (so desktop-app bridges such as Claude Desktop's or
  1Password's), replacement new-tab pages,
  Chrome's Google-account sign-in (`identity.getAuthToken` and `oauth2`),
  and ZIP or CRX files from disk.
  [Chrome features in a WebKit browser](CHROMIUM-GAPS.md) explains which gaps Vane fills
  and which it can't.
- **`chrome.offscreen`** runs one hidden document per extension until it's closed or the
  extension reloads; one kept only for audio closes after 30 silent seconds, as in Chrome.
  The hidden page is never suspended, as in Chrome; idle, it uses next to no CPU. It gets every extension
  API, not only `runtime`. Camera, microphone, screen and location requests are denied
  there, though `USER_MEDIA`, `DISPLAY_MEDIA` and `GEOLOCATION` are accepted reasons. Reading the
  clipboard there gets nothing; writing it works.
- **Apple's iCloud Passwords extension** can't run: macOS only starts its helper for
  Apple-approved browsers. See [Password manager](PASSWORD-MANAGER.md) and the
  [investigation](EXTENSION-VALIDATION.md#icloud-passwords-investigation--2026-11-22).
- **Claude in Chrome** hasn't been tried with a real account. It can't read console or
  network events or answer page dialogs. Controlling background tabs, several at once, is a
  permission: Vane asks the first time it reaches for a tab you aren't looking at, remembers
  the answer, and shows it as **Control background tabs** on its page in Extensions. A driven
  tab's sidebar row shows it, and it isn't suspended while driven. Without the permission, a
  command on a background tab fails with a message telling the agent why and not to retry.
- **`chrome.debugger`** supports evaluating script, screenshots, mouse, keys and
  navigation; other protocol commands fail. **`chrome.tabGroups`** colours aren't shown,
  groups stay in one window, and `tabs.onUpdated` doesn't report group changes.
  `tabs.move` moves only Today tabs. A **`chrome.alarms`** alarm doesn't count the time the Mac
  is asleep, so one due then goes off late. An unpacked extension that calls `runtime.reload`
  isn't told `update`.
  **`chrome.sidePanel`** forgets its options when the extension reloads.
  **`chrome.downloads`** never fires `onDeterminingFilename`, treats a `prompt` name clash
  as "add a number", marks nothing as dangerous, and renumbers downloads after a relaunch.
  **`chrome.bookmarks`** supports nested folders and ordering locally for extensions. The native
  manager still lists folders flat. Each web address is saved once. Vane never fires
  `onChildrenReordered`. **`chrome.history`** reports every visit as a link. History removed
  through `history` or `browsingData` stays in local recovery points. **`chrome.browsingData`**
  never clears saved passwords or form data or extensions' own data, an origin clears its
  whole site, and site storage (local storage, IndexedDB and the like) is cleared only for
  "all time": a removal with `since` leaves it alone. With `origins`, `since` doesn't
  apply: those sites' cookies and caches are cleared whatever their age. `excludeOrigins` with
  `since` clears nothing.
  **`chrome.sessions`** has no closed windows or other devices. `chrome.readingList` isn't
  available: the Reading Queue saves articles from open tabs, not links.
- **Content blocking** covers part of EasyList; procedural selectors, complex regular
  expressions and other scriptlets are skipped. `trusted-*` scriptlets are skipped
  because they can rewrite pages. `name.*` matches any host with that label, not only
  public suffixes. There are no per-request block counts.
  Like uBlock Origin, `set-constant` locks its property, so a page script that later
  declares that name (`function x(){}`, `let x`) fails to run.
- **Settings and system APIs:** `privacy.network.networkPredictionEnabled` controls
  whether Vane may warm connections in this profile.
  It cannot enable predictive loading in Settings, override power limits, or control
  WebKit’s own DNS behavior. `fontSettings` covers only the minimum size and the font list. `chrome.proxy` takes a PAC
  script only when it sends each site direct or through one proxy server, and then only the
  domains the script names count. It can't use auto-detection or a different server per
  scheme. `<local>`, address ranges and entries with a port in the bypass list are accepted, but those hosts still
  go through the proxy. It never fires `onProxyError`, and can't go direct while macOS has a
  proxy on. The extension that set the proxy answers its sign-in through a blocking
  `webRequest.onAuthRequired` listener (`webRequestAuthProvider`), as VPN extensions do; it hears the page's full address only on sites the extension has access to. The proxy is in place before the first page of a launch and while the extension updates. Pages wait until a PAC script has been read, and links open in Vane rather than in a site's Dock app while an extension's proxy is on. Site icons, link previews, search suggestions, feeds and other fetches Vane makes for the profile use the proxy too; where it needs a sign-in, only once a page has signed in. GitHub Live Folders, AI, updates, Chrome Web Store downloads, the Wi-Fi sign-in check and filter lists don't use it. Private windows belong to no profile, so they keep macOS's proxy settings. A new `contentSettings` rule applies to the next request, not to a camera
  already on. `system.storage.ejectDevice` always fails, and `accessibilityFeatures` is
  missing.
- **Embedded frames** can't use location or notifications, nor, from another site, the camera or microphone.
- **Web notifications** come from open pages only. A page can use `new Notification` or
  `registration.showNotification`, but notifications from inside a service worker,
  `notificationclick` and Push (`PushManager`) aren't available, so a closed site
  can't notify you. A notification with the same `tag` replaces the last one without a sound
  or banner unless the site sets `renotify` or you had cleared it. A closed tab's notifications are removed. Icons are best effort;
  notification actions, images and badges aren't shown, and macOS decides how long a
  notification stays (`requireInteraction` does nothing). Like other browsers, Vane doesn't
  limit how many notifications an allowed site shows. Sites in private
  windows can't show any, and any left from an earlier run are removed at launch.
  Extension notifications are text only (no icons or images) and reach only the background
  worker, which keeps running while they're showing and is started for a click if it was
  stopped. A worker that's running but had nothing showing itself (the notification came
  from its popup) hears the click when it next adds a listener or shows one.
- **Favourite previews** depend on each site's page layout; when one changes, the card
  shows **Preview unavailable** instead of an empty list.
- Details and evidence: [Extension validation](EXTENSION-VALIDATION.md),
  [Worker navigator identity](EXTENSION-WORKER-IDENTITY.md),
  [Manifest V2 compatibility](MANIFEST-V2-COMPATIBILITY.md),
  [Site permissions](SITE-PERMISSIONS.md),
  [Real-site compatibility](REAL-SITE-COMPATIBILITY.md).
