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
    `vane: command not found`: run it as `~/.local/bin/vane`.
    Exit 2: Vane isn't running or agent control is off (ask the user to turn on Settings →
    Advanced → "Allow agents to control Vane"), or the user pressed Stop: then stop, don't retry
    around it or ask for it back. Exit 1: the error says what to do instead.

    ```sh
    vane open https://example.com          # waits for the load; prints t4 and its snapshot
    vane browse click @e3                  # acts, waits, prints what changed or the new page
    vane browse fill @e5 "ada@example.com" @e6 "secret"
    vane browse find text "Sign in"        # just the matches, with refs (cheaper than snapshot -i)
    vane browse read                       # main content as Markdown
    vane batch '?browse click text=Accept' 'browse get attr @e3 href => u' 'browse open "$u"'
    ```

    - Actions print `changes:` (also new text on the page) or the new page, so a separate `wait` or
      `snapshot` is rarely needed. Refs come from whichever output printed them last; `stale_ref`:
      look again. `ok (no changes)` means nothing was seen within a second, not that it failed:
      before repeating a click that buys or sends something, `wait --text …` or look again.
    - Quote addresses, selectors and text: the shell reads `?`, `&`, `[ ]` and spaces itself.
    - Do a whole task in one `batch` when you can guess the steps: `=> name` keeps a result for
      `$name`, a `?` step may fail without stopping the batch, and each step can take its own
      `--tab SITE`. A failed step prints the page's snapshot; fix the step from it.
    - `snapshot -i` on a big page lists what is on screen (`--all` for the rest).
    - Selectors: `@eN`, CSS, `text=…`, `role=button[name="Save"]`; `ambiguous` lists the ones that
      fit, with refs. Page commands stay on the tab you opened or activated last; `--tab
      t3|github.com|active` picks another. Take tab ids from output, never guess them. Agents
      working in parallel: a `VANE_AGENT=name` each, and a tab each.
    - `covered: …`: close what lies over it first. `dialog: …` or "Vane asks": read the question,
      then `dialog accept [TEXT]` or `dialog dismiss`. File chooser open: `upload FILE…` or
      `upload --cancel`. `only the person can answer: …`: ask the user.
    - Tabs: `close`, `activate`, `move tN --pin|--folder F|--space S`, `folder new NAME tN…`,
      `folder new NAME --feed URL|--prs created|--issues assigned` (fills itself),
      `space new NAME`, `run "Command"`, `settings` / `settings set KEY VALUE`. `vane` alone lists
      every command, `vane help browse click` one.
    - Site data: `browse cookies|storage local`, requests: `browse network start` … `wait --idle` …
      `browse network --filter '*api*'`, video: `browse record start|stop -o x.mov`.
    - Loops and logic: `vane script FILE.js` (`vane.click('@e3')`, `vane.eval(…)` return values).
      React to Vane: `vane events`, `vane on tab.opened -- PROG`.
    - Testing Vane itself: run a copy with `VANE_DATA_DIR=<empty dir>` and the same variable for
      `vane`. Opening it can take the keyboard from the user, so ask first.
    - Never read credentials with `eval`.
    """#
}
