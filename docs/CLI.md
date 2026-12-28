# The `vane` command-line tool

[Documentation index](README.md) · [Project README](../README.md)

`vane` lets an agent (or you) drive Vane from a terminal: list and open tabs, read a page
as an accessibility tree, click, type, fill forms, take screenshots and run command-bar
actions. It ships inside the app at `Vane.app/Contents/Helpers/vane`. Input reaches the
page as real, trusted events without moving your mouse or bringing Vane to the front.

## Turn it on

- **Your own Vane:** Settings → Advanced → Developer → **Allow agents to control Vane**.
  While it's off there is no socket at all. Only this switch turns it on: the setting is kept
  with a mark in Vane's own keychain, so `defaults write` alone can't (an unsigned build can't turn it on).
- **A test copy:** a Vane started with `VANE_DATA_DIR=<empty folder>` always listens. It
  holds none of your data (pointed at a real Vane's data folder, or one inside or around it,
  it needs the switch too). Point `vane` at it with the same `VANE_DATA_DIR` or `--data-dir`.

Put it on your `PATH` and give your agent the skill:

```sh
/Applications/Vane.app/Contents/Helpers/vane install-cli          # links ~/.local/bin/vane
vane skills install --target claude-code                         # ~/.claude/skills/vane/SKILL.md
vane skills install --target codex                               # ~/.agents/skills/vane/SKILL.md
vane skills get                                                  # print it
```

`--project` installs the skill into the current folder instead of your home folder.

## Use it

```sh
vane tabs                              # t1  Title  https://…  [Space]  active
vane open https://example.com          # waits for the load; prints t4 and the snapshot -i
vane browse snapshot -i                # interactive elements, each with [ref=eN]
vane browse fill @e2 "ada@example.com" @e4 "secret"   # several fields in one call
vane browse click @e3                  # prints what changed, or the new page
vane browse press Enter
vane browse wait --text "Welcome"
vane browse read                       # the main content as Markdown
vane browse upload --el @e7 ~/report.pdf   # any size: the file is passed open, not copied into the request
vane browse screenshot -o page.png
vane run "Duplicate Tab"               # an allowed command-bar action; `vane commands` lists them
vane settings                          # the settings an agent may change, with their values
vane settings set batterySaver alwaysOn
```

Chain commands with `batch`: each quoted command runs in order over the same socket, and the
first failure stops the rest with that command's exit code. With no arguments it reads one
command per line from stdin (blank lines and `#` comments are skipped):

```sh
vane batch 'browse fill @e2 "ada@example.com"' 'browse press Enter' 'browse wait --text Welcome'
printf 'open https://example.com\nbrowse click @e3\n' | vane batch
```

A batch line is split like a shell would split it; inside double quotes a backslash only
escapes `"`, `\`, `$` and a backtick. Its own `--json` or `--max` applies to that line. A
batch that reads its lines from stdin can't also take `eval -` or `call --params -`; given
as arguments, one of its commands may read stdin once.

A step that ends with `=> name` keeps what it printed, trimmed, and later steps use it as
`$name` or `${name}`. The value is put in after the line is split, so one with spaces stays
one argument. Inside single quotes `$` stays as it is, as in a shell, and so does a `$`
that starts no name (`$(`, `$ `); an unknown variable stops the batch. A word with a
variable's value in it is always text, never an option, even if the value starts with `-`.
In the shell, quote
the whole step in single quotes so your shell leaves `$link` alone:

```sh
vane batch 'browse get attr "text=Download" href => link' 'browse fill @e4 "$link"'
```

When a step (or any page command) fails because its element isn't there, a ref is stale
or a wait timed out, the error names the step (`batch step 2 failed: no_element: …`) and
is followed by `the page now:` and the tab's `snapshot -i`, so the next attempt needs no
extra look. With `--json` the error object carries `snapshot` (and `step` in a batch).

A step that may not apply starts with `?`. If its element isn't there, its ref is stale or its
wait times out, the batch prints `skipped: …` and goes on; any other failure (a typo, Stop, a
question only the user can answer) still stops it. A missing element is still waited for, up to 5 s. A step's own `--tab` picks its tab, so
one batch can read one site and fill in another:

```sh
vane batch '?browse click "text=Accept all"' 'browse get attr @e3 href --tab en.wikipedia.org => u' \
  'browse fill #q "$u" --tab duckduckgo.com' 'browse press Enter --tab duckduckgo.com'
```

### Site data, requests and recordings

These act on the tab's own site only (`--tab` picks another tab, as for any page command):

```sh
vane browse cookies                    # name=value  domain/path  expires  flags
vane browse cookies set theme dark     # for the tab's host, path /
vane browse cookies clear [NAME]
vane browse storage local              # every key; `storage session get KEY` for one
vane browse storage local set KEY VALUE | clear [KEY]
vane browse network start              # from now on (raises the page's 250-entry buffer)
vane browse click @e4
vane browse wait --idle                # loaded, and no request finished for 500 ms
vane browse network --filter '*api*'   # ms  bytes  type  url
vane browse record start [--fps 10]    # up to 15; the pill stays up while it records
vane browse record stop -o demo.mov    # at most 10 minutes; Stop or closing the tab drops it
```

An HttpOnly cookie is listed with its value hidden, and `set` and `clear` leave it alone:
page script can't read or change it either. A parent domain's cookie counts only when it
was set for subdomains too, as the page would get it. `clear` with no name clears all; an
empty name or key is refused, so `clear "$KEY"` with `KEY` unset can't wipe the site. `record stop` writes the video straight into
the file the client opens and passes, as `upload` passes files the other way, so a long
recording never travels as text. Up to 15 fps (10 by default), about 15 MB a minute.
`network` reads the page's resource timing, so it lists requests once they finish, without
their status (WebKit doesn't report it there), and only the current page's: a navigation
starts the list again; `wait --idle` can't see a request still running. `wait` gives up after
10 s, or `--timeout` (at most 600), and at once when it can never succeed: the tab closed, the
ref is stale, or the selector or script can't be read.

### Events and hooks

```sh
vane events                            # every event, one per line: event  tab  url
vane events page.load --json           # one JSON object per line
vane on tab.opened,page.load -- ./notify.sh   # runs once per event, the event's JSON on stdin
vane hooks install log tab.navigated -- tee -a ~/vane.log
vane hooks list | uninstall NAME
vane hooks run                         # runs every installed hook, waiting while Vane isn't open
```

Events: `tab.opened`, `tab.closed`, `tab.navigated`, `tab.activated`, `space.changed`,
`download.finished` and `page.load`. Each carries `seq`, `time`, and the tab's `tab`, `url`,
`title` and `window` (`space.changed`: `window` and `space`; `download.finished`: `name`).
`events`, `on` and `hooks run` keep running and wait out a relaunch of Vane; when they can't
vouch for what happened meanwhile they say `some events were missed` on stderr. A program runs
with `VANE_EVENT` set, one event at a time. Vane's sandbox can't start your programs, so hooks
live in `~/.config/vane/hooks.json` and the client runs them: start `vane hooks run` yourself,
or from a LaunchAgent (it waits for Vane to open). Vane notices changes by comparing its tabs 4 times a second while
someone listens, so a page that loads in under 250 ms shows `tab.navigated` without
`page.load`.

### Scripts

`vane script FILE.js` (or `-` for stdin) runs JavaScript in the client, with a `vane`
object whose calls are ordinary commands, each answered before the next line runs:

```js
const page = vane.goto('https://example.com');       // browse open
vane.fill('#q', 'vane browser');
vane.press('Enter');
const links = vane.eval(`[...document.links].slice(0, 5).map(a => a.href)`);
for (const link of links) console.log(link);
vane.screenshot({o: 'page.png', tab: 't3'});          // a last object gives options
return vane.title();                                  // printed when the script ends
```

Every page command is `vane.NAME(…)`; `vane.open`, `vane.tabs`, `vane.move` and the other
app commands are there too (`vane.command("Duplicate Tab")` is `vane run`). `vane.run(…words)`
runs any command, `vane.call(method, params)` any method, and `vane.sleep(ms)` waits. A
failing call throws, so `try`/`catch` handles a cookie banner that isn't there. A script
gets the outer `--tab`, `--data-dir` and `--max`. It can do nothing a command couldn't: every
call is one request over the socket.

### What actions print

Every action (`click`, including `--double`, `hover`, `fill`, `type`, `press`,
`select`, `check`, `uncheck`, `scroll`, `upload`, `dialog`, `back`, `forward`, `reload`,
`browse open`) waits for the page to settle, then prints what changed among its
interactive elements, so an agent rarely needs a `wait` or `snapshot` after it:

```
changes:
~ textbox "Email" value="ada@example.com" [ref=e5]
+ - button "Save" [ref=e9]
- link "Old" [ref=e3]
```

`+` is added, `~` changed and `-` removed, against a snapshot Vane takes just before the
action. Nothing changed prints `ok (no changes)`. Settling means: when a navigation
started, wait for its load (up to 10 s; if the new page still hasn't come, it says so); otherwise wait until the page has gone 150 ms
without DOM changes (at most 1.5 s). When the action navigated, it prints
`navigated to <title> — <url>` and the new page's `snapshot -i`. When the url changed
without a new document (a single-page app's route), or more than 40 elements changed, it
prints `<title> — <url>` and the trimmed snapshot instead of a long diff. `scroll` always
prints its new position and what is now on screen. An action's own answer (`select`'s
values, `scroll`'s position, `upload`'s file names) comes on the first line.
A page that closes itself, as a sign-in's pop-up does, ends the wait with `the tab closed`.

Something only you can answer ends the wait with a note: a page's `alert()`, `confirm()`
or `prompt()` (answer it with `dialog`), or `waiting on you: …` for a camera, microphone,
location or notification question, a sign-in or certificate sheet, or a file chooser that
tab opened for you. Only that tab's own questions count: a sheet another tab put on the
window doesn't. The agent can't answer those; you do. Further lines report a tab that
opened meanwhile (`opened t5`; later commands without `--tab` go to it if it came to the
front), a download the
tab started (`download started: NAME`, or `downloaded NAME`; one with no page behind it
only as `download started: NAME`, since the action may not have caused it) and a file
chooser it opened (below). Stop cancels the wait. `--json` carries the same text plus
`changes` (each `change` and `line`) or `navigated`, `title` and `url`, and `notes`.
`--no-snapshot` skips the wait and the diff and prints the old short answer.

`vane open URL` waits for the load too and prints the tab id, then the page's `snapshot -i`.
A tab already showing that url, in the profile the new tab would open in (the `--space`'s,
else the front window's), is reused (and brought forward unless `--background`);
`--new` always opens another. With `--space` and `--background` the window stays in the Space
it shows, and `vane close` closes the page there too. `--json` always answers `tab` and `text`, with `title` and
`url` once the page answered. The address of a file downloads it, as in a browser: the tab closes,
and `open` says so and names the download.

### Native UI never strands an agent

While an agent acts in a tab (a request that acts is running there, or ended under 2 s
ago), the native UI that would wait for a person doesn't open there. Reading a tab, acting
in another one, or the agent's thinking between commands doesn't count, so a chooser or
picker you open yourself works as always:

- **File choosers.** A click that opens a page's file chooser shows no open panel; the
  action prints `file chooser opened for button [ref=e7] (multiple: no): answer with
  vane browse upload FILE… or vane browse upload --cancel`. `upload FILE…` answers it,
  `upload --cancel` cancels it. `upload --el SEL FILE…` opens a file input's chooser and
  answers it in one step; without `--el` every word is a file. More files than a
  chooser takes are refused before anything is copied. The client opens each file and passes it to Vane open over the
  socket, so the sandboxed app reads exactly those files and nothing else, at any size;
  Vane copies them, streamed, into its own temporary folder and the page reads the copies
  from disk. Only when a page won't open a chooser do files under 5 MB go in through
  script instead. Vane refuses an upload that would leave less than 1 GB free, and copies
  no more than a file's size when it was passed, so a growing file can't fill the disk. A
  tab's copies are deleted when the tab closes, or at the next launch. A chooser the agent
  leaves unanswered is cancelled once it has been idle for 20 s, or at Stop; no panel opens later.
  `showOpenFilePicker()` and the other File System Access pickers are cancelled instead
  (the page gets an AbortError) and the action says so.
- **Context menus.** `click --right` sends the page its `contextmenu` event but Vane's
  native menu doesn't open; your own next right click opens one as usual.
- **`<select>` menus.** A plain `click` on a drop-down `<select>` focuses it and prints its
  options; pick with `vane browse select SEL VALUE…`. A list box (`multiple`, or `size`
  over 1) has no menu and is clicked like anything else.
- Permission questions, sign-in sheets and the like still open, for you, and the action
  says `waiting on you: …`. So does the print panel a page opens with `print()`, in a tab on
  screen; in any other tab nothing opens.
- **Unsaved changes.** Leaving a page on screen that says it has some (`beforeunload`) shows
  Vane's **Leave this page?**, which `dialog accept` or `dismiss` answers like a `confirm()`.
  A page in any other tab goes without being asked, and so does one you close with
  `vane close` or move with `vane move`.

`fill @e1 ada '#email' secret …` fills each ref or selector with its text in order and
prints one `changes:` block. The words are pairs when a later one is plainly a selector (`@e3`,
`#id`, `.class`, `input.user`, `[name=q]`, `text=…`, `role=…`, `xpath=…`), and words that don't fit
pairs are then refused. Otherwise every word after the first is the text. Put text with spaces,
or with a `#tag`, in quotes.

Selectors also find elements inside open web components (shadow DOM), as snapshots do; plain CSS
looks there only when the page itself has no match. `get text SEL`, `get url` and `get title` are
other spellings of `text SEL`, `url` and `title`.

Date, time, colour and range inputs take their value whole, as the page stores it
(`2026-12-31`, `09:30`, `#ff8800`); one that doesn't fit is an error and changes nothing.
`fill` and `type` refuse a disabled or read-only field, and an element that takes no text (a label).

`press` takes a DOM key name (`Enter`, `ArrowDown`, `Slash`) or the character a US keyboard
types (`/`, `?`, `+`), after any modifiers (`Control++`). `Meta+a`, `Meta+z` and
`Meta+Shift+z` do what the Edit menu does, unless the page handles the key itself. Copy, Cut
and Paste don't: agents never touch your clipboard this way. `check` and `uncheck` read the box again and fail if it didn't change.

### Reading a page

`vane browse read` prints the page's main content as compact Markdown: the title, then
headings, paragraphs, lists, quotes, code, tables, and links as `[text](short url)`, with
no navigation, ads or footers. It uses Reader mode's extraction; a page Reader wouldn't
offer (under 140 words of article text) falls back to the text of `main`, `article` or the
body. Use `read` for articles and `snapshot -i` to act. `--max N` raises the 12 000
character cut and `--urls` prints whole link addresses. Page text that would read as
Markdown structure is escaped: a line starting with `#`, `-`, `>`, `+`, `*`, `_`, `=` or
`1.`, a `|` in a table cell and a `]` in link text get a backslash, parentheses in a link's
address are percent-encoded, a heading stays on one line, and code fences are longer than
any run of backticks inside them. `read` gives up on Reader's extraction after 5 s and falls back
to the text, and refuses while a page dialog or a question for you is showing.

### Short snapshots

Snapshot lines show a link as its path when it is on the page's own site and as host and
path otherwise, cut at 60 characters; `--urls` prints whole addresses. A link's address is
never printed with spaces, quotes or brackets in it (they are percent-encoded), so it can't
forge a `[ref=eN]`; a `javascript:` link shows no address and a `data:` one only `data:…`.
On a page with more
than 40 interactive elements, `snapshot -i` (and the snapshot an action or `open` prints)
lists only those on screen, with `… N more above` and `… N more below (scroll or --all)`
lines; `--all` lists every one. Refs are numbered in document order and stay stable
across snapshots of one document. A new document's refs carry on counting, so a ref from
an old page is always stale, never another element.

Tabs can be organised without the sidebar. `vane move t3 --pin`, `--unpin`, `--space Work`
or `--folder Research` moves a tab. `vane close` on a pinned or favourite tab does what its × does: the page goes, the row
stays, and it says so. A pinned tab whose page
is already unloaded, at its own address, is unpinned. A folder is found by name (case ignored) among the pinned
folders of the tab's window and current Space. `vane folder new Research t1 t2` makes a pinned
folder in the front window's Space (or the tabs' window and Space) and moves the tabs into it.
`vane folder new Blog --feed https://example.com` makes a [live folder](INTEGRATIONS.md#live-folders),
which fills itself, in the front window's Space: from a feed, or a page that has one. `--prs FILTER`
and `--issues FILTER` follow GitHub instead, where FILTER is `involved`, `review-requested` (pull
requests only), `assigned`, `created`, `mentioned` or `on-my-repos`. They need the profile to be
signed in to GitHub already: `vane` never starts a sign-in, it refuses. A repository or an age
limit is set afterwards with Edit Live Folder in the sidebar.
`vane space new Work` makes a Space in the front window's profile and doesn't switch to it.
`vane tabs` shows a tab's folder after its Space (`[Personal/Research]`).

`vane` with no arguments prints every command. Page commands act on the front window's
active tab unless you pass `--tab`: a tab id (`t3`) or a site. A command that acts takes
only a tab whose host is that site or a subdomain of it, ignoring `www.` (`--tab
github.com` matches `github.com` and `gist.github.com`, never `github.com.evil.example`),
and refuses with `ambiguous_tab`, listing them, when more than one tab matches: pass the
id then. A command that only reads also takes text anywhere in a tab's host, then its
title, ignoring case (`--tab github`); among several the active one wins, then the one used
most recently, and the tab it read is named on stderr (`(--tab github is t3 github.com)`,
or `tab` in `--json`). When none matches, the error lists a few tabs. `close` and `move`
take only tab ids; `activate` takes a tab id, then a Space's name, then a site. It waits for
the page of a tab that was asleep. Selectors are `@eN` (a ref from the last
snapshot or action output), CSS, `text=…`, `role=button[name="…"]` or `xpath=…`. A ref
stays the same across snapshots of an unchanged page and goes stale when the page
navigates; a stale ref is an error, never a click on something else. What is inside an iframe is in none of these: snapshots, `find` and selectors see the page itself. A command waits up to 5 s for a CSS, text or role selector's element to appear, so a chain of commands doesn't race the page. An unknown option, or an option or word a command doesn't take, is an error; text that
starts with `-` goes after `--` (`vane browse fill '#q' -- -5`).

Output is plain text by default and the whole reply as JSON with `--json`. `get`, `storage … get KEY`
and `eval` print `null` when there is nothing there. Page text is
stripped of control characters, so a page can't write terminal escapes. Plain text and
error messages are cut at 12 000 characters (`--max N`); JSON is never cut. Exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable
or agent control off.

## Safety

The switch is off by default because an agent with it on can do in your pages what you
can: `vane browse eval` runs any script in the page and can read anything the page can,
including a password you or a password manager typed into a field, and cookies a script can
see. Turn it on only for agents you trust with your logged-in sites.

- Only processes running as you can connect: the socket is `0600` in a `0700` folder and
  Vane checks each peer's user id. At most 8 connections (one more is told `busy`), 4 requests running at once on
  each, 1 MB per request line (the client refuses a bigger one before sending it; `upload`
  files travel as open file descriptors beside the line, at most 16 a request, so they
  have no size cap; a connection that sends more, before or with a line, is closed with all of them), and a connection idle for 60 seconds is closed. A reply that can't be written within 5 seconds closes
  its connection.
- While an agent uses a page or a tab, Vane shows what it is doing and a **Stop** button at
  the top of that tab's window: **Clicking “Place order”**, **Typing into “Email”**, and
  between steps **Agent is controlling Vane** (**Agent is reading Vane** if it has only
  read). What it types is never shown. On the page, a pointer moves to each element it
  clicks, hovers over, fills or picks from, scrolled into view, and outlines it. A click
  waits a quarter of a second for it to land. Vane draws these over the page, so the site
  can't see them and they aren't in `screenshot` or `record`. Stop cancels every running request, closes every connection, turns the Settings
  switch off and shows **Agent control stopped** in the pill's place for a moment. A `VANE_DATA_DIR`
  copy, which has no switch, stays stopped until it is relaunched.
- The snapshot, `find`, `get`, `text`, `read` and the `changes:` an action prints never
  read a password field's value. That is no guard against `eval`, which can.
- Tabs in a locked folder, and the folder itself, don't exist for `vane` until you unlock it,
  just as for extensions.
- `cookies`, `storage` and `network` reach only the tab's own site. HttpOnly cookies, which
  usually hold a sign-in, are never read, set or cleared.
- The pill shows **Agent is reading Vane** whenever `events` hands an agent something, and for
  the whole of a `record`. Stop, or turning the switch off, ends every recording and listener
  and forgets every event seen so far. Events about a tab in a folder locked since are never handed out.
- There is no method to quit Vane, delete browsing data (beyond one tab's site's cookies and
  storage, with `cookies clear` and `storage clear`), read or fill saved passwords
  from Vane's password manager or install extensions. `vane settings set` changes only the
  settings `vane settings` lists (Battery Saver, the search engine, sounds, haptics, tab
  previews, warn before quitting and the Max helpers), never one about privacy, security,
  accounts, sync, data, extensions or agent control. Most of these sync through iCloud like
  any change you make, so they reach your other Macs too. A backup restore
  never turns the switch on.
- `vane run` takes only these command-bar rows: New Tab, Reopen Closed Tab, Reload, Reload
  Ignoring Cache, Back, Forward, Find, Zoom In, Zoom Out, Actual Size, Reader Mode,
  Mute/Unmute Tab, Pause All Media, Pin/Unpin Tab, Favourite/Unfavourite Tab, Add Split,
  Remove Split, Next Pane, Toggle Sidebar, Show/Hide Toolbar, Next Space, Previous Space,
  Move Tab to *Space*, Show Library, View Archive, View History, Show Downloads, Duplicate
  Tab and New Folder (`ControlMethods.runnableCommands`). Nothing that writes the
  clipboard, opens a private window, closes, clears or archives tabs, turns on developer
  mode or the Web Inspector, or changes settings. It refuses while a private window is in
  front.
- Vane's own pages (Settings, passwords, extensions) and Easels can't be driven, and only
  http and https pages are: not an extension's own pages, file: or data:. That is checked
  again before every script, picture and click, so a command stops if the tab leaves the
  web on the way, and `back`/`forward` refuse a history entry that isn't a web page. Private
  windows aren't listed, and a command that names no tab never falls back to one.
- Page scripts run in a private content world, `vane-control`, which the page can't see.
  `vane browse eval --page-world` opts into the page's own world.

## How it works

Newline-delimited JSON over a Unix socket at `<data dir>/VaneControl.sock`: a request is
`{"id":1,"method":"tabs.list","params":{}}` and a reply is `{"id":1,"result":…}` or
`{"id":1,"error":{"code":"…","message":"…"}}`; a reply to a request whose `tab` named a
site also carries `"tab":"t3 github.com"`. `vane methods` lists the catalog and
`vane call METHOD -p key=value` sends any of it. `upload` sends its files' descriptors with
the line's first bytes (`sendmsg` with `SCM_RIGHTS`), and `params.files[i].fd` says which
index is which file.

App Sandbox lets Vane create a socket only inside its own container. The installed app's
data folder is in there. A `VANE_DATA_DIR` copy keeps its socket in the container's
`tmp` folder and leaves a link to it at `<data dir>/VaneControl.sock`. The client looks
in `--data-dir`, then `$VANE_DATA_DIR`, then the app's container and an unsandboxed
build's `~/Library/Application Support/Vane`.

Clicks, hovers and keys are AppKit events handed straight to the tab's web view, the way
the extension debugger sends them, so the window doesn't need to be key. `select`,
`scroll`, `fill` on a date, time, colour or range input, clearing a field with an empty
`fill`, and `check` on a box hidden under its styling set the page through script: there's
no native popup to drive, or nothing a click could hit. A click, hover or key needs the tab on screen
(`vane activate tN` first). While a page shows `alert()`, `confirm()` or `prompt()` it runs
no script and WebKit draws no picture, so `screenshot` and `pdf` are refused too: answer it
with `vane browse dialog accept|dismiss [TEXT]`.

The code is in [`Sources/VaneControl`](../Sources/VaneControl/) (server, methods, page
driver) and [`Sources/VaneCLI`](../Sources/VaneCLI/) (the client and SKILL.md). The end
to end check is `python3 scripts/check-browser-smoke.py --control`, which runs the app's
`controlcheck` in an isolated signed copy and drives a fixture page with the real client.
