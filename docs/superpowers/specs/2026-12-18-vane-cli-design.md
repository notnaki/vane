# `vane` CLI: drive Vane from the shell

Goal: one agent can drive Vane from a terminal, as Ardia's `ardia` CLI drives Ardia, without
XCTest runs, extra agents, real mouse input or stealing focus. The user chose full Ardia
parity (option D), delivered in two PRs.

## Who uses it

- **Agents doing web tasks in the user's own Vane.** Off until the user turns on
  Settings → Advanced → Developer → "Allow agents to control Vane".
- **Agents checking Vane changes against an isolated copy** (`VANE_DATA_DIR=<empty folder>`).
  A copy with its own data directory always listens: it holds nothing of the user's.

## Transport

- The app listens on a Unix socket at `<Store.directory>/VaneControl.sock`. The socket is
  mode 0600 and its folder is 0700. A peer whose uid (`getpeereid`) differs from ours is
  refused. The server allows at most 8 connections, 4 requests running at once per
  connection (more are answered `busy`), a 1 MB line limit (a longer line closes the
  connection; the client refuses one before sending it) and a 60 s idle timeout (a request
  still being answered is not idle). A reply gets 5 s in all to be written, or its
  connection closes, so a client that stops reading can't hold the queue every connection
  shares. Descriptors are closed in their dispatch sources' cancel handlers.
- *As built:* App Sandbox lets Vane bind a Unix socket only inside its own container
  (measured: `bind` in `~/Downloads` and `/tmp` fails with EPERM). The installed app's
  `Store.directory` is in the container, so it binds there. A `VANE_DATA_DIR` copy binds
  `<container>/Data/tmp/VaneControl-<pid>.sock` and leaves a symlink at
  `<data dir>/VaneControl.sock`, which `connect` follows. `sun_path` holds 104 bytes and the
  container path is longer, so both sides bind/connect by name after a `chdir` into the
  folder (`bindat`/`connectat` are private API). An unsandboxed shell can connect into the
  container (measured); no TCC prompt appeared for this agent's shell.
- Protocol: newline-delimited JSON. A request is `{"id":N,"method":"tabs.list","params":{…}}`
  and a reply is `{"id":N,"result":…}` or `{"id":N,"error":{"code":"…","message":"…"}}`.
  Events are pushed as `{"event":"tab.opened","data":{…}}` after `events.subscribe`.
- With the switch off in the user's real data directory, there is no socket file at all.
  Turning the switch on starts the listener; turning it off closes it and removes the file.
- No DevTools protocol (WebKit has none). Page work runs in a private content world,
  `WKContentWorld.world(name: "vane-control")`, so pages cannot see or tamper with it.
  Clicks, hovers, keys and typing are native `NSEvent`s handed straight to the tab's
  `WKWebView` (`mouseDown`/`keyDown`/`insertText`, as the extension debugger does), so the
  page sees them as trusted. Verified by `controlcheck` with the window not key and Vane not
  active. Keys are marked synthesized, so a key the page ignores never reaches Vane's own
  shortcuts. `select`, `scroll` and an empty `fill` set the page through script
  (there is no native popup to drive). Each native action waits up to 1 s for the page to
  see the event, so the next command reads the result.

## The `vane` client

- A small Foundation-only executable (`Sources/VaneCLI`, no `vane` module import), so it
  starts instantly. It ships at `Vane.app/Contents/Helpers/vane`.
  `vane install-cli` links it to `~/.local/bin/vane`.
- Finds the socket in this order: `--data-dir DIR`, then `$VANE_DATA_DIR`, then the default
  `Store.directory`. The client duplicates that path logic and does not import it.
- Output is human text by default and a single JSON object with `--json`. Page text is
  stripped of control characters so a page cannot write terminal escapes. Text output and
  error messages are capped at 12 000 characters, with `--max N` to raise the cap; JSON is
  never cut, so it stays valid.
- Exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable or switched off (the
  message says which).
- *As built:* every string the client prints (results, `--json`, errors) goes through the
  control-character filter. Unknown options are errors; text starting with `-` goes after `--`.
- *As built:* `upload` files are opened by the client and passed open with the request
  (`sendmsg`, `SCM_RIGHTS`; `params.files[i].fd` names the index), at most 16. Vane copies
  each, at most its size when passed and only if 1 GB stays free, into `tmp/VaneControlUploads/<pid>/<uuid>/<name>` and the page gets
  the copies, read from disk by WebKit, so there is no size cap and no base64. A tab's copies
  go when the tab closes (`ControlHooks.tabClosed` from `Tab.tearDown`, with a sweep on each
  request as a backstop; a folder swept mid-copy is not made again), and a launch removes those of ended
  processes. `screenshot`/`pdf` come back as base64 that the client writes. The sandboxed
  app never opens an agent-supplied path, and the socket can't be used to make it.

## Commands

### PR 1: core

App:
- `vane tabs [--space S] [--json]` lists id `tN`, title, url, Space, pinned/favourite, active.
  `tN` is numbered per launch; windows are `wN`; Spaces are named by name or UUID. Private
  windows are not listed, and a request that names no window or tab uses the front
  non-private window (`ControlMethods.front()`), never a private one.
- `vane windows`, `vane spaces`
- `vane open URL [--space S] [--background]` and `vane close TAB`. *As built:* `open` waits
  for the load and prints the tab id and the page's `snapshot -i` (`--no-snapshot`: the id
  at once).
- `vane activate TAB|SPACE`, `vane move TAB --space S|--pin|--unpin`
- `vane commands` lists palette commands; `vane run "Command name"` runs one. *As built:*
  only an allowlist (`ControlMethods.runnableCommands`, listed in docs/CLI.md): navigation,
  tab and Space switching, sidebar, toolbar and panel toggles, pin/favourite, splits,
  Duplicate Tab, New Folder and Move Tab to *Space*. Nothing that writes the clipboard,
  opens a private window, closes, clears or archives tabs, toggles developer mode or the
  inspector, or changes settings. `run` refuses while a private window is in front, because
  menu commands act on `Windows.current`.
- `vane state [sidebar|library|space|window]` dumps UI state as JSON (for testing Vane)
- `vane call METHOD [-p k=v]… [--params JSON|-]` sends a raw request; `vane methods [NAME]`
  lists the catalog

Page (`vane browse <cmd>`; the active tab unless `--tab`, which takes `tN` or a site;
`ControlTabMatch`. An acting command takes only a host equal to the site or ending in
`.site`, `www.` aside, and refuses with `ambiguous_tab` when several match. A read also
takes text in the host, then the title, preferring the active tab, then the most recently
used, and the reply's `tab` names the one it used):
- Navigation: `open URL`, `back`, `forward`, `reload`, `url`, `title`, `wait --load|--url
  GLOB|--text T|--selector S|--fn JS [--timeout S]` (load is the default; the timeout is
  capped at 55 s, under the idle timeout)
- Reading: `snapshot [-i] [--selector S] [--depth N]` prints an accessibility-style tree in
  which each interactive element carries `[ref=eN]` (use `@eN`). `text [SEL]`,
  `get attr|value|html|box SEL`, `find role|text|label …`,
  `screenshot [--full] [--el SEL] [-o FILE]`, `pdf -o FILE`
- Actions: `click SEL [--double|--right]`, `hover SEL`, `fill SEL TEXT`, `type SEL TEXT`,
  `press KEY[+mods]`, `select SEL VALUE…`, `check|uncheck SEL`, `scroll [SEL] [--by DX,DY]`,
  `upload [--el SEL] FILE…|--cancel`, `dialog accept|dismiss [TEXT]`
- Script: `eval JS|-` runs in the `vane-control` world; `--page-world` opts into the
  page's own world. It is compiled by WebKit as a function body (as an expression if
  JavaScriptCore's syntax check accepts one, else as statements; it runs once), so no
  `eval()` and no page CSP is involved. Page script calls give up after
  20 s: a page showing `alert()`/`confirm()`/`prompt()` runs no script until
  `dialog accept|dismiss` answers it. Vane's own pages and Easels are refused.
- Selectors: `@eN`, CSS, `text=…`, `role=button[name="…"]`, `xpath=…`
- Ref rules: refs stay stable across snapshots of an unchanged document and go stale when
  the document goes away. A stale ref is an error telling the agent to snapshot again.
  *As built:* a new document's refs carry on counting from the last one, so an old ref
  never names an element of the page an action has just printed.

Fewer round trips (*as built*, after the first review): an agent's cost is calls and
tokens, not the milliseconds each command takes.
- Every action (`click`, `hover`, `fill`, `type`, `press`, `select`, `check`, `scroll`,
  `upload`, `dialog`, `back`, `forward`, `reload`, `browse open`) takes an interactive
  snapshot just before it (for `dialog`, the last one, since a page showing a dialog runs
  no script), then settles: a navigation's load up to 10 s, else 150 ms without DOM
  mutations (a `MutationObserver` in the private world), at most 1.5 s; a page dialog ends
  the wait with a note; Stop cancels it. It then compares the tab's interactive snapshot by
  element key (`ControlChanges.diff`) and answers `changes:` lines (`+` added, `~` changed,
  `-` removed), `ok (no changes)`, or `navigated to <title> — <url>` with the new
  `snapshot -i`. A new url in the same document, or more than 40 changes, prints the url and
  the trimmed snapshot instead (in `--json` too: no `changes` array then); `scroll` always
  prints the page. An action's own result comes first. `--json` carries the structured
  changes. `--no-snapshot` skips the wait and the diff. Password values never appear,
  since the snapshot never reads them. The mutation observer is disconnected once the page
  has settled. Stop is checked between the snapshot before an action and the action.
- Native UI never strands an agent (`AgentControlActivity.drives(tab)`: an acting request
  running on that tab, counted per tab in `ControlServer.handle`, or one that ended under
  2 s ago; Stop clears both). Reads, other tabs and the agent's idle time don't count, so
  the user's own choosers and pickers open as always. A page's file chooser
  (`Tab.webView(_:runOpenPanelWith:…)`) is held, not shown; the action prints `file chooser
  opened for … (multiple: yes/no)`, and `upload FILE…` or `upload --cancel` answers it.
  `upload --el SEL FILE…` clicks the input through script (a user gesture), answers the chooser
  that opens, and only if none does sets files under 5 MB through `DataTransfer`. A chooser
  still held when the pill's 20 s hold ends or at Stop is cancelled, never shown later. File System Access
  pickers are cancelled with a note. `click --right` sets `LinkContextWebView.
  suppressMenusUntil` until the click is in, which empties and cancels the native menu; a
  plain click on a drop-down `<select>` (not `multiple`, `size` ≤ 1) focuses it and prints
  its options. This tab's permission bubbles, sign-in and certificate sheets and its own
  upload panel end the settle wait with `waiting on you: …`; other tabs' sheets don't.
  A page's `print()` shows nothing (no `_webView:printFrame:` delegate) and `beforeunload`
  never asks (no prompt delegate, so WebKit leaves), so neither can hang. Downloads the
  tab started are listed (`download started: NAME` / `downloaded NAME`, by the item's
  `sourceWeb`); one with no source is only `download started: NAME`, another tab's not at all.
- A command that fails with `no_element`, `stale_ref` or `timeout` answers with the tab's
  trimmed `snapshot -i` in `error.snapshot`; the client prints it under `the page now:`.
- `fill @e1 T1 @e2 T2…` fills several fields in one call and one `changes:` block (pairs
  only when every selector is a ref; otherwise the words after one selector are its text).
- Snapshot links print as a path on the page's own origin, else host and path, cut at
  60 characters (`--urls` for whole addresses). On a page with more than 40 interactive
  elements, `snapshot -i` and printed snapshots keep to the viewport, with
  `… N more above/below (scroll or --all)` lines; the diff always covers the whole page.
- `browse read` prints the main content as Markdown from Reader mode's extraction
  (`ReaderHooks.extract`, the `vane-reader` world): headings, paragraphs, lists, quotes,
  code, tables, links as `[text](short url)` (`--urls`: whole), no images (`ControlMarkdown`).
  Page text that would read as structure is escaped (leading `#`, `-`, `>`, `+`, `*`, `_`,
  `=`, `1.`; `|` in cells; `]` in link text; `(` `)` in link urls percent-encoded; headings
  one line; fences longer than any backtick run inside). A page
  Reader wouldn't offer falls back to `main`/`article`/body text. The extraction is given
  up after 5 s (it has no timeout of its own) and Stop cancels it; a showing dialog or
  question refuses `read` up front. It counts as a read.
- `batch` runs commands in order over one invocation: lines split like a shell, each
  line's own `--json`/`--max` honoured, and stdin read at most once. `… => name` stores a
  step's printed result, trimmed; `$name`/`${name}` put it in after splitting (outside
  single quotes), so it stays one argument and is never read as an option; an unknown
  name is an error. A failing step is
  named (`batch step N failed: …`, `error.step` in `--json`).
- `vane open URL` reuses a tab already showing the url, in the profile it would open in
  (never a private window), unless `--new`; `--json` always
  answers `{tab, text[, title, url]}`.
- Snapshot link urls are percent-encoded where they could forge a ref (spaces, quotes,
  brackets); `javascript:` links print none and `data:` ones `data:…`.

Skill:
- `vane skills get` prints SKILL.md
- `vane skills install --target claude-code|codex|general [--project]` copies it into
  `~/.claude/skills/vane` or `~/.agents/skills/vane`

Safety (PR 1):
- The Settings switch and the socket lifecycle described above.
- **Control pill**: every request that touches a page or a tab, reads included, shows a
  small pill: "Agent is controlling Vane · Stop", or "Agent is reading Vane · Stop" for a
  read (tabs, windows, state, snapshot, text, screenshot…). `wait --fn` counts as acting,
  since it runs the agent's script. Only `methods`, `spaces` and `commands` show none.
  Stop cancels every running request, closes every connection and turns the Settings
  switch off (persisted, so the switch shows the truth). A `VANE_DATA_DIR` copy has no
  switch and stays stopped until it is relaunched.
  *As built:* the pill is its own view (`AgentControlPill`, in `vane`), pinned top-centre
  over the page of the window that owns the tab a request names when that window is
  showing it (not parked behind another profile, not minimised, on the active Space), else
  the front non-private browser window. It stays 20 s after the agent's last request, so it doesn't
  blink between commands while a task runs; acting outranks reading for that hold. Stop
  turns it into "Agent control stopped" (hand.raised, no button) for 2.5 s, then it fades,
  instantly under Reduce Motion or Battery Saver. `vane open` closes the command bar an empty window opens with.
- A request can never quit Vane, delete browsing data, read or fill saved passwords from the
  password manager, change settings, or install extensions. Those methods don't exist.
  The snapshot, `find`, `get` and `text` never read a password field's value, but `eval`
  can read anything the page can, which is why the switch is off by default and its
  footnote says so. A backup restore drops the switch's preference, so it never turns
  agent control on.

### PR 2: the rest of the parity list

- `vane events [EVENT…]` streams events. `vane on EVENT[,EVENT…] -- PROGRAM` runs a program
  per event, with the event JSON on stdin. Events: `tab.opened|closed|navigated|activated`,
  `space.changed`, `download.finished`, `page.load`.
- `vane browse cookies [get|set|clear]` and `vane browse storage local|session [get|set|clear]`
  act on the tab's site only.
- `vane browse network [start|stop|list] [--filter GLOB]` records requests for the tab, from
  a `vane-control` world script that wraps fetch/XHR, plus navigation and resource entries.
- `vane browse record start|stop -o FILE.mov` captures the tab's web view into a video
  (frames from `takeSnapshot`, written with `AVAssetWriter`).
- `vane browse script FILE.js` runs a JS file with a `vane` helper object
  (`await vane.click('@e3')`).
- Hooks: `vane hooks list|install|uninstall NAME -- EVENT PROGRAM` keeps `on` handlers
  registered across launches, stored in the data directory.

- *As built (PR 2):* events are numbered and long-polled with `events.wait` (one request,
  one reply, so the socket needed no push), found by comparing tabs, Spaces and downloads
  4 times a second while someone listens. Hooks live in `~/.config/vane/hooks.json` and
  `vane hooks run` runs them: the sandboxed app can't start the user's programs. `network`
  reads resource timing (a private-world fetch wrapper would never see the page's own
  fetches), with `wait --idle`. `script` is top-level (`vane script FILE.js`) and runs in the
  client's JavaScriptCore, each `vane.*` call one socket request, so it can do nothing a
  command couldn't. HttpOnly cookie values stay hidden.

Ardia features left out because Vane has no counterpart: notes, themes, config editing,
`computer` (cua-driver), plugin management and feedback.

## Testing

- Pure unit tests: request parsing, number clamping, the selector grammar, ref assignment
  and staleness, socket path resolution, option parsing, batch splitting, eval's
  expression-or-body choice, snapshot quoting, the changes diff, `read`'s Markdown, link shortening, the
  viewport trim, fill pairs (and refusing a ref with no text), the `run` allowlist, the
  backup restore dropping the switch, Markdown escaping, safe link urls, the big-diff
  cutoff, batch variables and quoting, tab matching, the `SCM_RIGHTS` message both ways and
  a descriptor passed over a real socket pair.
- One end-to-end check, a `controlcheck` in VaneChecks in the style of `browsercheck`:
  launch with an empty `VANE_DATA_DIR`, drive a local fixture page through the real socket
  (open, snapshot, click, fill, eval, screenshot, tabs), assert, then quit. No window steals
  focus. *As built:* `python3 scripts/check-browser-smoke.py --control` assembles the signed
  sandboxed fixture with `vane-cli` at `Contents/Helpers/vane` and runs it. The window is
  opened off screen and never key. It also covers press, select, check, upload, dialog,
  pdf, find, move, close, `run`, refused rows and methods, stale refs, the `changes:` a
  revealing click prints, `navigated to` after a link, multi-field fill, `read` on an
  article and its fallback, `press Meta+w`
  leaving the tab open, the 9th-connection and 1 MB caps, and Stop. Also: an 8 MB upload
  through a held chooser, `upload --cancel`, `click --right` with no native menu left open,
  a `<select>` click, `scroll`'s page, a batch with `=> var` and `$var`, `--tab` by host and an action's
  `ambiguous_tab`, a tab counting as driven only just after an action,
  `open` reusing a tab, and a failing step printing the page. Its deadline is 110 s.
