# More Live Folder types: GitHub Issues and Feeds

Status: approved 2026-12-15 (user: "handle it", delegating the open calls).

## Intent

Today a Live Folder holds exactly one thing: open GitHub pull requests. The user wants
Live Folders to cover more than that: GitHub issues for certain, and folders that connect
to other websites. They chose a staged path (option 3 of three):

1. **Now, one PR:** GitHub Issues folders and Feed folders (RSS/Atom).
2. **Later, its own task:** one built-in connection to a specific service (Linear, GitLab,
   Jira or similar). Which service is still open, and it gets its own design. It's out of
   scope here.

Feeds were picked as the "other websites" type because one feed type covers blogs,
YouTube channels, subreddits, Hacker News, Substack, Mastodon accounts, GitHub releases
and podcasts. It needs no sign-in and no new dependency (Foundation's `XMLParser`).

## Goals

- **GitHub Issues folder:** the same sign-in, filters, repo narrowing and age limit as the
  pull-request folder, but listing open issues. A row's issue closing works like a pull
  request closing: one more refresh showing "Closed", then it goes.
- **Feed folder:** the user gives a URL, either a feed or an ordinary page that
  advertises one, and the folder fills with the feed's newest entries, each a parked pinned
  row titled with the entry's title. Entries that drop out of the feed (or past the cap)
  leave. An entry the user takes out stays out (the existing `dismissed` rule).
- **One way in:** "New Live Folder…" lets the user pick the type. Pull Requests stays the
  zero-question default, as Arc does it.
- **Safe on older builds:** iCloud carries folders to every Mac, and some may run an older
  build. A new type must never fail to decode there, and must never be *refreshed as
  something else* there (see Constraints).

## Non-goals

- A service connection with its own sign-in (Linear, Jira…). That's stage 2.
- A free-text GitHub search box. Folders stay saved views (existing decision in
  `GitHubQuery.Filter`).
- Feed reading UI (unread counts, a reader pane, OPML import). A feed folder is just rows.
- Refreshing folders in Spaces no window is showing (existing ponytail limit in `live()`).
- **iOS (decided):** the phone shows Issues and Feed folders as plain folders with their
  rows, with no "Live" label. Teaching iOS the new types is a follow-up.

## Anti-goals (would be a failure even if it works)

- An older build on another Mac losing its Pinned section, or overwriting a feed or issues
  folder's rows with pull requests and syncing that back.
- A refresh closing a page the user is reading, or a row they dragged in by hand (the
  existing `owned` / `held` rules must keep holding for every type).
- A feed request carrying the user's cookies or credentials to a third-party site.
- A feed turning a row into a non-web tab (`javascript:`, `file:`, `vane:`…).

## Constraints

- **Backward-compatible storage.** `Folder.live: LiveSource?` decodes with Swift's
  synthesized enum coding, and `Pins` decodes with `try?`. An older build seeing an
  unknown `LiveSource` case therefore drops the *whole* Pinned section. Issues are worse
  if hidden inside `GitHubQuery` with an ignored key: the old build would read the folder
  as a pull-request folder and replace its rows. Requirement: a folder of a new type must
  read on an older build as a **plain, non-live folder** that keeps its rows. One way to
  get there is a second optional `Folder` field that older builds ignore, with `live` left
  nil for new types. The builder picks the exact encoding, but it has to be proved by a
  pure check that decodes the new JSON with the *old* shape.
- **Arc parity for chrome** (memory: copy Arc's UI directly). Keep Pull Requests as the
  no-question default.
- **Stable chrome, flat look** (memory). Nothing pops in or out.
- **No GUI launches or real-mouse tests by agents.** Verify with `selfcheck --pure`-style
  checks. Show snapshots and a short video to the user before merging, as visual
  sign-off (memory: visual checks).
- Module rules: see `docs/agents/modules.md` before adding files. GitHub logic lives in
  `VaneLiveFolders`, and what the sidebar reads lives in `vane`.

## Approaches considered

1. **Feeds only.** Smallest, but it ignores "do issues definitely".
2. **Per-service connections now** (Linear, Jira…). Each one needs a GitHub-sized amount of
   sign-in, token storage and error handling, and the user hasn't named a service yet.
3. **Issues + Feeds now, one service later. Chosen by the user.** Issues reuse
   everything GitHub already has, and feeds reach the most sites with no sign-in. The
   service connection gets its own design once a service is named.

## The design

### Types

`LiveSource` gains two kinds next to `.github` (pull requests):

- **GitHub Issues:** a `GitHubQuery` searched with `is:issue` instead of `is:pr`.
  "Review Requested" means nothing for issues, so it isn't offered for them. An issues
  folder saved with it (shouldn't happen) reads as "Involving Me".
- **Feed:** the feed URL (resolved, https or http), plus the site's display name for the
  subtitle.

The default folder names are "Issues" and the feed's own title.

### GitHub Issues

- Query: `is:issue is:open <qualifier> [repo:] [updated:>=]`, the same search endpoint,
  token, paging, rate limiting and `Trouble` handling.
- Rows: only `https://github.com/<owner>/<repo>/issues/<n>` pages become rows.
  `detailURL` learns `issues` (→ `/repos/…/issues/n`). The detail state is open or
  closed, and "Merged" never applies.
- Wording: "pull request" strings on the shared paths (archive action, accessibility
  announcements, `State.says`, toasts) say "issue" for an issues folder.

### Feeds

- **Adding:** the user pastes a URL. If the reply parses as RSS 2.0, Atom or RSS 1.0/RDF,
  that's the feed. If it's HTML, take the first
  `<link rel="alternate" type="application/(rss|atom)+xml" href=…>` and fetch that.
  Otherwise, show an inline error in the sheet ("No feed found at that address"). The
  resolved feed URL is what gets saved.
- **Fetching:** an ephemeral `URLSession` with no cookies, no cache sharing and no
  credentials. Only http(s) feed URLs. Time out, cap the response size (on the order of
  a few MB), and follow redirects only to http(s).
- **Parsing:** Foundation `XMLParser` with external entities off. Take the link, title and
  date from each entry, and keep only entries whose link is http(s).
- **Which URL is the row (my call):** the entry's own page is the row. That's the Atom
  `link rel=alternate` (or the first `link`) and RSS `<link>`, falling back to a `guid`
  marked `isPermaLink`. An entry whose link is the same as another entry's, or the same as
  the feed's own site address (podcasts do this), uses its `enclosure` URL instead. Entries
  with no distinct http(s) URL are dropped. Feed rows match by **exact URL**, never by
  prefix, so a site-wide link can never claim pages the user dragged in.
- **Contents:** the newest N entries (a cap the builder picks, around 25), newest first,
  ordered by date when dates exist and by feed order otherwise.
- **Reconcile:** reuse `GitHub.plan`, `mine`, `dismissed`, `removing` and `applyLive`,
  with the row matcher passed in (prefix for GitHub, exact for feeds). An entry
  that left the feed gets the one-refresh goodbye with no state badge.
- **Row subtitle:** the feed's name and a relative date (e.g. "The Verge · 2h").
- **Refresh:** the same triggers (timer, unfold, window return, Refresh Now), with a
  longer floor for feeds than GitHub's 60 s (around 15 min; builder's call). Errors mark
  the folder failing (`Look.warning`) and keep its rows, the same as GitHub.

### Making and editing

- "New Live Folder…" becomes a small submenu or popover with **GitHub Pull Requests**
  (today's no-question path, unchanged), **GitHub Issues** (the same no-question path,
  default "Involving Me"; signed out goes through the same sign-in) and **Feed…** (a sheet
  asking for a URL). *My call:* Arc's menu has no Issues or Feed entries to copy, so this
  is a plain macOS submenu under "New Live Folder", in both places that item appears
  (`UI.swift`). It's judged at the visual sign-off.
- The "Edit Live Folder…" sheet shows the fields for the folder's type. A GitHub folder
  can switch between Pull Requests and Issues, which clears `dismissed` the way a query
  change already does. A feed folder edits its URL and name.

### Docs

Update the Live Folders section in `docs/INTEGRATIONS.md` (rename it "Live Folders"),
`docs/DATA-AND-PRIVACY.md` (feed folders fetch the feed URL directly, without cookies,
every ~15 min while shown) and the README feature row.

### Checks

Pure checks, extending `LiveFoldersChecks`:

- the issue query terms
- the issue `detailURL` and detail decoding
- a new-type folder decoding to a plain folder through the old `Pins` shape
- RSS, Atom and RDF samples parsing to links, titles and dates
- `javascript:`/`file:` links being dropped
- HTML feed discovery
- the cap and ordering
- the size cap rejecting large bodies
- the reconcile with feed URLs (an entry dropping out, a dismissed entry staying out)

## Left to the builder

The exact storage encoding (within the constraint), file layout, the feed cap and refresh
floor values, the shape of the type picker once Arc's menu is screenshotted, and how
`GitHub.Row`/`State` generalise for feed subtitles.
