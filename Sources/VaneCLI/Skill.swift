/// SKILL.md, printed by `vane skills get` and written by `vane skills install`. Kept in the
/// binary so the helper needs no resource bundle beside it.
enum Skill {
    static let text = #"""
    ---
    name: vane
    description: Drive the Vane browser from the shell with `vane` - open tabs, read pages, click, type, fill forms, screenshot. Use when a task needs a real browser.
    ---

    # vane

    `vane` drives a running Vane over a local socket. Input reaches the page as real events
    without moving the mouse or taking focus. Exit 2 means Vane isn't running or agent
    control is off: ask the user to turn on Settings → Advanced → "Allow agents to control
    Vane". If they press Stop on the pill, stop too; don't retry around it.

    ```sh
    vane open https://example.com          # new tab; prints its id (t4)
    vane browse wait                       # until loaded (or --url GLOB, --text T, --selector S)
    vane browse snapshot -i                # interactive elements, each with [ref=eN]
    vane browse click @e3
    vane browse fill @e5 "ada@example.com"
    vane browse press Enter
    vane browse text main                  # read text; `get attr SEL NAME`, `get value SEL`
    vane browse screenshot -o page.png
    vane batch 'browse fill @e5 hi' 'browse press Enter' 'browse wait --text Done'   # chain; stops at first failure
    ```

    - Selectors: `@eN` from the last snapshot (preferred), CSS, `text=Sign in`,
      `role=button[name="Save"]`, `xpath=…`. A missing element is waited for up to 5 s.
      `stale_ref` means: snapshot again.
    - Page commands act on the front window's active tab, or `--tab tN`. `vane tabs` lists tabs.
    - Also: `back`, `forward`, `reload`, `hover`, `type`, `select`, `check`, `scroll --by 0,600`,
      `upload`, `dialog accept`, `eval JS`, `pdf -o F`; app: `close tN`, `activate tN`,
      `run "Duplicate Tab"` (`vane commands` lists them), `state`. `vane` alone prints all.
    - `--json` for machine output. Text after a `-` goes after `--`: `fill '#q' -- -5`.
    - To test Vane itself, run a copy with `VANE_DATA_DIR=<empty dir>` and point `vane` at the
      same `VANE_DATA_DIR`; it always listens.
    - Never read credentials with `eval`. Private windows, Vane's own pages, quitting,
      settings and deleting data are off limits.
    """#
}
