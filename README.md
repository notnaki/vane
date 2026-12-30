<p align="center">
  <img src="AppIcons/Previews/Normal.png" width="128" height="128" alt="Vane app icon">
</p>

<h1 align="center">Vane</h1>

<p align="center">
  <strong>A native macOS browser. A little more room for the web.</strong>
</p>

<p align="center">
  A free, open-source Arc replacement for Mac. No account, no tracking.
</p>

<p align="center">
  <a href="https://github.com/notnaki/vane/releases/latest/download/Vane.dmg"><strong>⬇ Download for Mac</strong></a>
  &nbsp;·&nbsp;
  <a href="https://apps.apple.com/us/app/vane-browser/id6840165484">iPhone and iPad</a>
  &nbsp;·&nbsp;
  <a href="https://vane.so/">Website</a>
  &nbsp;·&nbsp;
  <a href="docs/README.md">Documentation</a>
  &nbsp;·&nbsp;
  <a href="https://www.reddit.com/r/vaneapp/">Reddit</a>
  &nbsp;·&nbsp;
  <a href="#contributing">Contribute</a>
</p>

<p align="center">
  <a href="https://github.com/notnaki/vane/releases/latest"><img src="https://img.shields.io/github/v/release/notnaki/vane?label=release&color=4c6ef5" alt="Latest release"></a>
  <a href="https://github.com/notnaki/vane/actions/workflows/checks.yml"><img src="https://github.com/notnaki/vane/actions/workflows/checks.yml/badge.svg?branch=main" alt="CI checks"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-black?logo=apple" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Swift-WebKit-F05138?logo=swift&logoColor=white" alt="Built with Swift and WebKit">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>

<br>

<p align="center">
  <a href="https://vane.so/"><picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="https://vane.so/media/vane-session-poster.webp?v=4">
    <source type="image/avif" srcset="https://vane.so/media/vane-session-readme.avif">
    <img src="https://vane.so/media/vane-session-poster.webp?v=4" alt="Vane in use: opening a page from the command bar, switching Spaces, dragging a tab into Split View, peeking at a link, and reading an article in Little Vane" width="900">
  </picture></a>
</p>

<p align="center"><sub>The command bar, Spaces, Split View, Peek, and Little Vane in 29 seconds. <a href="https://github.com/notnaki/vane/blob/website/media/README.md">About this video</a>.</sub></p>

Vane is a browser built with Swift, SwiftUI, AppKit, and Apple's WebKit. It keeps
your tabs in a sidebar, sorts them into Spaces, and adds tools for reading,
collecting, and reshaping the web.

[byearc](https://byearc.com/) scores Arc replacements by how many of Arc's features they
have. When Arc shut down, The Verge reported that Vane was one of a few, out of 132, that
["had reached 100 percent feature match"](https://www.theverge.com/tech/1060746/arc-browser-shutdown-alternatives-legacy).

**If Vane is useful to you, please star it.** Stars help other people find it.

## Coming from Arc

Arc stopped working on December 22, 2026, but its data should still be on your Mac.
Choose **Vane → Import from Arc…** to bring over your Spaces, pinned tabs, history,
bookmarks, and passwords. You see what Vane found before anything is imported.
[Step-by-step guide](https://vane.so/arc.html).

## Install

Vane needs an Apple silicon Mac on macOS 26 or later.

1. Download [`Vane.dmg`](https://github.com/notnaki/vane/releases/latest/download/Vane.dmg).
2. Open it and drag Vane to Applications.
3. Open Vane. You can skip the welcome, or use it to import from another browser.

Or install it with [Homebrew](https://brew.sh):

```sh
brew install --cask notnaki/tap/vane
```

On a Mac account that isn't an administrator, put Vane in the Applications folder in your
home folder instead; it can't update itself in the shared one.

Vane updates itself, however you installed it. Choose **Vane → Check for Updates…** to
check now. To try early builds, switch **Settings → General → Updates → Update channel** to **Nightly**;
switching back to **Stable** waits for the next stable release rather than downgrading.
[How releases work](docs/RELEASING.md#release-cadence).

## Features

| | |
| --- | --- |
| **Browsing** | Sidebar tabs, Favourites, pinned tabs, nested folders, Split View, Peek, Little Vane, private windows, Handoff, and Translate. |
| **Organizing** | Spaces and Space templates, Tidy Tabs, Library, bookmarks, and searchable history. |
| **Reading** | Reader, an offline reading queue, find on page, and page capture. |
| **Media** | Picture in Picture, a sidebar mini-player, and Pause All Media. |
| **Making it yours** | Easels, per-site Boosts, themes, app icons, the Streamlined style, custom search engines, and rebindable shortcuts. |
| **Your data** | Profiles, Keychain passwords with Touch ID, passkeys, imports from Arc, Zen, Chrome, Firefox, Safari, Arc replacements like Search and Zigzag, and [others](docs/DATA-AND-PRIVACY.md#import-from-another-browser) (tabs and Spaces included), backups, and optional iCloud sync. |
| **Extensions** | Chrome Web Store and Safari extensions, content blocking with filter lists and a switch for cookie banners, Live Folders for GitHub and RSS feeds, and AI features with your own keys or ChatGPT plan. |

<table>
  <tr>
    <td width="50%"><img src="https://vane.so/media/vane-command-v2-1536.webp" alt="The command bar searching tabs, history, and actions"><br><sub><b>Command bar.</b> Search, site search, actions, and Ask AI in one field.</sub></td>
    <td width="50%"><img src="https://vane.so/media/vane-split-v2-1536.webp" alt="Two pages side by side in Split View"><br><sub><b>Split View.</b> Two to four pages in one tab.</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="https://vane.so/media/vane-library-v2-1536.webp" alt="Library with downloads, media, and Easels"><br><sub><b>Library.</b> Downloads, media, Easels, and archived tabs.</sub></td>
    <td width="50%"><img src="https://vane.so/media/vane-varied-little-v1-1536.webp" alt="A compact Little Vane window over the desktop"><br><sub><b>Little Vane.</b> One compact page for a quick link.</sub></td>
  </tr>
</table>

## Getting around

| Action | Shortcut | | Action | Shortcut |
| --- | --- | --- | --- | --- |
| New tab or search | <kbd>⌘</kbd> <kbd>T</kbd> | | Find on page | <kbd>⌘</kbd> <kbd>F</kbd> |
| Address bar | <kbd>⌘</kbd> <kbd>L</kbd> | | Library | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>L</kbd> |
| Reopen closed tab | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>T</kbd> | | History | <kbd>⌘</kbd> <kbd>Y</kbd> |
| Toggle sidebar | <kbd>⌘</kbd> <kbd>S</kbd> | | Show Toolbar | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>D</kbd> |

Swipe across the sidebar to change Spaces. Every shortcut can be changed in
**Settings → Shortcuts**. The [browsing guide](docs/BROWSING.md) covers the rest.

## Documentation

| Guide | Covers |
| --- | --- |
| [Everyday browsing](docs/BROWSING.md) | Tabs, Spaces, windows, search, shortcuts, Library, downloads, and media. |
| [Reading and customization](docs/FEATURES.md) | Reader, Easels, capture, Boosts, templates, appearance, and Battery Saver. |
| [Profiles, data, and privacy](docs/DATA-AND-PRIVACY.md) | Passwords, imports, backups, website data, iCloud, and private browsing. |
| [Extensions and integrations](docs/INTEGRATIONS.md) | Extensions, content blocking, site permissions, AI, and Live Folders. |
| [Development](docs/DEVELOPMENT.md) | Building, testing, and project structure. |

The [documentation index](docs/README.md) lists everything, including the
compatibility and reliability records. The [privacy policy](PRIVACY.md) explains
what Vane stores and sends. There is also a visual
[field guide](https://vane.so/docs.html) on the website.

## Build from source

<details>
<summary>Requirements and steps</summary>

You need macOS 26 or later and Xcode 26 or later.

```sh
git clone https://github.com/notnaki/vane.git
cd vane
./make-app.sh        # or ./make-app.sh debug for a faster build
open Vane.app
```

`make-app.sh` builds the app with its helpers, icons, and resources and signs it
for local use. Local builds don't include iCloud sync or passkeys, which need
Vane's provisioning profile. See [development](docs/DEVELOPMENT.md#setup-and-local-builds)
for tests and the CLI. The iPhone app lives in [`iOS/`](iOS/README.md).

</details>

## Limits

Vane is in active development, and these docs follow `main`, so a feature may land here a
little before it reaches a release. Check this list before making Vane your only browser.

Vane renders pages with the system WebKit, so site support follows your macOS version.

- **Not every site works.** Netflix (4K and Dolby Vision), Spotify, and Disney+ (720p)
  play, but some sites and sign-ins still break. See the
  [compatibility record](docs/REAL-SITE-COMPATIBILITY.md).
- **Extensions are WebKit extensions.** Vane installs from the Chrome Web Store
  and fills in many Chrome-only APIs, but not every extension will work.
- **Folder uploads are off on macOS 27.0.x** because of a WebKit crash.
  Single files upload normally.
- **Password autofill is heuristic.** It can't reach closed shadow roots.
  iCloud Passwords aren't available to third-party browsers.
- **Unsaved form text can be lost** in a crash. See
  [draft protection](docs/DRAFT-PROTECTION.md) and [crash recovery](docs/CRASH-RECOVERY.md).
- **Some features use private WebKit APIs**, which a macOS update can break.

## Contributing

Bug reports, documentation fixes, and focused code changes are welcome. Start
with the [contributor guide](CONTRIBUTING.md). Questions and ideas are
welcome on [r/vaneapp](https://www.reddit.com/r/vaneapp/).

To report a problem from inside Vane, choose **Help → Report a Problem…**. You
can attach recent diagnostic events (event names and error codes only, never URLs
or page content), preview the report, and open a prefilled GitHub issue. Nothing
is sent without you. You can also use the
[issue templates](https://github.com/notnaki/vane/issues/new/choose). Report
security issues [privately](https://github.com/notnaki/vane/security/advisories/new)
under the [security policy](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE). Bundled fonts are credited in
[Sources/Vane/EaselFonts](Sources/Vane/EaselFonts/SOURCE.md).
