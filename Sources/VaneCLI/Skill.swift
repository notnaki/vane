/// SKILL.md, printed by `vane skills get` and written by `vane skills install`. Kept in the
/// binary so the helper needs no resource bundle beside it.
enum Skill {
    static let text = #"""
    ---
    name: vane
    description: Drive the Vane browser from the shell with the `vane` CLI - list and open tabs, read pages as an accessibility tree, click, type, fill forms, take screenshots and run command-bar actions. Use when a task needs a real browser (web tasks, checking a site, testing Vane itself).
    ---

    # vane

    `vane` talks to a running Vane over a local socket. Input is delivered to the page as
    real (trusted) events without moving the user's mouse or taking focus.

    ## Before you start

    - `vane tabs` should list tabs. Exit code 2 means Vane isn't running or agent control is
      off: ask the user to turn on Settings → Advanced → "Allow agents to control Vane".
    - To test Vane itself, run a copy with its own data: `VANE_DATA_DIR=$(mktemp -d ~/Downloads/vane-XXXX)`.
      A copy like that always listens; point `vane` at it with the same `VANE_DATA_DIR` or `--data-dir`.
    - While you work, Vane shows "Agent is controlling Vane · Stop". If the user presses Stop,
      your running command is cancelled and every command fails with exit 2 until they turn
      control back on. Don't retry around it.

    ## The loop: snapshot, act, check

    ```sh
    vane open https://example.com          # new tab, selected; prints its id (t4)
    vane browse wait                       # until the page has loaded
    vane browse snapshot -i                # interactive elements only, each with [ref=eN]
    vane browse click @e3                  # act on a ref from the last snapshot
    vane browse fill @e5 "ada@example.com" # replace a field's value
    vane browse press Enter
    vane browse wait --url "*/dashboard*"  # or --text "Welcome", --selector "#done", --fn "window.ready"
    vane browse snapshot                   # full tree: headings, text, links, fields
    ```

    Refs stay the same across snapshots of an unchanged page and go stale once the page
    navigates or the element is removed. A `stale_ref` error means: snapshot again.

    ## Selectors

    `@e3` (ref), CSS (`#email`, `form button[type=submit]`), `text=Sign in`,
    `role=button[name="Save"]`, `xpath=//a[1]`. Prefer refs; then role or text.

    ## Commands

    App: `tabs [--space S]`, `windows`, `spaces`, `open URL [--space S] [--background]`,
    `close tN`, `activate tN|SPACE`, `move tN --space S|--pin|--unpin`, `commands`,
    `run "Command name"` (an allowed command-bar action, e.g. `run "Duplicate Tab"`; `commands` lists them),
    `state [sidebar|library|space|window]`.

    Page (`vane browse …`, the active tab unless `--tab tN`):
    - `open URL`, `back`, `forward`, `reload`, `url`, `title`, `wait …`
    - `snapshot [-i] [--selector S] [--depth N]`, `text [SEL]`, `get attr NAME SEL`,
      `get value|html|box SEL`, `find role button --name Save`, `find text "Sign in"`, `find label Email`
    - `click SEL [--double|--right]`, `hover SEL`, `fill SEL TEXT`, `type SEL TEXT`,
      `press Enter|Tab|Escape|Control+a|Meta+Shift+K`, `select SEL VALUE…`, `check SEL`, `uncheck SEL`,
      `scroll [SEL] [--by 0,600]`, `upload SEL FILE…`, `dialog accept|dismiss [TEXT]`
    - `screenshot [--full] [--el SEL] [-o FILE]` writes a PNG and prints its path; `pdf -o FILE`
    - `eval 'document.title'` runs in a private world the page can't see; `--page-world` to reach page globals; `eval -` reads stdin

    Raw access: `vane methods` lists every method; `vane call browse.text -p selector=h1`.

    Unknown options are errors. Text that starts with `-` goes after `--`: `vane browse fill '#q' -- -5`.

    ## Output

    Human text by default; `--json` prints the whole reply. Page text is cut at 12 000
    characters (`--max N`). Exit codes: 0 done, 1 refused or bad request, 2 Vane unreachable.

    ## Limits

    - Clicks, typing and screenshots need the tab on screen: `vane activate tN` first.
    - Snapshots, `get` and `text` don't read password fields. `eval` can read anything the
      page can, passwords included: never use it to read credentials.
    - Vane's own pages (Settings, passwords, extensions) can't be driven, and there is no
      method to quit Vane, delete browsing data, change settings or install extensions.
    - Private windows are not listed and are never acted on.
    - A request line is at most 1 MB; keep an `upload` under about 750 KB.
    """#
}
