# The `vane` command-line tool

[Documentation index](README.md) · [Project README](../README.md)

`vane` lets an agent (or you) drive Vane from a terminal: list and open tabs, read a page
as an accessibility tree, click, type, fill forms, take screenshots and run command-bar
actions. It ships inside the app at `Vane.app/Contents/Helpers/vane`. Input reaches the
page as real, trusted events without moving your mouse or bringing Vane to the front.

## Turn it on

- **Your own Vane:** Settings → Advanced → Developer → **Allow agents to control Vane**.
  While it's off there is no socket at all.
- **A test copy:** a Vane started with `VANE_DATA_DIR=<empty folder>` always listens. It
  holds none of your data. Point `vane` at it with the same `VANE_DATA_DIR` or `--data-dir`.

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
vane browse screenshot -o page.png
vane run "Duplicate Tab"               # an allowed command-bar action; `vane commands` lists them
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
started, wait for its load (up to 10 s); otherwise wait until the page has gone 150 ms
without DOM changes (at most 1.5 s). When the action navigated, it prints
`navigated to <title> — <url>` and the new page's `snapshot -i`. A page that opens
`alert()`, `confirm()` or `prompt()` ends the wait with a note to answer it. Stop cancels
the wait. `--json` carries the same text plus `changes` (each `change` and `line`) or
`navigated`, `title` and `url`. `--no-snapshot` skips the wait and the diff and prints the
old short answer (`ok`, or the tab id for `open`).

`vane open URL` waits for the load too and prints the tab id, then the page's `snapshot -i`.

`fill @e1 ada @e2 secret …` fills each ref with its text in order and prints one
`changes:` block. With one selector, every word after it is the text, as before.

### Reading a page

`vane browse read` prints the page's main content as compact Markdown: the title, then
headings, paragraphs, lists, quotes, code, tables, and links as `[text](short url)`, with
no navigation, ads or footers. It uses Reader mode's extraction; a page Reader wouldn't
offer (under 140 words of article text) falls back to the text of `main`, `article` or the
body. Use `read` for articles and `snapshot -i` to act. `--max N` raises the 12 000
character cut.

### Short snapshots

Snapshot lines show a link as its path when it is on the page's own site and as host and
path otherwise, cut at 60 characters; `--urls` prints whole addresses. On a page with more
than 40 interactive elements, `snapshot -i` (and the snapshot an action or `open` prints)
lists only those on screen, with `… N more above` and `… N more below (scroll or --all)`
lines; `--all` lists every one. Refs are numbered in document order and stay stable
across snapshots of one document. A new document's refs carry on counting, so a ref from
an old page is always stale, never another element.

`vane` with no arguments prints every command. Page commands act on the front window's
active tab unless you pass `--tab tN`. Selectors are `@eN` (a ref from the last
snapshot or action output), CSS, `text=…`, `role=button[name="…"]` or `xpath=…`. A ref
stays the same across snapshots of an unchanged page and goes stale when the page
navigates; a stale ref is an error, never a click on something else. A command waits up to 5 s for a CSS, text or role selector's element to appear, so a chain of commands doesn't race the page. An unknown option is an error; text that
starts with `-` goes after `--` (`vane browse fill '#q' -- -5`).

Output is plain text by default and the whole reply as JSON with `--json`. Page text is
stripped of control characters, so a page can't write terminal escapes. Plain text and
error messages are cut at 12 000 characters (`--max N`); JSON is never cut. Exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable
or agent control off.

## Safety

The switch is off by default because an agent with it on can do in your pages what you
can: `vane browse eval` runs any script in the page and can read anything the page can,
including a password you or a password manager typed into a field, and cookies a script can
see. Turn it on only for agents you trust with your logged-in sites.

- Only processes running as you can connect: the socket is `0600` in a `0700` folder and
  Vane checks each peer's user id. At most 8 connections, 4 requests running at once on
  each, 1 MB per request line (the client refuses a bigger one before sending it; files
  for `upload` travel as base64, so keep an upload under about 750 KB), and a connection
  idle for 60 seconds is closed. A reply that can't be written within 5 seconds closes
  its connection.
- While an agent uses a page or a tab, Vane shows **Agent is controlling Vane · Stop**
  (**Agent is reading Vane** for requests that only read) at the top of that tab's
  window. Stop cancels every running request, closes every connection, turns the Settings
  switch off and shows **Agent control stopped** in the pill's place for a moment. A `VANE_DATA_DIR`
  copy, which has no switch, stays stopped until it is relaunched.
- The snapshot, `find`, `get`, `text`, `read` and the `changes:` an action prints never
  read a password field's value. That is no guard against `eval`, which can.
- There is no method to quit Vane, delete browsing data, read or fill saved passwords
  from Vane's password manager, change settings or install extensions. A backup restore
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
- Vane's own pages (Settings, passwords, extensions) and Easels can't be driven. Private
  windows aren't listed, and a command that names no tab never falls back to one.
- Page scripts run in a private content world, `vane-control`, which the page can't see.
  `vane browse eval --page-world` opts into the page's own world.

## How it works

Newline-delimited JSON over a Unix socket at `<data dir>/VaneControl.sock`: a request is
`{"id":1,"method":"tabs.list","params":{}}` and a reply is `{"id":1,"result":…}` or
`{"id":1,"error":{"code":"…","message":"…"}}`. `vane methods` lists the catalog and
`vane call METHOD -p key=value` sends any of it.

App Sandbox lets Vane create a socket only inside its own container. The installed app's
data folder is in there. A `VANE_DATA_DIR` copy keeps its socket in the container's
`tmp` folder and leaves a link to it at `<data dir>/VaneControl.sock`. The client looks
in `--data-dir`, then `$VANE_DATA_DIR`, then the app's container and an unsandboxed
build's `~/Library/Application Support/Vane`.

Clicks, hovers and keys are AppKit events handed straight to the tab's web view, the way
the extension debugger sends them, so the window doesn't need to be key. `select`,
`scroll`, `upload` and clearing a field with an empty `fill` set the page through script:
there's no native popup to drive. A click, hover or key needs the tab on screen
(`vane activate tN` first). While a page shows `alert()`, `confirm()` or `prompt()` it runs
no script, so answer it with `vane browse dialog accept|dismiss [TEXT]`.

The code is in [`Sources/VaneControl`](../Sources/VaneControl/) (server, methods, page
driver) and [`Sources/VaneCLI`](../Sources/VaneCLI/) (the client and SKILL.md). The end
to end check is `python3 scripts/check-browser-smoke.py --control`, which runs the app's
`controlcheck` in an isolated signed copy and drives a fixture page with the real client.
