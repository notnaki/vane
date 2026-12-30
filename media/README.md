# Vane app imagery

The `vane-*-dark.png` files are full native window captures of Vane on macOS 27,
taken on 23 October 2026 from source revision `4ba0926`. They use disposable
`VANE_DATA_DIR` profiles with no personal browsing data or signed-in accounts.
The browser UI and the public websites are rendered by Vane itself:

| Capture | Website content |
| --- | --- |
| `vane-spaces-dark.png` | [Wikipedia: Architecture](https://en.wikipedia.org/wiki/Architecture) in the Explore Space, with Wikipedia, GitHub, and MDN favourites. |
| `vane-split-dark.png` | [Wikipedia: Architecture](https://en.wikipedia.org/wiki/Architecture) and [Industrial design](https://en.wikipedia.org/wiki/Industrial_design) side by side. |
| `vane-little-dark.png` | The [MDN Web Docs homepage](https://developer.mozilla.org/en-US/) in a native Little Vane window. |

These replace the former fictional Fieldnotes pages. Wikipedia and MDN retain
their own branding, content, and attribution; their appearance here illustrates
browsing in Vane and does not imply endorsement. Wikipedia text is available under
[CC BY-SA 4.0](https://en.wikipedia.org/wiki/Wikipedia:Text_of_the_Creative_Commons_Attribution-ShareAlike_4.0_International_License);
see the linked articles and individual image pages for full credits and terms.

All screenshots are actual PNG files. The native captures retain the transparent
rounded corners provided by macOS. They include the complete traffic lights and
toolbar controls, with no top crop, recording badge, cursor, or white corner matte.
Traffic lights retain their native inactive appearance. App and website pixels are
not redrawn or retouched. Historical audit screenshots are separate evidence and
have not been replaced.

Capture a demo window directly with `screencapture -x -o -l <window-id> -t png <output>`.
`-o` excludes the window shadow; PNG preserves its transparent outer corners.
Verify the window belongs to the isolated test process. A computer-control session
can put a macOS recording badge over the traffic lights: finish configuring the
profile, quit that test process, and relaunch it without attaching computer control
before capturing. Inspect every final capture for overlays and fully loaded content.
Keep the complete window when updating these assets. Website layouts scale each
capture proportionally and retain the full top controls. Little Vane is a separate
native window, composited above the Explore Space capture with CSS.

`display.html` provides a reusable, plain charcoal setting. Open it with `?view=spaces`,
`?view=split`, or `?view=little`; the default is Spaces. The 1280 × 720
`vane-display-*.png` exports are rendered from these layouts and can be used in
websites, slides, and other product displays. Regenerate all three exports when
updating the source captures, and bump the image query versions in `index.html`,
`features.html`, and `display.html` so returning visitors receive the new images.

The website uses brief transitions and disables them with Reduce Motion. No generated
or reconstructed app interface is used in these assets.


## Website captures — 25 November 2026

These replace the command bar, Split View and Library captures from 10 November,
so NASA's Mars page no longer repeats across the homepage and the selected Space
matches the site's iris palette. Same rules as below: full, unretouched 2560 × 1680
native window PNGs with transparent corners, dark appearance.

| Capture | Content |
| --- | --- |
| `vane-command-v2.png` | Vane's command bar searching "news" over [Wikipedia: Aurora](https://en.wikipedia.org/wiki/Aurora). |
| `vane-split-v2.png` | [Wikipedia: Aurora](https://en.wikipedia.org/wiki/Aurora) and the [Quanta Magazine](https://www.quantamagazine.org/) homepage side by side. |
| `vane-library-v2.png` | Native Library with three disposable demo Spaces: Explore (#453C8E), Reading (#26456B) and Studio (#4E3A5A), beside Quanta Magazine. |

Built from source revision `14bef08` with `./make-app.sh release`, run as a uniquely
named copy with a disposable `VANE_DATA_DIR` profile and no signed-in accounts; the
copy, its profile and its Launch Services registration were removed afterwards.
Wikipedia text is available under CC BY-SA 4.0. Quanta Magazine's lead illustration
is by Ada Zejun Shen for Quanta Magazine. Apple Newsroom, MDN and GitHub appear
only as tab titles or favourite icons. These sites retain their own branding and
content; their appearance does not imply endorsement.

## Current website captures — 10 November 2026

The five primary website pages use these actual native captures:

| Capture | Content |
| --- | --- |
| `vane-varied-spaces-v1.png` | NASA Science’s Mars page in a lilac Explore Space. |
| `vane-varied-split-v1.png` | NASA and a Creative Independent interview side by side. |
| `vane-varied-little-v1.png` | Figma’s homepage in a native Little Vane window. |
| `vane-command-v1.png` | Vane’s address/search bar over NASA’s Mars page. |
| `vane-library-v1.png` | Native Library with three disposable demo Spaces. |
| `vane-home-spaces-v3.png` | Apple’s MacBook Pro page with Apple, GitHub, and Linear favourites and a Figma pin. |

These full, unretouched PNGs were captured from installed Vane 0.1.0 build 612;
its exact source revision was not verified. Main windows are 2560 × 1680 and
Little Vane is 2000 × 1400. They preserve transparent native corners, complete
toolbar controls, and genuine active, resting colored-outline traffic lights.
The newer pages reference these native files directly without extra CSS corner
rounding. The older Wikipedia/MDN images and display exports remain historical
assets and are not referenced by the five primary website pages.

The homepage sidebar keeps the complete native window fixed. Selected controls
are magnified inside a rounded annotation using a second copy of the same
image; source pixels are unchanged. Spaces and Split View captures share native
window bounds, theme, sidebar width, and loaded NASA page; the page responds
naturally to the split layout.

Captures used isolated disposable profiles in uniquely identified app copies
with launchers enforcing `VANE_DATA_DIR`. Tracked processes were verified exited
and their disposable apps/profiles removed. NASA, The Creative Independent,
Figma, Apple, GitHub, and Linear retain their own branding and content. Their
appearance demonstrates ordinary browsing and does not imply endorsement.

The self-hosted Cormorant Garamond variable font comes from the Google Fonts
repository (`ofl/cormorantgaramond`). Its SIL Open Font License is preserved in
`../fonts/OFL.txt`.

The website headings use Averia Serif Libre (regular and italic, Latin subset)
from the Google Fonts repository (`ofl/averiaseriflibre`), self-hosted as
`../fonts/averia-serif-libre-latin.woff2` and
`../fonts/averia-serif-libre-italic-latin.woff2`. Its SIL Open Font License is in
`../fonts/Averia-OFL.txt`. Cormorant and Pinyon remain for `share-card.html`.


## Website identity

`../app-icon.png` is a byte-identical copy of the original blue glass catalogue
render at `AppIcons/Previews/Normal.png`, used as the website’s primary logo.
The installed app separately supports a user-selectable Dark finish; the website
does not infer a visitor’s app-icon preference.

The homepage Vane wordmark uses Pinyon Script from the Google Fonts repository
(`ofl/pinyonscript`), self-hosted in `../fonts/pinyon-script.ttf` with its SIL Open
Font License in `../fonts/Pinyon-OFL.txt`. It is lettering for the website, not
a replacement for the native app icon.

`sunlight.jpg` is an AI-generated decorative leaf-shadow image created on
10 November 2026. The homepage blends it into a dark lilac backdrop. It contains
no app UI; product windows remain unmodified native app captures.

## Homepage session video — 30 December 2026

`vane-session.mp4` is a 29-second, silent, looping recording of Vane
0.3.2-nightly.20261228.1, H.264, 1600 × 1050 at 60 fps. There is no WebM: Safari on
Macs without AV1 hardware (M1, M2) picks an AV1 file and then shows nothing.
It opens a page from the command bar, switches Spaces, drags a tab into Split
View, peeks at a link, and opens a link in Little Vane.

The footage is the app itself, recorded with ScreenCaptureKit from a separately
signed copy with its own bundle id and a disposable `VANE_DATA_DIR`: three demo
Spaces, public pages only, no accounts. Only that copy's windows are captured, so
no desktop, Dock or menu bar is in frame. Pointer, typing and scrolling are scripted.
The coloured backdrop, camera moves, captions and pointer are added afterwards, and
page loads are cut short. App and website pixels are otherwise unchanged.

The pages shown are [Quanta Magazine](https://www.quantamagazine.org/),
[NASA Earth Observatory](https://earthobservatory.nasa.gov/), [Linear](https://linear.app/),
[Typewolf](https://www.typewolf.com/), [The Public Domain Review](https://publicdomainreview.org/)
and [Wikipedia: Aurora](https://en.wikipedia.org/wiki/Aurora) (CC BY-SA 4.0). They keep their
own branding and content; their appearance does not imply endorsement.

`vane-session-poster.webp` is the first frame. Playback stays manual with Reduce Motion
or data saving on.

`vane-session-readme.avif` is the same loop for the README on `main`, because GitHub removes
`<video>`. It is 1080 px wide at 30 fps with a keyframe every 10 frames: Safari decodes
each AVIF frame from the last keyframe, so longer gaps play as a slideshow there. Keep it
under 5 MB for GitHub's image proxy.

## Delivery optimisation — 11 November 2026

The primary pages use proportional WebP derivatives of the native PNG captures
at 768, 1536, and 2304 pixels, selected through responsive `srcset` values.
The original PNGs remain preserved. Capture derivatives retain their native
Display P3 ICC profiles and alpha corners; no controls are redrawn or cropped.
The homepage magnifier uses the 1536-pixel source for legibility.

`sunlight.webp` compresses the decorative background. The small `app-icon-*.webp`
files are proportional derivatives of `../app-icon.png`, whose original bytes
remain unchanged. Cormorant and Pinyon are delivered as WOFF2 using the same
font data and existing SIL Open Font Licenses; original TTFs are preserved.

## Shared-link banner — 13 November 2026

`vane-share-20261113.png` is a 1200 × 630 PNG rendered from the editable
`share-card.html` source. It combines the website's Pinyon lettering and approved
dark material with the original Normal app icon and
`vane-varied-spaces-v1-1536.webp`, whose native capture is documented above.
The screenshot is displayed proportionally with its original window shape;
no native UI or website content is redrawn. Chromium rendered the HTML with
device scale 1 and the self-hosted fonts loaded. It is a share illustration,
not a new product capture or validation of an upcoming binary.

The 96px favicon and 180px Apple touch icon are proportional PNG derivatives
of `../app-icon.png`. Preview tags refer to the banner through an absolute
HTTPS URL and declare its PNG type, dimensions, and description.

## Guide captures — 29 December 2026

`media/guide/*.webp` show interface modes in the [guide](../docs.html). Each is a full,
unretouched native window capture (`screencapture -x -o -l<window-id>`) of an isolated copy
of Vane 0.3.2-nightly.20261228.1 with its own bundle id and a disposable `VANE_DATA_DIR`:
two demo Spaces, public pages only, no accounts, favicons fetched before capture. Resized to
1600 px wide (Little Vane 1400 px) and encoded with `cwebp -q 82`. The same files are in
`docs/images/` on `main`.

| Capture | Mode | Page |
| --- | --- | --- |
| `default-style.webp` | Default style | [Wikipedia: Aurora](https://en.wikipedia.org/wiki/Aurora) in the Explore Space |
| `streamlined.webp` | Streamlined style | Same page |
| `mac-style.webp` | Mac style | Same page |
| `toolbar.webp` | View → Show Toolbar | Same page |
| `no-border.webp` | Toolbar, no window border | Same page |
| `dark.webp` | Explore Space set to Dark | [MDN: CSS](https://developer.mozilla.org/en-US/docs/Web/CSS) |
| `little-vane.webp` | Little Vane | [Wikipedia: Aurora](https://en.wikipedia.org/wiki/Aurora) |
| `light.webp` | Light appearance, Favourites grid | Same page |
| `space-colour.webp` | Space themed green (`#2F6B55`) | Same page |
| `settings-search.webp` | Search engine settings page in a tab (Dark) | `vane://settings/search` |
