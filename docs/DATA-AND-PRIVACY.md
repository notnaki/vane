# Profiles, data, and privacy

[Documentation index](README.md) · [Project README](../README.md)

Vane keeps your browsing data on your Mac. This guide covers profiles, passwords,
importing and exporting, backups, folder locks, and what Vane sends elsewhere. The
[privacy policy](../PRIVACY.md) covers the main outgoing requests and retention.

Passwords, Privacy and Security, Website Data and Clear Browsing Data open as a
[settings tab](BROWSING.md#settings-pages-in-a-tab). Reach them from the rows in
**Settings → Profiles**, or type `vane://` in the command bar. Each page has a profile
menu.

## Profiles and private browsing

```mermaid
flowchart TB
    subgraph Profile["Profile (one per identity)"]
        direction LR
        Data[History · bookmarks · passwords<br/>cookies · website storage · extensions]
        Fav[Favourites]
        Sp[Spaces → Pinned and Today tabs]
    end
    Lib[Library: every regular profile together] -.-> Profile
    Priv["Private window: temporary profile,<br/>gone when the last one closes"]
```

A profile keeps its own Spaces, history, bookmarks, passwords, cookies and website
storage, and extensions. Favourites are shared within a profile.

- **Create, rename or delete:** **Settings → Profiles**. Use **+** to add, the pencil to
  rename, **Manage Spaces…** for its Spaces, and **−** to delete.
- **Switch:** **Spaces → Profiles**, or pick one of the profile's Spaces.

Deleting a profile removes its history, bookmarks, passwords, cookies, archived tabs,
captures saved to Media and extensions, including their stored data. Every local recovery
point goes too, since each one holds that profile's data. You can't delete the last profile. Back up
first, and export passwords separately: backups don't contain them.

Library shows downloads, media, Spaces, Easels, Boosts, archived tabs and offline articles
from every regular profile together. Reader preferences and filter-list sources are shared
by all profiles.

**Private windows** use a temporary profile with a glasses icon and a near-black theme.
They have no saved Spaces, history, passwords, extensions or cloud AI. They can't save
Easels, templates or offline articles. Site decisions, Boosts and tab-title overrides
live in memory. When the last private window closes, its website data, unfinished
downloads and download records go; files you downloaded stay on disk, in the download
folder of the profile you were using. Private browsing
does not hide your activity from your network or the sites you visit.

## Passwords and passkeys

Saved passwords live in your Mac's login Keychain, separately for each profile. Open
**Settings → Profiles → Passwords**, or choose **Vane → Passwords → Manage Saved
Passwords…**.

| Protection | Default |
| --- | --- |
| **Require Touch ID to view passwords**: the page stays locked until you touch the sensor or choose **Use Password…**. It locks again after five minutes idle, when you leave the page or switch profile, and when the screen locks, the display or the Mac sleeps or you switch users. | On, app-wide |
| **Require Touch ID to fill passwords**: Vane asks before filling a password, then not again for five minutes, or until the screen locks, the display or the Mac sleeps or you switch users. Turning it off asks first. | On, app-wide |
| Revealing, copying or editing a password always asks. Revealed passwords hide after 60 seconds; a copied password leaves the clipboard after 60 seconds unless you've copied something else. | Always |
| **Offer to save passwords** after you submit a form. Turn it off if you use an extension password manager. | On, per profile |

Delete a password and it disappears at once with **Undo** for five seconds, or press
<kbd>⌘Z</kbd>. The password generator makes 12–64 characters with your choice of
lowercase, uppercase, numbers and symbols. Vane never submits a form for you. Private
windows never read, fill or save passwords. See [Password manager](PASSWORD-MANAGER.md)
for how autofill and saving work.

**Passkeys** use the macOS passkey sheet, with Touch ID and Apple Passwords or another
passkey app you've turned on. Release builds from 0.2.4 carry Apple's browser passkey
entitlement; local builds don't, and the ⓘ beside the Passwords heading says which you have. Vane doesn't store
passkeys itself.

**Apple Passwords (iCloud Keychain)** can't fill in Vane yet. To bring them over, export a
CSV from the Passwords app, choose **Vane → Passwords → Import Passwords…**, then delete
the CSV. The copy doesn't follow later changes on your other devices.

## Imports and exports

### Import from another browser

| Source | Command | What comes across |
| --- | --- | --- |
| Arc | **Vane → Import from Arc…** | Spaces and tabs, pinned split views, Space icons, history, bookmarks, passwords, Air Traffic Control rules, and sessions (cookies) |
| An Arc that is gone from this Mac | **Vane → Import Arc Export File…** | Spaces, folders and tab addresses, from the `Arc Data Export.md` that Arc's **Settings → Advanced → Export Data** saved |
| Every other browser below | **Vane → Import History & Bookmarks…** | See the table below |
| A password CSV | **Vane → Passwords → Import Passwords…** | Website, username and password |

What each browser brings with **Import History & Bookmarks…**:

| Browser | Found automatically | History | Bookmarks (with folders) | Open and pinned tabs | Favourites | Cookies / sessions | Passwords |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Zen | ✓ every profile | ✓ | ✓ | ✓ each Zen Space becomes a Vane Space (name, emoji icon, theme colour) with its pinned tabs and folders, and open tabs | ✓ from Essentials | ✓ optional | CSV |
| Chrome, Edge, Brave, Vivaldi, Opera, Chromium | ✓ every profile | ✓ | ✓ | ✓ one Space: pinned tabs Pinned, open tabs Today, tab groups as folders | — | ✓ optional | CSV |
| Dia, Thorium, Helium, Opera GX, Comet | ✓ every profile | ✓ | ✓ | ✓ as for Chrome | — | — | CSV |
| Firefox, Floorp, LibreWolf, Waterfox | ✓ every profile | ✓ | ✓ | ✓ one Space: pinned tabs Pinned, open tabs Today, tab groups as folders | — | ✓ optional | CSV |
| Arc | ✓ every profile | ✓ | ✓ | use **Import from Arc…** | use **Import from Arc…** | ✓ optional | use **Import from Arc…** |
| Safari | ✓ | ✓ | ✓ | — | — | — | CSV from the Passwords app |
| Orion | ✓ every profile | ✓ | ✓ | — | — | — | CSV |
| Any other Chromium or Firefox-based browser | Development builds only, when it keeps a normal profile in Application Support. In release builds the sandbox keeps Vane out of folders you haven't allowed, so use **Choose Profile Folder…** | ✓ | ✓ | ✓ | — | ✓ optional, when you name a supported Chromium browser | CSV |

Tabs come across with **Also bring open and pinned tabs as a Space**, on by default. The
Space is named after the browser, plus the profile name for any profile other than the
browser's main one (for example "Firefox (dev-edition-default)"). Only web
pages come across; `chrome://` and `about:` pages are skipped. Chromium tabs are read from
the profile's `Sessions` folder and Firefox-family tabs from `sessionstore.jsonlz4`, so quit
the browser first for its latest tabs. Importing again skips a Space whose name you already
have.

**Also copy cookies / sessions** is off by default. For Zen and other Firefox-based
browsers, Vane reads `cookies.sqlite` (plaintext, so no Keychain prompt). Cookies from
containers, private windows, first-party isolation and partitioned storage are skipped,
because a Vane profile has one cookie jar shared by its Spaces. Firefox keeps session
cookies only in memory, so only persistent cookies come across. To copy sessions without
importing the library again, turn off **History and bookmarks** and **Also bring … tabs**
on the review card. Existing Vane cookies are always kept; the import never overwrites one.

#### Arc replacements

Vane also reads the Spaces of the most Arc-like browsers (byearc.com's top Mac picks). Each
keeps its sidebar in its own files, read directly from its folder in
`~/Library/Application Support`:

| Browser | Engine | Spaces, pinned tabs and folders | Open tabs | Favourites | History | Bookmarks |
| --- | --- | --- | --- | --- | --- | --- |
| Cra | Chromium | ✓ | ✓ | ✓ | ✓ Chromium profile | ✓ Chromium profile |
| Magnetite | Chromium | ✓ | ✓ | ✓ | ✓ its own history file and Chromium profile | ✓ each Space's bookmarks, as folders |
| Search (and Office Browser, its old name) | WebKit | ✓ | ✓ | ✓ | ✓ | ✓ |
| Quo | WebKit | ✓ | ✓ | ✓ | ✓ | ✓ |
| Zigzag | WebKit | ✓ | ✓ | ✓ | ✓ | — has none of its own |
| Crest | Chromium + WebKit | ✓ | ✓ | ✓ | ✓ | ✓ Chromium profile |
| Yalqen | Electron | ✓ | ✓ | ✓ | ✓ | ✓ |
| Compass | Chromium | ✓ | ✓ | ✓ | ✓ Chromium profile | ✓ Chromium profile |
| woven (formerly ilo) | Chromium | ✓ pinned tabs only | — | ✓ | ✓ Chromium profile | ✓ Chromium profile |
| Circa | Chromium | ✓ | ✓ | ✓ | ✓ Chromium profile | ✓ Chromium profile |
| Bay | Chromium | ✓ | ✓ | ✓ | ✓ Chromium profile | ✓ Chromium profile |
| Airc | WebKit (Chromium optional) | ✓ | ✓ | ✓ | ✓ | — |

Colours come across where the browser stores a real colour; named palette colours (Zigzag,
Crest) don't. Split views come across as ordinary tabs and live folders are skipped. Private
Spaces (Bay) are never imported. Airc's history comes from its WebKit engine; pages visited with its optional
Chromium engine aren't imported. For a browser with several Chromium profiles, its own
history and bookmarks (Crest's per-Space history, Magnetite's per-Space bookmarks) are
added once, with its first profile, and skipped if the browser is still writing them.

Spaces keep their names, icons and colours where the browser stores them. Pinned rows land in
each Space's Pinned section with their folders, open tabs in Today, and favourite tiles in
Favourites. Browsers built on Chromium also bring the history and bookmarks from their
Chromium profile. Facet and Orbit have no public source, so their formats aren't known. Art
keeps its profiles as Electron partitions, which Vane doesn't read yet.

Other Chromium and Firefox forks are found by shape: a folder in Application Support with a
Chromium `Local State` and a profile holding both `History` and a `Sessions` folder, or a
Firefox-style `profiles.ini`. Apps that only embed a web view (VS Code, Slack, Notion) keep no
`Sessions` folder and aren't listed.
Release builds are sandboxed, so there the shape scan doesn't run; pick such a profile with
**Choose Profile Folder…** instead.

"CSV" means export passwords from that browser and use **Vane → Passwords → Import
Passwords…**. Vane reads the column names Chrome, Edge, Firefox, Safari, Bitwarden and
1Password write (`url`/`login_uri`, `username`, `password`). A Bitwarden login with several
URIs is saved once for each web site among them.

**Choose Profile Folder…** is in the import window and in the "nothing found" alert. Pick the
folder that holds `History` and `Bookmarks` (Chromium) or `places.sqlite` (Firefox family).
A Zen profile picked this way is recognised as Zen and brings its Spaces too.

Vane can't read another browser's data until you allow it, one browser at a time. It sees
which browsers are installed from their apps in /Applications and ~/Applications, without
opening their data, and lists each one it may not read yet with **Allow Access…**. That
opens the folder picker already showing the browser's data folder (for example
`~/Library/Application Support/Google/Chrome`); choose **Allow** to let Vane read it. Vane
accepts only that exact folder, never a wider one, and remembers the
choice, so later imports from that browser don't ask again. A browser Vane didn't find
installed is under **Allow Another Browser…**. Safari's data also needs Full
Disk Access. Vane then shows what it found before you confirm.
If macOS blocks a location, Vane says so rather than importing nothing. Importing again
adds no duplicate visits or bookmarks. Existing Vane passwords are kept, unless you choose
**Update Existing** for Arc.

When you copy cookies, macOS asks to read that browser's Safe Storage key, and Vane reads
only that one browser's key. Decrypted values are never logged or written to a file.
Existing cookies in Vane are kept. Copied cookies don't guarantee you stay signed in:
sites can tie sign-ins to the device or to storage Vane can't copy, and passkeys don't
transfer. Keep your old browser's data until you've checked the sites you use.

From Zen, Vane reads the Space layout from Zen's session file (`zen-sessions.jsonlz4`, or
`sessionstore.jsonlz4` on older Zen) and `places.sqlite`. A pinned tab comes across at the
page it was pinned to. Zen split views come across as ordinary tabs, one after the other,
and Essentials from every container land in one Favourites grid. A Space whose name
you already have in Vane is skipped, so importing again adds nothing twice. Quit Zen first
for the most recent layout. The welcome screen's import brings Zen's history and bookmarks;
use **Vane → Import History & Bookmarks…** for its Spaces and Essentials.

From Arc, **Import** leaves Spaces you already have by name as they are. **Update Existing**
replaces them with Arc's, moving their tabs to the Archive, and takes Arc's password where it
differs from yours.

Arc's export file lists only addresses, under each Space and folder. It doesn't say which tabs
were favourites, pinned or Today tabs, so they all come in pinned, and a tab shows its site's
name until you open it. A Space whose name the profile already has is skipped. If Arc's data is
still on this Mac, **Import from Arc…** brings much more.

From Arc, Air Traffic Control rules are added after your existing Vane rules. Rules for
Spaces you didn't import are skipped and listed. Arc's "open in a chosen Space" default has
no Vane equivalent, so your current link setting stays.

### Export files

Switch to the profile you want first; the save panel names it.

| Data | Command | Format |
| --- | --- | --- |
| Bookmarks | **Archive → Bookmarks → Export Bookmarks…** | Netscape bookmark HTML |
| History | **Archive → Export History (CSV)…** or **(JSON)…** | One row per visit |
| Passwords | **Vane → Passwords → Export Passwords…** | Plain-text CSV; type **EXPORT** to confirm |

A password export is unencrypted. Delete it when you're done. In history CSV, titles and
URLs that look like spreadsheet formulas start with an apostrophe; use JSON for exact text.
For Easels, see [Easel export](FEATURES.md#library-export-and-limits). For everything at
once, use a [backup](#backup-and-restore). There's also a
[command-line password import](DEVELOPMENT.md#command-line).

## Website data

Open **Settings → Profiles → Website Data** to see which sites have stored cookies or
other data in this profile. Search for a site, select what to remove, and choose **Clear
Selected Data…**. From a page, use **Site Controls → ⋯ → Clear Site Data…**.

Entries are grouped by domain, so one entry can include subdomains. Clearing cookies or
storage can sign you out or remove offline work. Close that site's tabs first, since an
open page can write its data back. History, bookmarks, passwords and site settings stay.
**Clear Browsing Data** removes data across sites; clearing all history also deletes local
recovery points so the history can't return in a restore.

## Backup and restore

Open **Settings → Advanced → Backup and Restore**.

**Export Backup…** saves one `.vanebackup` file with every regular profile, Space, saved
tab and session, bookmark, history, Space template, offline article, Easel, imported
filter list, the addresses of filter lists you subscribe to, and your settings, including
Reader preferences and Boosts. It's encrypted by default with a password you choose
(AES-256-GCM, key from PBKDF2-HMAC-SHA256 with 600,000 iterations). Vane can't recover a
lost password. **Export Without Password** is also offered. Backups are limited to 512 MB.
If you have locked folders, Vane asks you to unlock before exporting.

A backup does **not** contain:

- passwords and tokens from the Keychain
- cookies, website sign-ins and website storage
- downloaded files, the download list, captures saved to Media, and caches
- extension code and extension data

**Restore Backup…** shows the backup's date, profiles and item counts beside your current
ones before changing anything. **Restore and Restart** saves a recovery point, then
replaces your library; it doesn't merge. Only filter-list subscriptions are added to the
ones you have, and an extension stays off, or off on a site, if either side had it off. If a
restore is interrupted, Vane rolls back at the next launch. After a restore, Boost scripts
and custom CSS start turned off, and site permission answers, connected devices, certificate
exceptions, app-opening grants, HTTP exceptions and extension approvals ask again. The Touch
ID settings for passwords go back on, and agent control goes off. With iCloud sync, the
restored library also reaches your other devices, except Spaces and profiles deleted in
iCloud since the backup was made.

**Recovery points.** Vane saves one after launch and checks hourly, saving again only
when something changed. The last ten are kept by default (**Automatic local recovery**
changes the count or turns them off) in the data folder under `Recovery/Points`, unencrypted. Preview and restore them from the same section. Export a
backup to another disk to protect against losing this one.

**Settings → Advanced → Reset Vane → Erase Everything…** deletes every profile, its
website data, Vane's passwords and sign-in credentials in the Keychain, your settings and
the recovery points, then starts Vane over. Type **ERASE** to confirm. Downloaded files and
files you exported stay; captures saved to Media live in the data folder and are deleted.

If a profile change can't be saved, a notice appears with **Retry Save**, and Vane asks
before quitting with unsaved changes. **Data Folder** shows where the files are. See
[Crash recovery](CRASH-RECOVERY.md) for more.

## Folder locks

Right-click a sidebar folder and choose **Lock Folder**. Its tabs and nested folders hide,
and a page that was open inside is replaced by a blurred, frozen image until you unlock.

To unlock, click the folder and touch the sensor: Touch ID starts on its own. **More
unlock options…** lets you use your login password. To always use the macOS dialog, set
**Settings → Profiles → Privacy and Security → Locked Folders → Unlock folders using** to **System**. Folders
stay unlocked until you lock them again, quit Vane, or the Mac locks, sleeps or switches
users. **Remove Lock…** asks again.

Locked tabs stay out of Library, cloud AI naming and iCloud's open-tab sync. A lock
controls access inside Vane: it doesn't encrypt anything, and the folder's pages still
appear in History (<kbd>⌘Y</kbd>). Locking unloads pages, so save unfinished work first
([draft protection](DRAFT-PROTECTION.md#privacy-and-limits)).

## iCloud sync

iCloud sync is optional and available only in builds provisioned for it. Open
**Settings → iCloud**, review the categories, then turn on the main switch. The first sync
saves a local recovery point and merges the two libraries. Nothing is deleted, but where both
have a setting or a name for the same thing, iCloud's is used.

- **Off until you choose them:** history, passwords, AI API keys and extension sync data.
- **Always local:** private browsing, cookies and website sign-ins, website storage,
  ChatGPT sign-ins, GitHub sign-in, downloaded files, file and permission grants, and unsaved
  forms.
- **The iPhone app** syncs profiles, Spaces, favourites, pinned tabs, folders, bookmarks and
  open tabs. Each profile from your Mac has its own sign-ins there, which don't sync.
  History syncs only with its own **Include History** switch. A locked folder's
  pages stay out of open tabs and Handoff there too, and are behind the folder again when
  you come back to Vane from another app.
- **Other Macs** lists open tabs and recently closed pages from your other Macs, plus
  completed-download details (source URL, filename, size, date). Opening one makes a
  regular local tab.
- Passwords and AI keys sync through iCloud Keychain, separately from the rest, and your
  local copies stay. Turning those categories off can't recall items iCloud Keychain
  already carries.
- With history on, clearing history also clears the synced copy.
- If this Mac's Apple Account changes, sync pauses until you choose **Review Merge…**.
- Imported Boost scripts and extensions ask before running on this Mac. Extension sync
  data covers only what an extension puts in `storage.sync`, which may be sensitive.
- Changes from your own Macs apply as they arrive. Each Mac keeps its own switches;
  turning a category off keeps the copies you have. **Remove iCloud Data…** deletes the
  cloud copy.

See [iCloud provisioning](ICLOUD-PROVISIONING.md) for build requirements.

## What leaves your Mac

Vane has no account and no Vane server. Besides the sites you visit, the main
requests are below; the [privacy policy](../PRIVACY.md) describes them in more detail.

| Feature | Sent | Default |
| --- | --- | --- |
| App updates | Update checks to GitHub's release API; no browsing data | On |
| Search suggestions | What you type in the address bar, to the suggestion provider you choose | Off |
| Instant Links (<kbd>⇧Return</kbd>) | Your query to DuckDuckGo, then to your own search engine if no result is found | On; never in private windows |
| [AI features](INTEGRATIONS.md#ai-connections-and-feature-routing) with a cloud connection | Tab titles, hostnames and download names; for summaries and Ask on Page, page text, your question and your earlier ones about the page with their answers. Never from private windows. | AI off; Apple on-device unless you pick a cloud connection |
| [Filter subscriptions](INTEGRATIONS.md#content-blocking-and-filter-subscriptions) | A request for each list URL you add, without cookies; **Hide cookie banners** adds one, from GitHub Pages | Built-in list only |
| [Live Folders](INTEGRATIONS.md#live-folders) | GitHub folders: pull request or issue searches, and check status unless you turn it off, to GitHub with your token. Feed folders: a request for the feed's address, without cookies, at most every 15 minutes while a window shows the folder, plus one retry about a minute after a failed connection | Off until you create one |
| Chrome Web Store extensions | The extension ID to Google, without cookies, at install and in a daily update check | Only for store extensions you install |
| Link and favourite previews | Resting on a link with Shift held loads the linked page with your cookies; search results and shared links on supported sites need no Shift. Hovering a GitHub, Gmail or Calendar favourite loads its page with your cookies. A link preview sends only that site's own cookies (never SameSite=Strict ones), sends no forms or POSTs, and any other site it reaches loads signed out. Favourite previews also refresh in the background. Turn link previews off in **Settings → Max → Link Previews**, favourite previews in **Settings → General → Previews**. | On |
| Predictive loading | Resting on a link, selecting a history or bookmark row in the command bar, or typing an address it completes opens a connection to that site, without a page address or cookies. Never from private windows. | On (off in 0.3.0 and earlier) |
| Wi-Fi sign-in check | When a secure page fails to connect in a way a sign-in network can cause: an unencrypted request to `captive.apple.com`, without cookies or the page's address. Also in private windows | On |
| Fraudulent website warning | WebKit's check, done by Apple's system service, which may contact a safe browsing provider. Also in private windows | On |
| Speech recognition | Your speech, when a site you let use the microphone asks macOS to turn it into text; Apple does the work and may receive the audio. Also in private windows | Asks first |
| [Handoff](BROWSING.md#continue-on-another-device) | The address of the page in front, to your own nearby devices, by macOS. Never from private windows or locked folders | macOS's own Handoff switch |
| iCloud sync | The categories you choose | Off |
| [Translate Page](FEATURES.md#translate-page) | Nothing: translation runs on device | Offered for pages in other languages |

**Performance data** stays on your Mac. **Settings → Advanced → Performance →
Diagnostics** shows launch time, hangs and Space-switch times, kept in `performance.json`
(up to 500 samples per measure), plus Apple's metric and crash reports, kept in
`MetricKit/` (the last 30 of each). **Export…** writes an
anonymous file: timings, counts, the Vane version and day, and Apple reports with messages
and file paths removed. **Include Mac details in exports** (off) adds the Mac model, macOS
version, memory, core count and binary identifiers. **Clear** deletes it all.

HTTPS-Only mode and certificate warnings protect connections. A certificate exception
covers only the certificate you accepted. On a network with a Wi-Fi login page, Vane
allows http only until the portal lets you through; see
[Wi-Fi login pages](BROWSING.md#offline).

## Limits

- Website Data can't show per-site disk usage; WebKit doesn't report it.
- Clearing site data while the site is open can be undone by the page writing it back.
- Cookie import reads Chromium cookie schemas 23 and 24 with macOS `v10` encryption;
  other formats, and Safari cookies, are reported as unsupported.
- Bookmark imports flatten nested folders into one `Parent / Child` folder and skip empty
  folders. History CSV and JSON are export-only.
- iCloud sync between two Macs hasn't been verified; see
  [iCloud validation](ICLOUD-VALIDATION.md).
- Folder locks and Touch ID protect access inside Vane, not the files on disk.
- Evidence and deeper detail: [Password manager](PASSWORD-MANAGER.md),
  [Crash recovery](CRASH-RECOVERY.md), [Security audit](SECURITY-AUDIT.md).
