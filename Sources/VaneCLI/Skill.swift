/// SKILL.md, printed by `vane skills get` and written by `vane skills install`. Kept in the
/// binary so the helper needs no resource bundle beside it.
enum Skill {
    static let text = #"""
    ---
    name: vane
    description: Drive the Vane browser from the shell with `vane` - open tabs, read pages, click, type, fill forms, screenshot. Use when a task needs a real browser.
    ---

    # vane

    `vane` drives a running Vane; input reaches the page as real events without taking focus.
    Exit 2: Vane isn't running or agent control is off (ask the user to turn on Settings →
    Advanced → "Allow agents to control Vane"). If they press Stop, stop; don't retry around it.

    ```sh
    vane open https://example.com          # waits for the load; prints t4 and its snapshot
    vane browse click @e3                  # acts, waits, prints what changed or the new page
    vane browse fill @e5 "ada@example.com" @e6 "secret"
    vane browse find text "Sign in"        # just the matches, with refs (cheaper than snapshot -i)
    vane browse read                       # main content as Markdown
    vane batch '?browse click text=Accept' 'browse get attr @e3 href => u' 'browse open "$u"'
    ```

    - Actions print `changes:` or the new page, so a separate `wait` or `snapshot` is rarely
      needed. Refs come from whichever output printed them last; `stale_ref`: look again.
    - Do a whole task in one `batch` when you can guess the steps: `=> name` keeps a result for
      `$name`, a `?` step may fail without stopping the batch, and each step can take its own
      `--tab SITE`. A failed step prints the page's snapshot; fix the step from it.
    - `snapshot -i` on a big page lists what is on screen (`--all` for the rest).
    - Selectors: `@eN`, CSS, `text=…`, `role=button[name="Save"]`. Page commands use the front
      tab unless `--tab t3|github.com`.
    - File chooser open: `upload FILE…` or `upload --cancel`. `waiting on you: …`: ask the user.
    - Tabs: `close`, `activate`, `move tN --pin|--folder F|--space S`, `folder new NAME tN…`,
      `folder new NAME --feed URL|--prs created|--issues assigned` (fills itself),
      `space new NAME`, `run "Command"`, `settings` / `settings set KEY VALUE`. `vane` alone lists every command.
    - Site data: `browse cookies|storage local`, requests: `browse network start` … `wait --idle` …
      `browse network --filter '*api*'`, video: `browse record start|stop -o x.mov`.
    - Loops and logic: `vane script FILE.js` (`vane.click('@e3')`, `vane.eval(…)` return values).
      React to Vane: `vane events`, `vane on tab.opened -- PROG`.
    - Testing Vane itself: run a copy with `VANE_DATA_DIR=<empty dir>` and the same variable for `vane`.
    - Never read credentials with `eval`.
    """#
}
