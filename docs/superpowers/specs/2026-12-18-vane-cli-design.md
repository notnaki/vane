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
  shortcuts. `select`, `scroll`, `upload` and an empty `fill` set the page through script
  (there is no native popup to drive). Each native action waits up to 1 s for the page to
  see the event, so the next command reads the result.

## The `vane` client

- A small Foundation-only executable (`Sources/VaneCLI`, no `vane` module import), so it
  starts instantly. It ships at `Vane.app/Contents/Helpers/vane`.
  `vane install-cli` links it to `~/.local/bin/vane`.
- Finds the socket in this order: `--data-dir DIR`, then `$VANE_DATA_DIR`, then the default
  `Store.directory`. The client duplicates that path logic and does not import it.
- Output is human text by default and a single JSON object with `--json`. Page text is
  stripped of control characters so a page cannot write terminal escapes. Text output is
  capped at 12 000 characters, with `--max N` to raise the cap.
- Exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable or switched off (the
  message says which).
- *As built:* every string the client prints (results, `--json`, errors) goes through the
  control-character filter. Unknown options are errors; text starting with `-` goes after `--`.
- *As built:* files for `upload` are read by the client and sent as base64, and
  `screenshot`/`pdf` come back as base64 that the client writes: the sandboxed app can't
  open arbitrary paths, and the socket can't be used to make it.

## Commands

### PR 1: core

App:
- `vane tabs [--space S] [--json]` lists id `tN`, title, url, Space, pinned/favourite, active.
  `tN` is numbered per launch; windows are `wN`; Spaces are named by name or UUID. Private
  windows are not listed, and a request that names no window or tab uses the front
  non-private window (`ControlMethods.front()`), never a private one.
- `vane windows`, `vane spaces`
- `vane open URL [--space S] [--background]` and `vane close TAB`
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

Page (`vane browse <cmd>`; the active tab unless `--tab tN`):
- Navigation: `open URL`, `back`, `forward`, `reload`, `url`, `title`, `wait --load|--url
  GLOB|--text T|--selector S|--fn JS [--timeout S]` (load is the default; the timeout is
  capped at 55 s, under the idle timeout)
- Reading: `snapshot [-i] [--selector S] [--depth N]` prints an accessibility-style tree in
  which each interactive element carries `[ref=eN]` (use `@eN`). `text [SEL]`,
  `get attr|value|html|box SEL`, `find role|text|label …`,
  `screenshot [--full] [--el SEL] [-o FILE]`, `pdf -o FILE`
- Actions: `click SEL [--double|--right]`, `hover SEL`, `fill SEL TEXT`, `type SEL TEXT`,
  `press KEY[+mods]`, `select SEL VALUE…`, `check|uncheck SEL`, `scroll [SEL] [--by DX,DY]`,
  `upload SEL FILE…`, `dialog accept|dismiss [TEXT]`
- Script: `eval JS|-` runs in the `vane-control` world; `--page-world` opts into the
  page's own world. It is compiled by WebKit as a function body (as an expression if
  JavaScriptCore's syntax check accepts one, else as statements; it runs once), so no
  `eval()` and no page CSP is involved. Page script calls give up after
  20 s: a page showing `alert()`/`confirm()`/`prompt()` runs no script until
  `dialog accept|dismiss` answers it. Vane's own pages and Easels are refused.
- Selectors: `@eN`, CSS, `text=…`, `role=button[name="…"]`, `xpath=…`
- Ref rules: refs stay stable across snapshots of an unchanged document and go stale when
  the document goes away. A stale ref is an error telling the agent to snapshot again.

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
  over the page of the front non-private browser window. It stays 20 s after the agent's
  last request, so it doesn't blink between commands while a task runs; acting outranks
  reading for that hold. `vane open` closes the command bar an empty window opens with.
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
- `vane browse batch -` runs one command per line from stdin and stops at the first error.
  `vane browse script FILE.js` runs a JS file with a `vane` helper object
  (`await vane.click('@e3')`).
- Hooks: `vane hooks list|install|uninstall NAME -- EVENT PROGRAM` keeps `on` handlers
  registered across launches, stored in the data directory.

Ardia features left out because Vane has no counterpart: notes, themes, config editing,
`computer` (cua-driver), plugin management and feedback.

## Testing

- Pure unit tests: request parsing, number clamping, the selector grammar, ref assignment
  and staleness, socket path resolution, option parsing, eval's expression-or-body choice,
  snapshot quoting, the `run` allowlist and the backup restore dropping the switch.
- One end-to-end check, a `controlcheck` in VaneChecks in the style of `browsercheck`:
  launch with an empty `VANE_DATA_DIR`, drive a local fixture page through the real socket
  (open, snapshot, click, fill, eval, screenshot, tabs), assert, then quit. No window steals
  focus. *As built:* `python3 scripts/check-browser-smoke.py --control` assembles the signed
  sandboxed fixture with `vane-cli` at `Contents/Helpers/vane` and runs it. The window is
  opened off screen and never key. It also covers press, select, check, upload, dialog,
  pdf, find, move, close, `run`, refused rows and methods, stale refs, `press Meta+w`
  leaving the tab open, the 9th-connection and 1 MB caps, and Stop.
