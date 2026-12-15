# Site Web Apps Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** File ▸ Add to Dock… turns the current site into `~/Applications/<Name>.app`, a small single-window WKWebView app with its own Dock icon. Matching links open in it.

**Architecture:** Pure rules live in `VaneCore` and are compiled into Vane, the host and the installer. The host (`Sources/VaneWebApp`) and an unsandboxed installer XPC service (`Sources/WebAppInstaller`) are built by `make-app.sh`'s `build_helper`, like IconService. Vane gathers the name, icon and cookies, asks the XPC service to build and sign the bundle, then launches it with the cookies in its environment.

**Tech Stack:** Swift 6, AppKit, WebKit, NSXPC, ImageIO (icns), `/usr/bin/codesign`.

**Spec:** `docs/superpowers/specs/2026-12-15-site-web-apps-design.md`

## Global Constraints

- Bundle id prefix `io.github.notnaki.vane.webapp.`; Info.plist keys `VaneWebAppStartURL`, `VaneWebAppScope`, `VaneWebAppVersion`.
- Installer XPC name `io.github.notnaki.vane.WebAppInstaller`. It accepts only its host Vane's designated requirement (same pattern as IconService).
- Template at `Vane.app/Contents/Library/WebAppHost.app`. Installed apps are signed `codesign --force --sign - -r='designated => identifier "<id>"' --entitlements installer/WebApp.entitlements`.
- Cookie hand-off env var `VANE_WEBAPP_COOKIES`, never on disk, never logged.
- No GUI launches by agents. The user verifies by hand.

## Deviations taken at build time (ponytail)

- Sign-in sites come from the built-in identity-provider list only. There's no navigation-history detection; add it when a site in the wild needs it.
- No automatic host refresh on Vane update; the spike (GUI) is the user's call. Running Add to Dock again on the same site rebuilds the app in place (same bundle id).
- Host: no find-in-page or ⌘L URL field in v1.

## Review Focus

1. Scope matching must not leak: `https://youtube.com.evil.com` must not match scope `https://youtube.com/`. (Task 1 test)
2. A name with `/` or `:` or an empty name must give a safe file name. (Task 1 test)
3. A page with no manifest and no touch icon still installs, with a letter tile. (Task 4 fallback)
4. An out-of-scope OAuth popup in the host loads in a child window, not the browser. (Task 2)
5. A link click inside the same scope in a Vane tab stays in Vane. (Task 1 test of `shouldRoute`)

---

### Task 1: Pure rules (`Sources/VaneCore/WebApps.swift`)

- Produces `public enum WebAppRules` with:
  - `static let bundlePrefix = "io.github.notnaki.vane.webapp."`
  - `static func scope(start: URL, manifestScope: String?) -> URL`: the manifest scope resolved against start if same origin, else the origin + "/".
  - `static func inScope(_ url: URL, scope: URL) -> Bool`: same scheme+host+port, and the path has the scope's path as a prefix.
  - `static func bundleID(scope: URL, profile: String) -> String`: prefix + the first 12 hex chars of SHA-256(scope + "|" + profile). (A small inline FNV-1a 64 works if CryptoKit isn't wanted in VaneCore: deterministic and stable.)
  - `static func fileName(_ name: String) -> String`: strips `/ : \0` and leading dots, trims, caps at 60 characters, and falls back to "Web App".
  - `static func cookieDomains(scopeHost: String) -> [String]`: the registrable domain (last two labels, or three when the second-to-last is in `["co","com","org","net","ac","gov","edu"]` with a two-letter TLD), plus the identity-provider domains from a table. Google: youtube.com, gmail.com, google.com → `google.com`, `accounts.google.com`, `youtube.com`. Microsoft: office.com, live.com, outlook.com, microsoft.com → `microsoftonline.com`, `live.com`, `microsoft.com`. Apple: icloud.com, apple.com → `apple.com`, `icloud.com`. GitHub: github.com → `github.com`.
  - `static func cookieMatches(_ cookieDomain: String, domains: [String]) -> Bool`: strips the leading dot and matches exactly or as a subdomain.
  - `static func route(_ url: URL, apps: [(scope: URL, id: String)]) -> String?`: the app with the longest matching scope.
- Tests: `Tests/VaneTests/WebAppRulesTests.swift`. Cover evil-suffix hosts, a scope path prefix, ports, bundle-id stability (same input → same id; different profile → different id), file names (`"a/b:c"`→`"abc"`, `""`→`"Web App"`, `".x"`→`"x"`), cookie domains for `www.youtube.com` including `google.com`, `bbc.co.uk` → `bbc.co.uk`, and the longest-scope route.

### Task 2: Host app (`Sources/VaneWebApp/main.swift`) + template plumbing

- Reads `VaneWebAppStartURL`/`VaneWebAppScope` from `Bundle.main`. Imports `VANE_WEBAPP_COOKIES` (JSON `[[String:String]]` of HTTPCookie property raw keys; `Expires` as an epoch string) into `WKWebsiteDataStore.default().httpCookieStore` before the first load, then `unsetenv`.
- One window: `titlebarAppearsTransparent=false`, `setFrameAutosaveName("main")`, WKWebView `allowsBackForwardNavigationGestures`, `allowsMagnification`, full-screen enabled.
- Navigation: a main-frame navigation out of scope (`WebAppRules.inScope`) → `.cancel` + `NSWorkspace.open`, unless the web view is a popup (`createWebViewWith` makes a child window whose navigations are always allowed). Downloads: an unshowable MIME type → `.download`, saved to `~/Downloads`.
- `application(_:open:)` loads an in-scope URL, else opens it externally. `applicationShouldHandleReopen` shows the window again.
- Menus: App (About, Open in Vane `io.github.notnaki.vane`, Hide, Quit); Edit (standard); View (Reload ⌘R, Actual Size ⌘0, Zoom In ⌘+, Zoom Out ⌘−, full screen); History (Back ⌘[, Forward ⌘]); Window.
- `installer/WebAppHost-Info.plist` (template values; usage strings copied from make-app.sh's Info.plist), `installer/WebApp.entitlements` (spec list, plus the PIPAgent and SafeBrowsing exceptions).
- `make-app.sh`: `build_helper` for the host (`Sources/VaneCore/WebApps.swift Sources/VaneWebApp/main.swift`), assembled at `Contents/Library/WebAppHost.app`, signed with WebApp.entitlements before the outer app (both the release and ad-hoc branches).
- Verify: `./make-app.sh debug` succeeds; `codesign --verify --deep --strict Vane.app`.

### Task 3: Installer XPC (`Sources/WebAppInstaller/`)

- `Sources/VaneMenu/WebAppInstalling.swift` (Foundation only, compiled into both): `@objc protocol VaneWebAppInstalling { func install(_ request: [String: String], icon: Data, withReply: @escaping @Sendable (String?, String?) -> Void) }`, where the request keys are `name`, `bundleID`, `startURL`, `scope`; reply is (app path, error). Plus `enum WebAppBundle { static func build(template: URL, request: [String:String], icon: Data, entitlements: URL, into folder: URL) throws -> URL }`, which does copy → write the plist keys + `CFBundleName/DisplayName/Identifier`, `VaneWebAppVersion` = the template's `CFBundleVersion` → write `Resources/AppIcon.icns` → codesign → move into `folder`. Same bundle id at the target name: replace. Name taken by another app: try " 2", " 3"…
- `main.swift`: an NSXPCListener service with the IconService-style requirement (`AppIconPersistence.hostBundle` + `signingRequirement`); `folder` = `~/Applications` (real home, via `getpwuid`); `LSRegisterURL` after success.
- `installer/WebAppInstaller-Info.plist`; make-app.sh builds, places and signs it (no sandbox).
- Verify: a scratch harness compiles `WebAppInstalling.swift` + `WebApps.swift` and calls `WebAppBundle.build` into a temp folder using the template from Task 2 → `codesign --verify --strict` passes, `xattr` shows no quarantine, and the plist keys are present.

### Task 4: Vane side (`Sources/Vane/WebApps.swift` routing, `Sources/VaneMenu/AddToDock.swift` UI) + menu

- `@MainActor package enum WebApps`:
  - `static private(set) var installed: [(scope: URL, id: String, url: URL)]`; `static func reindex()` scans `~/Applications/*.app` Info.plists for the bundle prefix. It's called at bootstrap and after install.
  - `static func addToDock(_ tab: Tab)`: in the page, JS gathers `document.title`, the manifest href and the touch/icon hrefs → fetches the manifest JSON and the best icon (URLSession) → renders a 1024 rounded tile (falling back to a letter tile) → shows an NSAlert sheet with icon + name field (+ "(Profile)" when one already exists) → the XPC install → collects cookies from `ProfileManager.dataStore(for: tab.profileID)` filtered by `WebAppRules.cookieDomains`/`cookieMatches` → `NSWorkspace.openApplication(at:configuration:)` with `environment["VANE_WEBAPP_COOKIES"]`.
  - `static func open(_ url: URL) -> Bool`: routes to an installed app if one matches.
- `Command.addToDock` ("Add to Dock…", File group, no default key), File menu item after Share…, validated for http(s), non-private tabs.
- Routing: in `URLHandling.open`, filter out URLs that `WebApps.open` takes. In `Tab.decideNavigationPolicy`, after the `vane://` block: `linkActivated`, main frame, no ⌥, target routes to an app, and the source (`committedURL`) is not in that scope → `.cancel` + open in the app.
- Verify: `swift build`, then `swift test --filter WebAppRulesTests`, plus keybinding checks, if any, enumerate commands.
