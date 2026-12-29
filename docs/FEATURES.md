# Reading and customization

[Documentation index](README.md) · [Project README](../README.md)

Read, collect, and reshape pages. [Browsing](BROWSING.md) covers everyday navigation;
[integrations](INTEGRATIONS.md) covers extensions, blocking, and AI.

## Reader

Choose **View → Show Reader** (<kbd>⌥⌘R</kbd>) or Reader in Page Actions or Site Controls
to read an article without clutter. **Page Actions → Reading Preferences** sets text size,
serif type, line spacing, and column width. Your choices apply to every Reader view.
Exiting Reader puts the page back as you left it, except that embedded frames load again and
playing media is paused.

## Translate Page

Choose **View → Translate Page**, or Translate in Page Actions, Site Controls, or the
command bar, to translate the page in place into your preferred macOS language.
Translation runs on your Mac with Apple's Translation; page text never leaves it. If a
language isn't downloaded yet, macOS asks first. Form fields and code are left alone.
Text the page adds as you go, such as the next posts in a feed or a menu you open, is
translated too, until another tab in the window is. Choose **Show Original** to undo.

When a page loads in a language that isn't in your Mac's **Preferred Languages**, Vane
offers **Translate this page?** under the address bar: **Translate**, **Not now**, or **Never Translate This Site**. After you
translate, later pages on that site in the same tab translate automatically. To be
offered again on a site, turn on **Offer to Translate** in Site Controls. Private windows
don't make the offer.

## Ask on Page

Ask a question about the page you're reading. When <kbd>⌘F</kbd> finds no match for what
you typed, an **Ask** button replaces the arrows; click it or press <kbd>Return</kbd>. You
can also choose **Ask on Page** in the command bar. Ask follow-ups in the same field.
It's a Max feature: turn on **Settings → Max** to use it, and switch it off there with
**Ask on Page**. It uses Apple's on-device model by default; see
[Ask on Page](INTEGRATIONS.md#ask-on-page) for routes and privacy.

## Offline reading queue

Choose **Save for Offline** in Page Actions or the **View** menu to keep an article.
**Library → Reading Queue** holds saved copies from every profile. Search titles, links,
and article text, filter by **All**, **Unread**, or **Read**, and mark or remove items.
The queue shows how much storage it uses.

A saved copy opens in Reader with its capture date and an **Open Live Page** button.
Saving the same address again keeps the first copy; remove it and save again to refresh.

## Easels

Easels are freeform boards for notes, drawings, and captures. Create one with **File →
New Easel** (<kbd>⌥⌘E</kbd>), the sidebar's **+** menu, or the command bar. New boards are
pinned in the current Space. Find every board in **Library → Easels** or **Window → Show
Easels**. Closing a tab keeps its board.

**File → Capture Page to Easel** (<kbd>⇧⌘E</kbd>) adds the visible page, with its link, to
your most recent Easel.

### Tools and annotations

The toolbar has selection, rectangle, diamond, ellipse, arrow, line, drawing, text, and
image tools, in Excalidraw's order. The left panel sets colour, fill, stroke, sloppiness,
opacity, font, and alignment. The hand tool pans; the lock keeps a tool active.

- Drag to move, use the corner handles to resize, and double-click text or a shape to
  edit its label.
- Arrow keys nudge (<kbd>⇧</kbd> for ten points), <kbd>Return</kbd> edits text, and
  <kbd>⌘D</kbd> duplicates.
- Click an image's pencil, or choose **Annotate Image**, to draw on it. Double-click an
  image to edit its caption or crop it.
- Notes, links, and paste are in the **⋯** menu. Undo, redo, and zoom sit at the bottom
  left.

### Live web captures

Click a web capture's play button to turn it into a live, interactive view of the page.
Pause returns to the saved image. Up to four live views run at a time, and they stop when
you leave the board.

### Library, export, and limits

A board's **⋯** menu duplicates or deletes it and exports a PNG or an editable JSON file.
Import JSON from the bottom **⋯** menu in **Library → Easels**.

A board is 6,000 × 4,000 points and holds up to 256 items. PNG exports are at most 4,096
pixels on the long side. Easels are local; there is no sharing or collaboration.

## Page capture

Press <kbd>⇧⌘2</kbd>, choose **File → Capture a Portion of This Page**, or click Capture in
Site Controls. Click a highlighted element or drag a rectangle; <kbd>Return</kbd> captures
the visible page and <kbd>Esc</kbd> cancels. Choose **Full Page** (or **File → Capture
Full Page**) to include everything below the fold.

The menu beside the capture offers **Copy**, **Save…**, **Share…**, **Edit…**,
**Retake**, **Save to Library**, and sending to a new or existing Easel. **Edit** adds
crop, pen, arrows, rectangles, and text. Saved captures appear in **Library → Media**. No
screen-recording permission is needed.

## Site Boosts

Click **Boost** in Site Controls to restyle a site. The Boost panel floats over the page
(drag it to move) and previews as you go:

- **Colours.** A colour pad with light/dark, contrast, brightness, and saturation.
- **Type.** A font grid, **Size**, and **Case**.
- **Zap.** Click an element, then choose **Zap this** or **Zap all related elements** to
  hide it. <kbd>⌘Z</kbd> undoes; <kbd>Esc</kbd> finishes.
- **Code.** Custom CSS, which **Apply CSS** turns on or off, and JavaScript that runs on each
  page load once you turn on **Run JavaScript**.

Boosts are saved per profile and per site; subdomains have their own. Manage them in
**Library → Boosts**. To remove every Boost in a profile, use **Settings → Profiles →
Privacy and Security → Site Permissions → Reset Boosts…**.

## Space templates

Choose **Save Space as Template…** from the Space menu. To use one, choose **Space
Templates…** or **New Space → Use Template**, preview it, and create a Space. Templates
keep tab order, names, nested folders, split layouts, and the Space's look. You can
rename, update, or delete a template; Spaces already made from it don't change.

Templates save addresses and layout only, never cookies or passwords. Locked folders need
Touch ID or your password to save or use, and stay locked in the new Space.

## Appearance

**Toolbar.** **View → Show Toolbar** (<kbd>⇧⌘D</kbd>) shows the standard toolbar.
In **Settings → Appearance → Toolbar**, turn on **Toolbar enhancements** for the Space
switcher, pinned extensions, and expanded page actions. The Space switcher stays in the
toolbar when the sidebar is docked. **Edit address in the toolbar** controls where the
address editor opens. **Show Frequently Visited** adds Favourites and Frequently Visited
to the empty address editor, whether or not it opens inline. All three are off by default.

**Sidebar.** In **Settings → Appearance → Sidebar**, choose whether to show the tab
count next to the Space name or a moon on sleeping tabs.

**Themes.** Right-click a Space to edit its colours, gradient, grain, and light/dark
appearance.

| Default | Streamlined | Mac |
| --- | --- | --- |
| <img src="images/default-style.webp" alt="Vane's sidebar in the Default interface style"> | <img src="images/streamlined.webp" alt="The same window in the Streamlined style, with smaller sidebar text and tighter rows"> | <img src="images/mac-style.webp" alt="The same window in the Mac style, with Liquid Glass buttons and a Spaces dock"> |

**Interface style.** **Settings → Appearance → Interface style** offers **Default**,
**Streamlined**, and **Mac**. Streamlined uses smaller sidebar text and tighter spacing in
the sidebar and command bar. Mac gives the chrome a look closer to Safari's. The sidebar's
buttons and selected tab sit on Liquid Glass, the address field and favourites on a quieter
pale fill, with **+** beside the sidebar toggle (or beside the address field in a narrow
sidebar). The Spaces sit in a glass dock at the bottom with the current one in a lighter
bubble; the Library opens with ⇧⌘L or the Archive menu, and its button appears in the dock
only while something downloads. Rows are roomier, folders use Finder's folder, the command
bar and the sidebar's menus use the system's material and colours with your accent marking
the selected row, and with the window border hidden a hairline separates the page from the
sidebar. Switching styles updates open windows immediately.

**Glass floating surfaces.** This switch in **Settings → Appearance** puts Liquid Glass
behind menus, the command bar, the tab switcher, the Find bar and Ask panel, toasts, the
link and agent pills, and password and translation popups, and makes dialogs translucent. It
is off by default except in Mac style, where the tab switcher, Find bar, Ask panel, toasts,
and pills are always glass and the switch covers the rest. While it is on, **Transparency**
sets how much of the page shows through; in Mac style it changes only the popups and dialogs.

**Light and Dark.** At the top of **Settings → Appearance**, choose **System**, **Light**,
or **Dark** for every window. A Space set to Light or Dark keeps its own appearance.

**Colors.** **Settings → Appearance → Colors** sets the sidebar colour **Per Space** (each
Space's theme) or **Global** (one colour for every Space), plus accent, command bar, and
empty page colours. **Separate colors for Light and Dark** keeps a palette for each.

| Light | A Space with its own colour |
| --- | --- |
| <img src="images/light.webp" alt="Vane in Light appearance with Favourites, pinned tabs and Today tabs beside a Wikipedia page"> | <img src="images/space-colour.webp" alt="The same window in a Space themed green, so the whole sidebar takes its colour"> |

**Background.** **Solid** or **Glass** sets whether the desktop shows through the sidebar
and empty page; Glass has a **Transparency** slider. Glass is the default.

**Window border.** **Settings → Appearance → Window Border** shows or removes the margin
around pages in the main window, and sets its colour, opacity, and thickness. With **No
Border** and the sidebar hidden, the page reaches all four window edges.

| A Space set to Dark | Toolbar shown, no window border |
| --- | --- |
| <img src="images/dark.webp" alt="A Space with Dark appearance showing a dark MDN page"> | <img src="images/no-border.webp" alt="The page reaching the window edges with the toolbar strip above it"> |

**Website fonts.** **Settings → Appearance → Fonts** sets the default and monospace font
and size that pages use when they don't name their own.

**App icon.** In **Settings → Appearance → App Icon**, scroll horizontally and click an icon.
A ring marks the current choice. Options include Normal, Dark, Galaxy, Candy, Neon, Fluted Glass,
Fluted Glass Dark, Schoolbook, Luminous, Coal, Coal Violet, Night Violet, and Frost. The Dock and Finder update right away. Icon
maintenance is in [AppIcons](../AppIcons/README.md).

Shortcuts are covered in [shortcut settings](BROWSING.md#shortcuts-and-keyboard-navigation).

## Settings

Press <kbd>⌘,</kbd>. Click any card's header to expand it. **General** holds everyday
choices, **Previews**, Windows and Tabs, Media and Notifications, and **Updates**; **Max** holds
the AI features and asking from the address bar; **Appearance** holds Light and Dark, colours,
interface style, window border, background, fonts, the sidebar, the command bar, **UI Animations**, and app icons; **Advanced** groups
Performance, Developer (including [Allow agents to control Vane](CLI.md)), Backup and Restore, and Reset.

Passwords, privacy, website data, search engines, and extensions open in a browser tab
instead; see [Settings pages in a tab](BROWSING.md#settings-pages-in-a-tab).

## Animation and Battery Saver

**Settings → Appearance → UI Animations** sets the speed of each interface animation. Search
by name, reset one row, or **Reset All**. System Reduce Motion always wins.

**Settings → Advanced → Performance → Battery Saver** can be **Off**, **Automatic** (below
20% while unplugged), or **Always On**. When active, idle tabs sleep after five minutes,
link previews pause, and sidebar motion is reduced. Active, playing, private, and unsaved
tabs and the pinned tabs of the Space you are in stay awake, as do sites in **Keep these sites loaded**. A small lightning
popup shows when Battery Saver turns on or off.

Otherwise idle tabs sleep after 30 minutes, or after five while open pages use more than a
quarter of the Mac's memory. The same tabs stay awake, and so do favourites and tabs
predictive loading (below) sees you keep returning to.

```mermaid
flowchart LR
    T[Background tab goes idle] --> K{Active, playing, private, unsaved,<br/>a favourite or pinned in this Space,<br/>kept loaded, or often revisited?}
    K -->|yes| Awake[Stays loaded]
    K -->|no| Q{Battery Saver on,<br/>or pages over ¼ of memory?}
    Q -->|yes| S5[Sleeps after 5 min]
    Q -->|no| S30[Sleeps after 30 min]
```

**Settings → Advanced → Performance → Predictive loading (Experimental)** is on by
default. Vane learns which tabs and Spaces you keep returning to and gets them
ready before you click:

- Tabs you visit three or more times in eight hours (for at least five seconds each) stay loaded past the idle timeout, and
  so does the tab (and its split) a Space you keep switching to was left on. Swiping
  through a Space doesn't count as a visit.
- Resting on a link, selecting a history or bookmark row in the command bar, or typing an
  address it completes warms the connection to that site. Only the connection is opened:
  no page loads, and no request, cookie or path is sent. Only public HTTPS sites on the default port are warmed.

Private windows are never learned from and never warm connections. What it learns stays
in memory, is never saved or sent anywhere, and starts over at each launch. It pauses with
Battery Saver and while pages are over their memory budget.

Web pages animate at your display's full refresh rate, including ProMotion, unless Battery
Saver or Reduce Motion is on.

## Site web apps

**File → Add to Dock…** (also in the command bar) turns the current site into its own app in
`~/Applications`, with its own Dock icon, ⌘-Tab entry and one window with no tabs or sidebar.
It works like Safari's Add to Dock:

- The name and icon come from the site's web app manifest or touch icon. You can change the
  name before adding.
- The app starts signed in. Vane copies the site's cookies, and those of the sign-in site it
  uses (for example google.com for YouTube), when it first opens. After that the two logins
  are separate.
- Links to the site from other apps, and plain link clicks from other sites in Vane, open in
  the app. A link clicked in another profile stays in its tab: the app has the login of the
  profile it was added from. Links that leave the site go to your default browser, except to
  the page where the site signs in. On a page that is itself outside the site, as after the
  site moved, links to the rest of that page's site stay in the app too.
- A site that counts unread messages for its Dock icon, as it can in Chrome, shows the number
  there. It goes when you leave the site or quit the app. An app made by an earlier Vane needs
  **File → Update Dock Apps…** first.
- Right-click selected text and choose **Search in Vane** to search for it in Vane.
- The app has no notifications, extensions, password autofill or iCloud sync. To remove it,
  move it to the Trash.

Adding the same site again from the same profile replaces the app with a fresh one: it
starts signed in again, and the old copy's other data (site settings, camera and microphone
answers) is not kept.

An app keeps the version of Vane it was made with. When a newer Vane makes better ones, it says
so once, and **File → Update Dock Apps…** lists yours to replace with fresh copies, keeping
their names and icons. The same data is kept and lost as when you add the site again: a site
that keeps its sign-in elsewhere than in cookies, such as WhatsApp Web, asks you to sign in.

## Limits

- Reader and offline saves work on articles. Very short, paywalled, or embedded content
  isn't captured. The queue holds up to 1,000 articles per profile, 20 MB each; some
  images may be missing.
- Private windows can't save to the Reading Queue, create Easels, or save captures to
  Library. Little Vane windows can't create or open Easels either.
- Translation works one text block at a time (5,000 at a time, 20,000 per page) and skips iframes
  and shadow DOM.
- Full-page captures skip infinite-scroll content that hasn't loaded.
- Easel images over 8 MB, 16,000 pixels on a side, or 32 megapixels are refused.
- Boost changes may need redoing when a site changes its markup. CSS `@import` isn't
  supported, and shadow-root contents can't be zapped.
- Moving a Space to another profile leaves its Easels with the original profile.
