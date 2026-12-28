# Site web apps ("Add to Dock") — design

## Intent

Let the user turn a site (YouTube, Gmail, Linear…) into its own Mac app, the way Safari's
File ▸ Add to Dock and Chrome's "Install YouTube" do: its own icon in the Dock, its own entry
in ⌘-Tab and Spotlight, one window with no browser chrome. The user asked for it by pointing
at Chrome's YouTube app and chose Safari's model (separate app, separate login) over a window
living inside Vane.

## Goals

- Any page in Vane can be installed as an app: name and icon editable before install.
- The installed app is a real app in `~/Applications/<Name>.app`: own Dock icon, ⌘-Tab, Spotlight,
  Launchpad, can be kept in the Dock, opens at login if the user adds it.
- One window per app, no tab strip, no sidebar, no address field. The page fills the window
  under the title bar (traffic lights + title, like Safari web apps).
- The user starts signed in: at install time the site's cookies **and its sign-in site's**
  are copied from the Vane profile the page was in (user's choice; see Cookies).
- Links that leave the app's scope open in the default browser (normally Vane).
- Links *into* an installed app's scope open in that app (user's choice, as Safari does):
  links from other apps, and cross-site link clicks in Vane tabs (see Link routing).
- Survives Vane updates: installed apps keep working, and get the newer host code.

## Non-goals (v1)

- Sharing a live login with Vane after install. Logins drift apart afterwards (Safari is the same).
- Vane's password autofill, iCloud sync, extensions, Spaces, Little Vane, Library in web apps.
  These depend on Vane's Developer ID signature (keychain access group, iCloud entitlements),
  which a locally signed app cannot carry.
- Web push notifications. (Revisit later if WebKit exposes them to WKWebView on macOS.)
- A management UI beyond "Show installed web apps in Finder". Removing = drag to Trash.
- iOS. iOS already has Add to Home Screen through Safari.

## Anti-goals

- Taking over or touching the user's main Vane profile, session, or data from the web app.
- A quarantined app that Gatekeeper blocks on first open, or a Dock restart/flash at install.
- Shipping a 70 MB copy of Vane per installed site.

## Constraints found in the code

- Vane is sandboxed (`Vane.entitlements`, app-sandbox) and Developer-ID signed with iCloud
  entitlements and an embedded provisioning profile. Files a sandboxed app writes get
  `com.apple.quarantine`, and it only has read access to `~/Applications`.
- There is an unsandboxed helper already: the `UpdateInstaller` XPC service, signed without the
  sandbox precisely to avoid update quarantine (`make-app.sh` lines ~263–277). That is the
  pattern for writing and signing the app bundle.
- Small standalone executables already exist next to the main one (`Sources/IconService`,
  `Sources/UpdateInstaller`), each built and copied into the bundle by `make-app.sh`.
- Dev builds are ad-hoc signed *with* the sandbox entitlement and run fine, which shows an
  ad-hoc + sandbox app is launchable locally.
- Module rules: `docs/agents/modules.md`. UI interaction rules: `docs/agents/ui-motion.md`.

## Approaches considered

1. **Small dedicated host app per site (picked).** A new executable target, `VaneWebApp`, a
   single-window WKWebView browser. Vane ships one signed template copy inside its bundle.
   Installing a site copies the template to `~/Applications/<Name>.app`, rewrites its
   Info.plist (bundle id, name, URL), drops in the icon, and ad-hoc re-signs it with the
   sandbox entitlement, all done by the unsandboxed helper. Its own bundle id gives it its own
   sandbox container, hence its own cookies and storage with no extra work. Small (a few MB),
   fast to launch. Trade-off: it has only the features we put in the host.
2. **A re-signed copy of Vane in "app mode".** Full engine, but about 70 MB per app. It also
   loses the keychain and iCloud anyway (restricted entitlements need the provisioning profile
   tied to Vane's bundle id), and Vane would need a second code path for running inside
   someone else's bundle. Rejected: all the cost, little of the benefit.
3. **A launcher that opens a chrome-less window inside Vane.** It shares the login, but the
   running window sits under Vane's Dock icon, which defeats the point. The user rejected it.
4. **Chrome's remote-window shim.** WebKit can't draw a page into another process's window.
   Not possible.

## Design

### Pieces

- **`Sources/VaneWebApp`**: the host's sources (built by `make-app.sh`, see Template build). It depends on WebKit,
  AppKit, and `VaneCore` at most. It must not import `vane` or feature modules: it would pull in
  the whole browser. It reads its configuration from its own Info.plist:
  `VaneWebAppStartURL`, `VaneWebAppScope` (URL prefix), `VaneWebAppVersion` (host version
  it was made from).
- **Template**: `make-app.sh` builds `VaneWebApp` and places it at
  `Vane.app/Contents/Library/WebAppHost.app`, signed like the other helpers (Developer ID in
  release, ad-hoc in dev).
- **Template build**: like `IconService` and `UpdateInstaller`, the host and the installer are
  compiled by `make-app.sh`'s `build_helper` (`xcrun swiftc` over listed sources), not as
  SwiftPM products. *(Builder check: that's existing practice; it was "new product" before.)*
- **Installer**: a new, separate unsandboxed XPC service `io.github.notnaki.vane.WebAppInstaller`,
  separate so the updater's attack surface doesn't grow. It has one narrow operation. Its
  connection check uses the same requirement as `UpdateInstaller.requirement` (Vane's
  team + identifier). **My call:** builds made without `SIGN_ID` (ad-hoc dev builds) compile
  the service with a requirement of `identifier "io.github.notnaki.vane"` only, chosen at build
  time in `make-app.sh`. That way agent and dev builds can install, and release builds never
  accept an ad-hoc caller. Input: name, start URL, scope, icon PNG data, target bundle id. It:
  1. copies the template to a private (0700) temp folder and checks the copy's signature
     (the service's own signer in a release, the template's hash in an ad-hoc build),
  2. writes the Info.plist keys (`CFBundleIdentifier`, `CFBundleName`, `CFBundleDisplayName`,
     the three `VaneWebApp*` keys) and `AppIcon.icns` built from the PNG,
  3. signs it with `codesign --force --sign - --options runtime --entitlements <web-app
     entitlements>`. With no explicit requirement the designated requirement is the cdhash,
     so the container and camera/microphone grants belong to this build; a rebuild is a new
     app to them. It reads that requirement (`cdhash H"…"`) back, checks the whole app
     against it before the move, and replies with it.
  4. moves it atomically to `~/Applications/<Name>.app` (create the folder if missing; on a
     name clash with a different app, add " 2"; an existing web app is replaced only when its
     id is one Vane named in `replaces` and its scope is the same; an app under the new id for
     another scope is never replaced, and the install fails),
  5. registers it with LaunchServices.
  Vane then opens it, passing the cookies (see Cookies). No login secrets are ever written into the bundle.
- **Bundle id**: `io.github.notnaki.vane.webapp.<128 random bits>`, new for every install.
  Each install, a re-add included, gets a fresh sandbox container: since macOS 14 a container belongs to the signature that made it,
  and the cdhash signature changes with every build, so reusing an id would leave the new
  build facing its predecessor's container (an "access data from other apps" prompt, or no
  access). Re-adding a site is therefore a fresh app: the old copy and its data are replaced,
  and the login is copied again. Vane records which site and profile each id was made for and
  sends the recorded ids of the same site and profile as `replaces`. The same site installed
  from two profiles makes two apps (my call). The sheet prefills the second one's name as
  "<Name> (<Profile>)", so the two don't look identical in the Dock.
- **Apps added before per-install ids**: they used an id made from the scope URL and
  profile id. They are not recorded, so they no longer take links, and re-adding the site trashes the bundle (that id
  is sent in `replaces`). Their container, `~/Library/Containers/<old id>`, stays behind.
  The Add to Dock sheet names such apps while any are left, and after one is replaced Vane
  says where its container is; macOS keeps Vane out of it, so the user deletes it. Release
  notes must say so too.
- **Web-app entitlements** (new file next to `Vane.entitlements`): app-sandbox, network
  client, camera, microphone, audio-input, location, downloads read-write, user-selected
  read-write, print, and the `mach-lookup.global-name` exceptions for
  `com.apple.PIPAgent` (Picture in Picture) and `com.apple.Safari.SafeBrowsing.Service`
  (deceptive-site warnings), with the same reasons as in `Vane.entitlements`. No iCloud, no
  keychain groups, no restricted entitlements.
  Info.plist carries the matching usage strings (copied from Vane's).

### Install flow in Vane

- **Entry points**: File ▸ "Add to Dock…" (Safari's name and place), and the same item in the
  tab's context menu. Disabled for non-http(s) pages and Vane's own pages.
- **Sheet** (on the window, standard sheet motion per ui-motion.md): icon preview, a Name field
  (prefilled from the manifest `short_name`/`name`, else `<title>`), and Cancel / Add.
  ```
  ┌───────────────────────────────┐
  │   [icon]   Name: [YouTube   ] │
  │            youtube.com        │
  │              [Cancel]  [Add]  │
  └───────────────────────────────┘
  ```
- **What is read from the page**:
  - Web app manifest (`<link rel="manifest">`): `name`, `short_name`, `start_url`, `scope`,
    largest square `icons` entry.
  - Else `apple-touch-icon`, else the largest favicon, else a letter tile.
  - Scope defaults to the page's origin. Start URL defaults to the manifest's, else the current URL.
- **Icon**: draw it on a macOS-style rounded-square tile with a white or sampled background,
  so small favicons don't look lost (Safari does this). Output at 1024 px.
- **Cookies** (user's choice: the site plus its sign-in site). Read from the tab's profile
  store (`WKHTTPCookieStore.allCookies`) and copy those whose domain is:
  - the scope's registrable domain or its subdomains, and
  - a sign-in site the page uses. That's detected from the tab's navigation history during this
    session: registrable domains the tab passed through on a top-level navigation that ended
    back on the site, which covers redirect-based SSO. It's combined with a small built-in list
    of identity providers, each tied to the sites it serves. Example: `google.com` for
    `youtube.com`, `gmail.com`, `google.com` subdomains; `microsoftonline.com`/`live.com` for
    Microsoft sites; `apple.com` for Apple sites; `github.com` for GitHub.
  - Detection and the list are pure functions with unit tests.

  **Transport (revised after code review):** there's no cookie file in the bundle and nothing
  in the environment. The environment stays readable through `ps -E` for the app's whole life,
  even after `unsetenv`. Vane writes the cookies (JSON) to a 0600 file
  `*.vanewebappcookies` in its own temporary folder, which sits inside its App Data–protected
  container. It then opens the new app *with that file* (`NSWorkspace.open([file], withApplicationAt:)`),
  so Launch Services lends the sandboxed app read access. The host declares the extension
  with `LSHandlerRank None`, so it never handles such files otherwise. The host imports the
  cookies before its first load (the file can arrive before `applicationDidFinishLaunching`).
  Vane deletes the file 30 s later, and clears leftovers at the next Add to Dock. Adding the
  same site again sends the login again, which refreshes it.

### Link routing (user's choice: links open in the installed app)

- **Index**: at each install Vane records the app's bundle id, scope, profile, name and
  signature (`identifier "<id>" and cdhash H"…"`, with the cdhash the installer replied
  with) in its own defaults, and drops records whose bundle is no longer in `~/Applications`.
  The sign-in hand-off checks the bundle against that record again right before it opens it. The in-memory list comes from
  scanning `~/Applications` for bundles with a recorded id, using the recorded scope and
  name, never the bundle's plist. Before a link goes to an app, its signature is checked
  against the record; other bundles with a web-app id are ignored. The list is refreshed when
  a routed open fails, since the user may have trashed the app.
- **From other apps**: in `URLHandling.open` / `LinksHooks.openURLs`, a URL whose prefix matches
  an installed app's scope goes to that app (`NSWorkspace.open([url], withApplicationAt:)`)
  before Air Traffic and Little Vane rules. The longest scope wins.
- **From Vane tabs**: a user-activated link click (`navigationType == .linkActivated`, a
  top-level frame) to an installed app's scope, from a page *outside* that scope, is cancelled
  and sent to the app. Typed URLs, redirects, script navigations, and clicks within the same
  scope stay in Vane, so browsing youtube.com in a Vane tab still works. ⌥-click (or the
  "Open Link in Vane" context menu) keeps the link in Vane.
- **The host** opens incoming URLs (`application(_:open:)`) in its window when they're in scope.
  Anything else goes to the default browser.
- After install, Vane shows a short confirmation and the helper opens the app. The user keeps it
  in the Dock with Options ▸ Keep in Dock, the system's own gesture. We don't edit the Dock's
  prefs or restart the Dock.

### The host app (`VaneWebApp`)

- One window, title bar with the page title, a full-size content WKWebView. It restores its frame.
  Closing the last window keeps the app running (standard); reopening from the Dock
  opens the start URL.
- Navigation: ⌘[ / ⌘], two-finger swipe, ⌘R, ⌘L shows the current URL in a small field
  (Safari web apps do this), ⌘F find, ⌘+/⌘−/⌘0 zoom, ⌘P print, full screen, Picture in Picture.
- Scope: a top-level navigation outside `VaneWebAppScope` opens with the default browser
  (`NSWorkspace.open`) and doesn't load in the app. Usually that's Vane; if another browser
  is the default, it goes there, which is the user's own setting. "Open in Vane" in the menu
  targets Vane by bundle id. OAuth-style popups (`window.open`) load in a
  child window inside the app, so sign-in flows that bounce through another domain still work.
  Each needs a click or key in the page, which counts for five seconds while the page waits for its server.
- Downloads go to ~/Downloads. Site permission prompts (camera, mic, location) are plain alerts
  remembered per app.
- Menu: App ▸ About / Quit / "Open in Vane" (opens the current URL in Vane).
- Data: its own sandbox container (from the bundle id). Nothing reads Vane's data.

### Keeping installed apps current

- No in-place rebuilds. With a cdhash signature a rebuilt bundle is a different app to its own
  container and to camera/mic grants, so a rebuild could not keep the app's data. Installed
  apps keep the host they were built with; to update one, the user re-adds the site, which
  makes a fresh app and copies the login again (its other data is lost). File ▸ Update Dock
  Apps… does this for the apps the user ticks, keeping their names, icons and start pages. It
  lists apps whose `VaneWebAppVersion` is older than the shipped template's `CFBundleVersion`,
  a whole number raised by hand when a host change is worth that loss, and apps from before
  per-install ids, whose profile is found by matching the id. Nothing updates on its own.

### Spike first (from the builder check; do this before the main plan)

Since macOS 14, a sandbox container is tied to the signature of the app that owns it, and
App Management protection guards app bundles from being replaced by other processes.
Prove both by hand on this Mac (macOS 27), with a throwaway ad-hoc host:
1. Make an app, launch it, set a cookie. Rebuild it with a different binary but the same
   bundle id and the explicit `designated => identifier` requirement, then relaunch.
   Is the cookie still there, with no "access data from other apps" prompt?
2. Can the unsandboxed helper replace that bundle in `~/Applications` without a prompt or
   denial?
Superseded: apps are now signed with their cdhash requirement and get a new id per install
(see Bundle id), so (1) no longer applies and there are no automatic host updates. Original
plan: if (1) fails, drop automatic host updates: installed apps keep the host they were built with,
and Vane offers "Update" per app, which reinstalls the app and so copies the cookies again
(its data is lost). If (2) prompts, updates and reinstalls replace the bundle in place and
the prompt is documented.

## Testing

- Unit-test the pure parts headlessly: manifest parsing → (name, start, scope, icon choice),
  scope matching, bundle-id derivation, Info.plist rewriting, cookie filtering by domain.
- A check (in `VaneChecks`, run without a window server, against a `make-app.sh` build so
  the template exists) that asks the real `WebAppInstaller` XPC service to install into a temp
  folder (the target folder is a parameter, but only the check can override it), then
  verifies the result with `codesign --verify --strict`, its plist keys, and no quarantine xattr.
- Unit tests for routing: scope matching, the longest scope winning, and the link-click rule
  (linkActivated + out-of-scope source only).
- No GUI launches by agents (see memories on test windows). The user verifies installing and
  opening an app by hand before merge, with snapshots/video per the visual-check rule.

## Left to the builder

- Whether the installer lives in `UpdateInstaller` or a new XPC service.
- How the icns gets built (`iconutil` from an iconset in the helper is fine).
- Exact host window details within the behaviour above.
- Whether the "Add to Dock" model code sits in `VaneWindows`, `VaneLinks`, or a new feature module,
  per `docs/agents/modules.md`.
