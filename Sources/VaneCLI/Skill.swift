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
    vane open https://example.com          # waits for the load; prints t4 and the snapshot
    vane browse snapshot -i                # interactive elements, each with [ref=eN]
    vane browse click @e3                  # prints what changed, or the new page
    vane browse fill @e5 "ada@example.com" @e6 "secret"   # several fields, one call
    vane browse press Enter
    vane browse read                       # main content as Markdown; `text SEL`, `get value SEL`
    vane browse screenshot -o page.png
    vane batch 'browse get attr @e3 href => u' 'browse open "$u"'  # chain; => keeps a result
    ```

    ## Efficient use

    - Actions (click, fill, press, select, check, scroll, back…) wait for the page to settle
      and print `changes:` (`+` added, `~` changed, `-` removed) or `navigated to …` with the
      new snapshot. A separate `wait` or `snapshot` is rarely needed.
    - Use `read` for articles, `snapshot -i` to act. Refs come from the last output, whichever
      printed them.
    - `snapshot -i` on a big page lists what is on screen; `--all` lists the rest.
    - Do a whole task in one `batch` when you can guess the steps. Prefix a step that may not
      apply with `?` (`'?browse click text=Accept'` for a cookie banner): it is skipped, not fatal.
      A step's own `--tab github.com` picks its tab, so one batch can read one site and fill another.
    - `find text "Sign in"` lists only the matching elements with refs: cheaper than a snapshot.
    - A failed step prints the page's snapshot; fix the step from it.
    - `waiting on you: …`: only the user can answer (permission, sign-in); ask them.

    ## Notes

    - Selectors: `@eN` (preferred), CSS, `text=Sign in`, `role=button[name="Save"]`,
      `xpath=…`. A missing element is waited for up to 5 s. `stale_ref`: snapshot again.
    - Page commands act on the front tab, or `--tab t3|github.com` (`ambiguous_tab`: use the id).
    - File chooser opened: `upload FILE…` (any size) or `upload --cancel`; `upload --el SEL
      FILE…` does both at once.
    - Also: `hover`, `type`, `dialog accept`, `eval JS`, `wait --text T`, `pdf -o F`;
      `close tN`, `activate tN`, `run "Duplicate Tab"`, `move tN --pin|--folder F|--space S`,
      `folder new NAME tN…`, `space new NAME`. `vane` alone prints all. `--json`
      for machine output. Text starting with `-` goes after `--`.
    - To test Vane itself, run a copy with `VANE_DATA_DIR=<empty dir>` and point `vane` at the
      same `VANE_DATA_DIR`; it always listens.
    - Never read credentials with `eval`. Private windows, Vane's own pages, quitting,
      settings and deleting data are off limits.
    """#
}
